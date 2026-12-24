// Dedicated 1-slot SHM metadata worker for non-shmem fstat validation and FIFO saturation waiters.
namespace wayland;

import .copy;
import .worker_io;
import .worker_queue;
import src.platform.os;

const SHM_META_WORKER_NAME = "shm-meta\0";
const SHM_META_JOB_QUEUE_LIMIT: i64 = 8;
const SHM_META_RESULT_QUEUE_LIMIT: i64 = 16;

// Flat job descriptor sent from the dispatch thread to the dedicated SHM metadata worker.
struct ShmMetaJob {
  quit: bool = false,
  session_id: u64 = 0,
  job_id: u64 = 0,
  fd: i32 = -1,
  min_size: i64 = 0,
}

// Flat terminal completion returned by the dedicated SHM metadata worker.
struct ShmMetaResult {
  session_id: u64 = 0,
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
  worker: i64 = -1,
  next_job_id: u64 = 1,
  inflight: bool = false,
  active_job_id: u64 = 0,
  active_owner: ds::Handle = ds::Handle {},
  ready: ShmReadyMeta[server::MAX_CLIENTS] = default<ShmReadyMeta[server::MAX_CLIENTS]>(),
  pending_fd: i32[server::MAX_CLIENTS] = [-1; server::MAX_CLIENTS],
  pending_gen: u32[server::MAX_CLIENTS] = default<u32[server::MAX_CLIENTS]>(),
  waiters: ds::SlotQueue64 = ds::SlotQueue64 {},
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
  defer platform::close_fd(job.fd);

  var fstat_ns: i64 = 0;
  let status = verify_shm_backing_size(job.fd, job.min_size, false, false, fstat_ns);

  return ShmMetaResult {
    session_id: job.session_id,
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
// - `session_id` — Owning worker pool session generation.
thread_fn shm_meta_worker(wake_fd: i32, exit_slot: i32, session_id: u64) {
  let _ = platform::set_thread_name(SHM_META_WORKER_NAME);

  loop {
    let job = qget<ShmMetaJob>();
    if job.quit {
      break;
    }

    let result = job.execute_shm_meta_job();
    qput(result);

    let _ = platform::wakeup_signal(wake_fd);
  }

  let _ = qput(ShmWorkerExit {
    session_id: session_id,
    slot: exit_slot,
  });
}

// Wakes the next live paused FIFO metadata waiter when the dedicated metadata worker is idle.
//
// **Parameters**
//
// - `srv` — Wire server owning client pause flags and buffered masks.
// - `state` — Core state owning the metadata worker pool.
fn wake_shm_meta_waiters(srv: server::Server&, state: State&) {
  let pool .= state.shm_meta;
  if pool.inflight { return; }

  srv.wake_shm_waiters_from(pool.waiters, 1);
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
  guard client_slot >= 0 && client_slot < server::MAX_CLIENTS else { return ShmReadyMeta {}; }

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
  srv: server::Server&,
  state: State&,
  owner: ds::Handle,
  fd: i32,
  min_size: i64,
  ready: ShmReadyMeta,
) -> ShmOffloadState {
  if ready.done {
    return if ready.status == ShmCopyStatus.Ok { ShmOffloadState.Sync } else { ShmOffloadState.Failed };
  }

  if state.shm_workers.started && platform::get_fd_seals(fd) < 0 {
    let offload = srv.try_offload_shm_meta(state, owner, fd, min_size);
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
  srv: server::Server&,
  state: State&,
  owner: ds::Handle,
  fd: i32,
  min_size: i64,
) -> ShmOffloadState {
  if !state.shm_workers.started {
    return ShmOffloadState.Sync;
  }

  let pool .= state.shm_meta;
  if pool.inflight {
    pool.queue_full += 1;
    let _ = pool.waiters.slot_queue_push(owner.slot);
    srv.clients[owner.slot].paused = true;
    return ShmOffloadState.Deferred;
  }

  let dup_fd = platform::dup_fd_cloexec(fd, 0);
  guard dup_fd >= 0 else { return ShmOffloadState.Failed; }

  let job_id = pool.next_job_id;
  pool.next_job_id += 1;

  let job = ShmMetaJob {
    quit: false,
    session_id: state.shm_workers.session_id,
    job_id: job_id,
    fd: dup_fd,
    min_size: min_size,
  };

  guard qput(job) else {
    platform::close_fd(dup_fd);
    return ShmOffloadState.Failed;
  }

  pool.inflight = true;
  pool.active_job_id = job_id;
  pool.active_owner = owner;
  srv.clients[owner.slot].paused = true;
  return ShmOffloadState.Deferred;
}

// Closes and clears any deferred `create_pool` descriptor held for `slot`.
fn clear_pending_meta_fd(pool: ShmMetaPool&, slot: i32) {
  if pool.pending_fd[slot] >= 0 {
    platform::close_fd(pool.pending_fd[slot]);
    pool.pending_fd[slot] = -1;
    pool.pending_gen[slot] = 0;
  }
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
fn apply_shm_meta_result(srv: server::Server&, state: State&, res: ShmMetaResult) -> bool {
  let pool .= state.shm_meta;
  guard res.session_id == state.shm_workers.session_id && pool.inflight && pool.active_job_id == res.job_id else {
    return false;
  }

  let owner = pool.active_owner;
  pool.inflight = false;
  pool.active_job_id = 0;
  pool.active_owner = ds::Handle {};
  pool.completed += 1;

  let slot = owner.slot;
  let client = srv.live_client(slot, owner.gen);
  if !client || client.closing {
    pool.discarded += 1;

    if slot >= 0 && slot < server::MAX_CLIENTS && pool.pending_gen[slot] == owner.gen {
      pool.clear_pending_meta_fd(slot);
    }

    return true;
  }

  pool.ready[slot] = ShmReadyMeta {
    done: true,
    gen: owner.gen,
    status: res.status,
  };

  client.paused = false;
  srv.buffered_mask = srv.buffered_mask | server::slot_bit(slot);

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
  guard client_slot >= 0 && client_slot < server::MAX_CLIENTS;

  let pool .= state.shm_meta;
  let _ = pool.waiters.slot_queue_remove(client_slot);
  pool.ready[client_slot] = ShmReadyMeta {};
  pool.clear_pending_meta_fd(client_slot);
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

    if res.session_id == state.shm_workers.session_id && pool.inflight && pool.active_job_id == res.job_id {
      pool.inflight = false;
      pool.active_job_id = 0;
      pool.active_owner = ds::Handle {};
      pool.completed += 1;
      pool.discarded += 1;
    }
  }

  loop {
    let job, found = qpoll<ShmMetaJob>();
    if !found { break; }

    if !job.quit && job.fd >= 0 {
      platform::close_fd(job.fd);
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
  pool.active_owner = ds::Handle {};
  pool.waiters.slot_queue_clear();

  for i in server::MAX_CLIENTS {
    pool.ready[i] = ShmReadyMeta {};
    pool.clear_pending_meta_fd(i as i32);
  }
}
