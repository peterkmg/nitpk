// SHM copy worker pool types, offload selection policy, and bounded FIFO saturation queue.
namespace core;

const SHM_WORKER_COUNT: i64 = 2;
const SHM_META_WORKER_SLOT: i64 = SHM_WORKER_COUNT;
const SHM_TOTAL_WORKERS: i64 = SHM_WORKER_COUNT + 1;
const SHM_MAX_INFLIGHT: i64 = 2;
const SHM_JOB_QUEUE_LIMIT: i64 = 16;
const SHM_RESULT_QUEUE_LIMIT: i64 = 64;
const SHM_EXIT_QUEUE_LIMIT: i64 = 16;
const SHM_SHUTDOWN_GRACE_MS: i64 = 1000;
const SHM_OFFLOAD_MIN_BYTES: i64 = 3 * 1024 * 1024;
const SHM_OFFLOAD_MIN_READS: i64 = 2048;

// Outcome of attempting to start or park an offloaded SHM copy for a client commit.
enum ShmOffloadState {
  Sync,
  Deferred,
  Failed,
}

// Active in-flight copy job tracked on the dispatch thread until terminal completion.
struct ShmInflightJob {
  active: bool = false,
  job_id: u64 = 0,
  owner: Handle = Handle {},
  format: ShmFormat = ShmFormat.Xrgb8888,
  width: i32 = 0,
  height: i32 = 0,
  row_bytes: i64 = 0,
  byte_len: i64 = 0,
  arrival_ns: i64 = 0,
}

// Completed async copy waiting for its paused client slot to resume its buffered commit.
struct ShmReadyCopy {
  done: bool = false,
  gen: u32 = 0,
  image: Handle = Handle {},
  status: ShmCopyStatus = ShmCopyStatus.Ok,
  arrival_ns: i64 = 0,
  fstat_ns: i64 = 0,
  alloc_ns: i64 = 0,
  read_ns: i64 = 0,
}

// Main-thread coordinator for bounded SHM copy workers and FIFO saturation waiters.
struct ShmWorkerPool {
  started: bool = false,
  wake_fd: i32 = -1,
  workers: i64[SHM_WORKER_COUNT] = [0; SHM_WORKER_COUNT],
  next_job_id: u64 = 1,
  inflight: i64 = 0,
  jobs: ShmInflightJob[SHM_MAX_INFLIGHT] = [ShmInflightJob {}; SHM_MAX_INFLIGHT],
  ready: ShmReadyCopy[64] = [ShmReadyCopy {}; 64],
  wait_ring: i32[64] = [-1; 64],
  wait_head: i32 = 0,
  wait_len: i32 = 0,
  wait_mask: u64 = 0,
  completed: u64 = 0,
  discarded: u64 = 0,
  queue_full: u64 = 0,
  peak_inflight: i64 = 0,
}

// Estimates the number of positional reads required by `copy_shm_pixels_with` for `buf`.
//
// **Parameters**
//
// - `buf` — Validated buffer layout metadata.
// - `row_bytes` — Active pixel bytes per row (`width * 4`).
//
// **Returns**
//
// Positive read operation count for packed, strip-grouped, or per-row copies.
fn estimate_shm_reads(buf: ShmBuffer, row_bytes: i64) -> i64 {
  if buf.stride == row_bytes {
    return 1;
  }

  if buf.stride > row_bytes && buf.stride <= 256 && buf.stride <= 2 * row_bytes && buf.height > 1 {
    let per_strip = 8192 / (buf.stride as i64);
    if per_strip > 0 {
      return (buf.height + per_strip - 1) / per_strip;
    }
  }

  return buf.height;
}

// Decides whether a validated SHM replacement copy should run on a bounded copy worker.
// Small resident shmem/memfd copies with low read fan-out stay on the synchronous fast path.
//
// **Parameters**
//
// - `state` — Core state owning the worker pool status.
// - `backing` — Backing descriptor metadata including shmem classification.
// - `buf` — Validated buffer layout metadata.
// - `row_bytes` — Active pixel bytes per row.
// - `copy_bytes` — Total tightly packed pixel byte count.
//
// **Returns**
//
// `true` to offload the copy to a worker, `false` to execute synchronously on dispatch.
fn should_offload_shm_copy(
  state: State&,
  backing: ShmBacking,
  buf: ShmBuffer,
  row_bytes: i64,
  copy_bytes: i64,
) -> bool {
  if !state.shm_workers.started {
    return false;
  }

  // non-shmem backings (FUSE, NFS, disk) may block on fstat or pread even when small
  if !backing.is_shmem {
    return true;
  }

  if copy_bytes >= SHM_OFFLOAD_MIN_BYTES {
    return true;
  }

  return estimate_shm_reads(buf, row_bytes) >= SHM_OFFLOAD_MIN_READS;
}

// Enqueues a paused client slot once at the tail of the FIFO saturation waiter ring.
//
// **Parameters**
//
// - `pool` — SHM worker pool owning the waiter ring.
// - `slot` — Client slot index waiting for a free worker slot.
fn enqueue_shm_waiter(pool: ShmWorkerPool&, slot: i32) {
  let bit = wire::slot_bit(slot);
  guard bit != 0 && (pool.wait_mask & bit) == 0 && pool.wait_len < 64;

  let tail = (pool.wait_head + pool.wait_len) % 64;
  pool.wait_ring[tail] = slot;
  pool.wait_len += 1;
  pool.wait_mask = pool.wait_mask | bit;
}

// Removes `slot` from the FIFO saturation waiter ring while preserving order of other waiters.
//
// **Parameters**
//
// - `pool` — SHM worker pool owning the waiter ring.
// - `slot` — Client slot index to remove.
fn remove_shm_waiter(pool: ShmWorkerPool&, slot: i32) {
  let bit = wire::slot_bit(slot);
  if (pool.wait_mask & bit) == 0 {
    return;
  }

  pool.wait_mask = pool.wait_mask & ~bit;
  var kept: i32 = 0;
  for i in pool.wait_len as i64 {
    let idx = (pool.wait_head + (i as i32)) % 64;
    let candidate = pool.wait_ring[idx];
    if candidate != slot {
      let dst = (pool.wait_head + kept) % 64;
      pool.wait_ring[dst] = candidate;
      kept += 1;
    }
  }

  let start = kept as i64;
  let end = pool.wait_len as i64;
  for i in start..end {
    let idx = (pool.wait_head + (i as i32)) % 64;
    pool.wait_ring[idx] = -1;
  }

  pool.wait_len = kept;
  if kept == 0 {
    pool.wait_head = 0;
  }
}

// Wakes paused FIFO waiters up to the number of currently free worker job slots.
//
// **Parameters**
//
// - `srv` — Wire server owning client pause and buffered masks.
// - `state` — Core state owning the SHM worker pool.
fn wake_shm_waiters(srv: wire::Server&, state: State&) {
  let pool .= state.shm_workers;
  var available = SHM_MAX_INFLIGHT - pool.inflight;

  while available > 0 && pool.wait_len > 0 {
    let slot = pool.wait_ring[pool.wait_head];
    pool.wait_ring[pool.wait_head] = -1;
    pool.wait_head = (pool.wait_head + 1) % 64;
    pool.wait_len -= 1;
    if pool.wait_len == 0 {
      pool.wait_head = 0;
    }

    let bit = wire::slot_bit(slot);
    pool.wait_mask = pool.wait_mask & ~bit;

    if slot >= 0 && slot < srv.clients.len && srv.clients[slot].active && srv.clients[slot].paused {
      srv.clients[slot].paused = false;
      srv.buffered_mask = srv.buffered_mask | bit;
      available -= 1;
    }
  }
}

// Finds a free in-flight job slot index, or returns `-1` when all worker slots are occupied.
//
// **Parameters**
//
// - `pool` — SHM worker pool owning the fixed in-flight slot table.
//
// **Returns**
//
// Free slot index in `0..SHM_MAX_INFLIGHT`, or `-1` when saturated.
fn find_free_shm_job_slot(pool: ShmWorkerPool&) -> i64 {
  for i in SHM_MAX_INFLIGHT {
    if !pool.jobs[i].active {
      return i;
    }
  }

  return -1;
}
