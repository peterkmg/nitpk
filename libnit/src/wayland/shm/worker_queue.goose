// SHM copy worker pool types, offload selection policy, and bounded FIFO saturation queue.
namespace wayland;

import src.log.log;

const SHM_WORKER_COUNT: i64 = 2;
const SHM_META_WORKER_SLOT: i64 = SHM_WORKER_COUNT;
const SHM_TOTAL_WORKERS: i64 = SHM_WORKER_COUNT + 1;
const SHM_MAX_INFLIGHT: i64 = 2;
const SHM_JOB_QUEUE_LIMIT: i64 = 16;
const SHM_RESULT_QUEUE_LIMIT: i64 = 64;
const SHM_EXIT_QUEUE_LIMIT: i64 = 16;
const SHM_SHUTDOWN_GRACE_MS: i64 = 1000;
const SHM_NS_PER_MS: i64 = 1_000_000;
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
  owner: ds::Handle = ds::Handle {},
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
  image: ds::Handle = ds::Handle {},
  status: ShmCopyStatus = ShmCopyStatus.Ok,
  arrival_ns: i64 = 0,
  fstat_ns: i64 = 0,
  alloc_ns: i64 = 0,
  read_ns: i64 = 0,
}

// Main-thread coordinator for bounded SHM copy workers and FIFO saturation waiters.
struct ShmWorkerPool {
  started: bool = false,
  poisoned: bool = false,
  session_id: u64 = 0,
  wake_fd: i32 = -1,
  workers: i64[SHM_WORKER_COUNT] = [-1; SHM_WORKER_COUNT],
  next_job_id: u64 = 1,
  inflight: i64 = 0,
  jobs: ShmInflightJob[SHM_MAX_INFLIGHT] = default<ShmInflightJob[SHM_MAX_INFLIGHT]>(),
  ready: ShmReadyCopy[server::MAX_CLIENTS] = default<ShmReadyCopy[server::MAX_CLIENTS]>(),
  waiters: ds::SlotQueue64 = ds::SlotQueue64 {},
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
  if buf.stride == row_bytes { return 1; }

  if use_shm_strips(buf.stride, row_bytes, buf.height) {
    let per_strip = SHM_STRIP_BYTES / buf.stride;
    return (buf.height + per_strip - 1) / per_strip;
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
  backing: const ShmBacking&,
  buf: const ShmBuffer&,
  row_bytes: i64,
  copy_bytes: i64,
) -> bool {
  if !state.shm_workers.started { return false; }

  // non-shmem backings (FUSE, NFS, disk) may block on fstat or pread even when small
  return !backing.is_shmem
    || copy_bytes >= SHM_OFFLOAD_MIN_BYTES
    || buf.estimate_shm_reads(row_bytes) >= SHM_OFFLOAD_MIN_READS;
}

// Wakes up to `max_wake` live clients from a copy or metadata queue, skipping stale entries.
fn wake_shm_waiters_from(srv: server::Server&, queue: ds::SlotQueue64&, max_wake: i64) {
  const assert ds::SLOT_QUEUE_CAP >= server::MAX_CLIENTS, "SlotQueue64 must cover MAX_CLIENTS";
  var remaining = max_wake;

  while remaining > 0 {
    let slot = queue.slot_queue_pop();
    if slot < 0 { break; }

    if slot < srv.clients.len && srv.clients[slot].active && srv.clients[slot].paused {
      srv.clients[slot].paused = false;
      srv.buffered_mask = srv.buffered_mask | server::slot_bit(slot);
      remaining -= 1;
    }
  }
}

// Wakes paused FIFO waiters up to the number of currently free worker job slots.
//
// **Parameters**
//
// - `srv` — Wire server owning client pause and buffered masks.
// - `state` — Core state owning the SHM worker pool.
fn wake_shm_waiters(srv: server::Server&, state: State&) {
  let pool .= state.shm_workers;
  srv.wake_shm_waiters_from(pool.waiters, SHM_MAX_INFLIGHT - pool.inflight);
}

// Wakes queued SHM copy and metadata waiters when worker capacity is available.
inline fn wake_pending_shm_waiters(srv: server::Server&, state: State&) {
  if state.shm_workers.waiters.len > 0 && state.shm_workers.inflight < SHM_MAX_INFLIGHT {
    srv.wake_shm_waiters(state);
  }

  if state.shm_meta.waiters.len > 0 && !state.shm_meta.inflight {
    srv.wake_shm_meta_waiters(state);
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
fn find_free_shm_job_slot(pool: const ShmWorkerPool&) -> i64 {
  for i in SHM_MAX_INFLIGHT {
    if !pool.jobs[i].active { return i; }
  }

  return -1;
}

// Removes the active in-flight SHM copy job matching `job_id` and updates pool counters.
fn take_inflight_shm_job(workers: ShmWorkerPool&, job_id: u64, out: ShmInflightJob&) -> bool {
  for i in SHM_MAX_INFLIGHT {
    if workers.jobs[i].active && workers.jobs[i].job_id == job_id {
      out = workers.jobs[i];
      workers.jobs[i] = ShmInflightJob {};
      workers.inflight -= 1;
      workers.completed += 1;

      return true;
    }
  }

  return false;
}

// Clears `ready[slot]` and releases any unconsumed completed `ShmImage`.
fn release_ready_shm_copy(state: State&, slot: i32) {
  let ready = state.shm_workers.ready[slot];
  state.shm_workers.ready[slot] = ShmReadyCopy {};
  if ready.image.is_set() {
    let _ = state.release_shm_image(ready.image);
  }
}

// Takes a completed async SHM copy for `owner` if ready, recording worker stage timings
// and copied-byte accounting into `state.shm`.
fn take_ready_shm_copy(
  state: State&,
  owner: ds::Handle,
  arrival_ns: i64&,
  image: ds::Handle&,
  status: ShmCopyStatus&,
) -> bool {
  let ready = state.shm_workers.ready[owner.slot];
  guard ready.done && ready.gen == owner.gen else { return false; }

  state.shm_workers.ready[owner.slot] = ShmReadyCopy {};

  if log::frame_trace_enabled() {
    if ready.arrival_ns != 0 { arrival_ns = ready.arrival_ns; }
    state.shm.last_fstat_ns = ready.fstat_ns;
    state.shm.last_alloc_ns = ready.alloc_ns;
    state.shm.last_pread_ns = ready.read_ns;
  }

  if ready.status == ShmCopyStatus.Ok {
    let img = state.shm_images.live_slot(ready.image);
    if img {
      state.shm.total_copied_bytes += img.byte_len as u64;
    }

    image = ready.image;
    status = ShmCopyStatus.Ok;
    return true;
  }

  if ready.image.is_set() {
    let _ = state.release_shm_image(ready.image);
  }

  image = ds::Handle {};
  status = ready.status;
  return true;
}

// Discards a completed copy only if it belongs to the client resuming this commit.
fn discard_ready_shm_copy(srv: const server::Server&, state: State&, slot: i32) {
  let ready = state.shm_workers.ready[slot];
  if ready.done && ready.gen == srv.clients[slot].gen {
    state.shm_workers.ready[slot] = ShmReadyCopy {};
    state.release_shm_image(ready.image);
  }
}

// Cancels waiter registration and releases any unconsumed completed copy or metadata state for a
// disconnecting client. In-flight worker jobs finish logically cancelled via generation checks.
//
// **Parameters**
//
// - `state` — Core state owning the SHM worker pools and images.
// - `client_slot` — Disconnecting client slot index.
fn cancel_client_shm_work(state: State&, client_slot: i32) {
  guard client_slot >= 0 && client_slot < server::MAX_CLIENTS;

  let _ = state.shm_workers.waiters.slot_queue_remove(client_slot);
  state.release_ready_shm_copy(client_slot);
  state.cancel_client_shm_meta(client_slot);
}
