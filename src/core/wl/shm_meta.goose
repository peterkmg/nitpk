// Dedicated 1-slot SHM metadata worker for non-shmem fstat validation and FIFO saturation waiters.
namespace core;

import .shm_copy;
import .shm_worker_io;
import .shm_worker_queue;
import native.linux;

const SHM_META_WORKER_NAME = "shm-meta\0";
const SHM_META_JOB_QUEUE_LIMIT: i64 = 8;
const SHM_META_RESULT_QUEUE_LIMIT: i64 = 16;

// Flat job descriptor sent from the dispatch thread to the dedicated SHM metadata worker.
struct ShmMetaJob {
  quit: bool = false,
  job_id: u64 = 0,
  fd: i32 = -1,
  min_size: i64 = 0,
}

// Flat terminal completion returned by the dedicated SHM metadata worker.
struct ShmMetaResult {
  job_id: u64 = 0,
  status: ShmCopyStatus = ShmCopyStatus.ReadError,
}

// Completed async metadata check waiting for its paused client slot to resume its buffered request.
struct ShmReadyMeta {
  done: bool = false,
  gen: u32 = 0,
  status: ShmCopyStatus = ShmCopyStatus.Ok,
}

// Main-thread coordinator for the dedicated 1-slot SHM metadata worker and FIFO saturation queue.
struct ShmMetaPool {
  worker: i64 = 0,
  next_job_id: u64 = 1,
  inflight: bool = false,
  active_job_id: u64 = 0,
  active_owner: Handle = Handle {},
  ready: ShmReadyMeta[64] = [ShmReadyMeta {}; 64],
  pending_fd: i32[64] = [-1; 64],
  pending_gen: u32[64] = [0; 64],
  wait_ring: i32[64] = [-1; 64],
  wait_head: i32 = 0,
  wait_len: i32 = 0,
  wait_mask: u64 = 0,
  completed: u64 = 0,
  discarded: u64 = 0,
  queue_full: u64 = 0,
}

// Executes one offloaded SHM metadata verification on the metadata worker, always closing `job.fd`.
//
// **Parameters**
//
// - `job` — Metadata job owning duplicated `job.fd`.
//
// **Returns**
//
// Terminal `ShmMetaResult` reporting `Ok`, `BackingTruncated`, or `ReadError`.
fn execute_shm_meta_job(job: ShmMetaJob) -> ShmMetaResult {
  defer linux::close_fd(job.fd);

  var fstat_ns: i64 = 0;
  let status = verify_shm_backing_size(job.fd, job.min_size, false, false, fstat_ns);
  return ShmMetaResult {
    job_id: job.job_id,
    status: status,
  };
}

// Worker thread entry point processing non-shmem SHM metadata checks until a quit sentinel arrives.
//
// **Parameters**
//
// - `wake_fd` — Shared eventfd signaled on each completed metadata job.
// - `exit_slot` — Worker exit slot index reported on `ShmWorkerExit` before returning.
thread_fn shm_meta_worker(wake_fd: i32, exit_slot: i32) {
  let _ = linux::set_thread_name(SHM_META_WORKER_NAME[0]);

  loop {
    let job = qget<ShmMetaJob>();
    if job.quit {
      break;
    }

    let result = execute_shm_meta_job(job);
    qput(result);
    let _ = linux::eventfd_signal(wake_fd);
  }

  let _ = qput(ShmWorkerExit {
    slot: exit_slot
  });
}

// Enqueues a paused client slot once at the tail of the FIFO metadata waiter ring.
//
// **Parameters**
//
// - `pool` — Metadata worker pool owning the waiter ring.
// - `slot` — Client slot index waiting for the dedicated metadata worker.
fn enqueue_shm_meta_waiter(pool: ShmMetaPool&, slot: i32) {
  let bit = wire::slot_bit(slot);
  guard bit != 0 && (pool.wait_mask & bit) == 0 && pool.wait_len < 64;

  let tail = (pool.wait_head + pool.wait_len) % 64;
  pool.wait_ring[tail] = slot;
  pool.wait_len += 1;
  pool.wait_mask = pool.wait_mask | bit;
}

// Removes `slot` from the FIFO metadata waiter ring while preserving order of other waiters.
//
// **Parameters**
//
// - `pool` — Metadata worker pool owning the waiter ring.
// - `slot` — Client slot index to remove.
fn remove_shm_meta_waiter(pool: ShmMetaPool&, slot: i32) {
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

// Wakes the next live paused FIFO metadata waiter when the dedicated metadata worker is idle.
//
// **Parameters**
//
// - `srv` — Wire server owning client pause flags and buffered masks.
// - `state` — Core state owning the metadata worker pool.
fn wake_shm_meta_waiters(srv: wire::Server&, state: State&) {
  let pool .= state.shm_meta;
  if pool.inflight {
    return;
  }

  while pool.wait_len > 0 {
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
      return;
    }
  }
}

// Consumes a completed async metadata check for `(client_slot, client_gen)` if present.
//
// **Parameters**
//
// - `state` — Core state owning the metadata worker pool.
// - `client_slot` — Resuming client slot index.
// - `client_gen` — Live client generation counter.
//
// **Returns**
//
// Matching `ShmReadyMeta` with `done == true`, or an empty `ShmReadyMeta {}` otherwise.
fn take_ready_shm_meta(state: State&, client_slot: i32, client_gen: u32) -> ShmReadyMeta {
  guard client_slot >= 0 && client_slot < wire::MAX_CLIENTS else { return ShmReadyMeta {}; }

  let ready = state.shm_meta.ready[client_slot];
  if !ready.done || ready.gen != client_gen {
    return ShmReadyMeta {};
  }

  state.shm_meta.ready[client_slot] = ShmReadyMeta {};
  return ready;
}

// Verifies `fd` using a consumed async metadata result, synchronous shmem `fstat`, or the
// dedicated metadata worker for non-shmem descriptors when workers are active.
//
// **Parameters**
//
// - `srv` — Wire server owning client pause state.
// - `state` — Core state owning worker status and metadata pool.
// - `owner` — Live client handle `(slot, gen)`.
// - `fd` — Readable descriptor to verify.
// - `min_size` — Required minimum regular-file size in bytes.
// - `ready` — Previously consumed `ShmReadyMeta` for this client turn.
//
// **Returns**
//
// `Sync` when verified, `Deferred` when paused for the metadata worker, or `Failed`.
fn verify_shm_meta(
  srv: wire::Server&,
  state: State&,
  owner: Handle,
  fd: i32,
  min_size: i64,
  ready: ShmReadyMeta,
) -> ShmOffloadState {
  if ready.done {
    return if ready.status == ShmCopyStatus.Ok { ShmOffloadState.Sync } else { ShmOffloadState.Failed };
  }

  if state.shm_workers.started && linux::get_fd_seals(fd) < 0 {
    let offload = try_offload_shm_meta(srv, state, owner, fd, min_size);
    if offload != ShmOffloadState.Sync {
      return offload;
    }
  }

  return if validate_shm_fd(fd, min_size) { ShmOffloadState.Sync } else { ShmOffloadState.Failed };
}

// Submits a non-shmem `fstat` verification to the dedicated metadata worker or parks the client
// in FIFO order when the metadata worker is busy.
//
// **Parameters**
//
// - `srv` — Wire server owning client pause state.
// - `state` — Core state owning worker status and metadata pool.
// - `owner` — Live client handle `(slot, gen)`.
// - `fd` — Readable non-shmem descriptor to verify (duplicated for the worker).
// - `min_size` — Required minimum regular-file size in bytes.
//
// **Returns**
//
// `Sync` if workers are inactive, `Deferred` when paused for metadata verification, or `Failed`.
fn try_offload_shm_meta(
  srv: wire::Server&,
  state: State&,
  owner: Handle,
  fd: i32,
  min_size: i64,
) -> ShmOffloadState {
  if !state.shm_workers.started {
    return ShmOffloadState.Sync;
  }

  let pool .= state.shm_meta;
  if pool.inflight {
    pool.queue_full += 1;
    enqueue_shm_meta_waiter(pool, owner.slot);
    srv.clients[owner.slot].paused = true;
    return ShmOffloadState.Deferred;
  }

  let dup_fd = linux::dup_fd_cloexec(fd, 0);
  guard dup_fd >= 0 else { return ShmOffloadState.Failed; }

  let job_id = pool.next_job_id;
  pool.next_job_id += 1;
  let job = ShmMetaJob {
    quit: false,
    job_id: job_id,
    fd: dup_fd,
    min_size: min_size,
  };

  guard qput(job) else {
    linux::close_fd(dup_fd);
    return ShmOffloadState.Failed;
  }

  pool.inflight = true;
  pool.active_job_id = job_id;
  pool.active_owner = owner;
  srv.clients[owner.slot].paused = true;
  return ShmOffloadState.Deferred;
}

// Applies one terminal `ShmMetaResult` on the dispatch thread, discarding completions for
// disconnected or closing clients via generation checks.
//
// **Parameters**
//
// - `srv` — Wire server owning client slots and buffered masks.
// - `state` — Core state owning the metadata worker pool.
// - `res` — Terminal completion emitted by the metadata worker.
//
// **Returns**
//
// `true` if `res` matched the active in-flight metadata job, `false` otherwise.
fn apply_shm_meta_result(srv: wire::Server&, state: State&, res: ShmMetaResult) -> bool {
  let pool .= state.shm_meta;
  guard pool.inflight && pool.active_job_id == res.job_id else { return false; }

  let owner = pool.active_owner;
  pool.inflight = false;
  pool.active_job_id = 0;
  pool.active_owner = Handle {};
  pool.completed += 1;

  let slot = owner.slot;
  let client = wire::live_client(srv, slot, owner.gen);
  if !client || client.closing {
    pool.discarded += 1;
    if slot >= 0 && slot < wire::MAX_CLIENTS && pool.pending_fd[slot] >= 0 && pool.pending_gen[slot] == owner.gen {
      linux::close_fd(pool.pending_fd[slot]);
      pool.pending_fd[slot] = -1;
      pool.pending_gen[slot] = 0;
    }
    return true;
  }

  pool.ready[slot] = ShmReadyMeta {
    done: true,
    gen: owner.gen,
    status: res.status,
  };
  client.paused = false;
  srv.buffered_mask = srv.buffered_mask | wire::slot_bit(slot);
  return true;
}

// Cancels metadata waiter registration, clears any unconsumed ready result, and closes any
// deferred `create_pool` descriptor held for a disconnecting client.
//
// **Parameters**
//
// - `state` — Core state owning the metadata worker pool.
// - `client_slot` — Disconnecting client slot index.
fn cancel_client_shm_meta(state: State&, client_slot: i32) {
  guard client_slot >= 0 && client_slot < wire::MAX_CLIENTS;

  let pool .= state.shm_meta;
  remove_shm_meta_waiter(pool, client_slot);
  pool.ready[client_slot] = ShmReadyMeta {};

  if pool.pending_fd[client_slot] >= 0 {
    linux::close_fd(pool.pending_fd[client_slot]);
    pool.pending_fd[client_slot] = -1;
    pool.pending_gen[client_slot] = 0;
  }
}

// Drains remaining metadata job and result queues during worker teardown and closes queued FDs.
//
// **Parameters**
//
// - `state` — Core state owning the metadata worker pool.
fn drain_stopped_shm_meta_queues(state: State&) {
  let pool .= state.shm_meta;

  loop {
    let res, found = qpoll<ShmMetaResult>();
    if !found { break; }

    if pool.inflight && pool.active_job_id == res.job_id {
      pool.inflight = false;
      pool.active_job_id = 0;
      pool.active_owner = Handle {};
      pool.completed += 1;
      pool.discarded += 1;
    }
  }

  loop {
    let job, found = qpoll<ShmMetaJob>();
    if !found { break; }
    if !job.quit && job.fd >= 0 {
      linux::close_fd(job.fd);
    }
  }
}

// Releases all main-thread metadata state, pending `create_pool` FDs, and waiter rings on shutdown.
//
// **Parameters**
//
// - `state` — Core state owning the metadata worker pool.
fn reset_shm_meta_pool(state: State&) {
  let pool .= state.shm_meta;
  pool.inflight = false;
  pool.active_job_id = 0;
  pool.active_owner = Handle {};
  pool.wait_head = 0;
  pool.wait_len = 0;
  pool.wait_mask = 0;

  for i in 64 as i64 {
    pool.ready[i] = ShmReadyMeta {};
    pool.wait_ring[i] = -1;
    if pool.pending_fd[i] >= 0 {
      linux::close_fd(pool.pending_fd[i]);
      pool.pending_fd[i] = -1;
      pool.pending_gen[i] = 0;
    }
  }
}
