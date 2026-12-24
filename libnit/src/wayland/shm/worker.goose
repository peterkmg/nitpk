// Bounded SHM copy worker lifecycle, job submission, completion handling, and teardown.
namespace wayland;

import os;

import .meta;
import .worker_io;
import .worker_queue;
import src.log.log;

// Process-wide ownership of Goose's flat typed queues (`ShmCopyJob`/`ShmMetaJob`/`ShmWorkerExit`).
// Enforces a single active SHM worker session at a time and prevents restart across new `State`
// instances if an earlier shutdown timed out and left live workers attached to those queues.
var shm_queue_active: bool = false;
var shm_queue_poisoned: bool = false;
var shm_session_seq: u64 = 0;

// Starts the bounded SHM copy worker threads and registers their completion eventfd on `epfd`.
// Rolls back cleanly and leaves synchronous copying active if eventfd or epoll setup fails.
//
// **Parameters**
//
// - `state` — Core state owning the SHM worker pool.
// - `epfd` — Compositor epoll descriptor.
//
// **Returns**
//
// `true` if the worker pool is running.
// `false` if setup failed, another session owns the queues, or a prior shutdown timed out.
fn start_shm_workers(state: State&, epfd: i32) -> bool {
  if state.shm_workers.started {
    return true;
  }

  // refuse startup when another session owns the process-global queues or any shutdown timed out
  guard !state.shm_workers.poisoned && !shm_queue_poisoned && !shm_queue_active && epfd >= 0 else {
    return false;
  }

  let wake_fd = platform::wakeup_create();
  guard wake_fd >= 0 else {
    log::warn("wayland", "failed to create shm worker eventfd; using synchronous copies");
    return false;
  }

  guard platform::poll_add(epfd, wake_fd, platform::POLL_IN, server::TAG_SHM_WORKER) else {
    log::warn("wayland", "failed to register shm worker eventfd with epoll; using synchronous copies");
    platform::close_fd(wake_fd);
    return false;
  }

  qlimit<ShmCopyJob>(SHM_JOB_QUEUE_LIMIT);
  qlimit<ShmCopyResult>(SHM_RESULT_QUEUE_LIMIT);
  qlimit<ShmMetaJob>(SHM_META_JOB_QUEUE_LIMIT);
  qlimit<ShmMetaResult>(SHM_META_RESULT_QUEUE_LIMIT);
  qlimit<ShmWorkerExit>(SHM_EXIT_QUEUE_LIMIT);

  shm_queue_active = true;
  shm_session_seq += 1;

  let session_id = shm_session_seq;
  let workers .= state.shm_workers;
  workers.session_id = session_id;
  workers.wake_fd = wake_fd;
  workers.started = true;

  for i in SHM_WORKER_COUNT {
    workers.workers[i] = thread_spawn(shm_copy_worker, wake_fd, i as i32, session_id);
  }

  state.shm_meta.worker = thread_spawn(shm_meta_worker, wake_fd, SHM_META_WORKER_SLOT as i32, session_id);

  return true;
}

// Duplicates the backing FD, enqueues the copy job, charges reserved quota, and records the active slot.
fn launch_shm_copy_job(
  srv: server::Server&,
  state: State&,
  job_slot: i64,
  plan: const ShmCopyPlan&,
  arrival_ns: i64,
) -> bool {
  var dup_fd = platform::dup_fd_cloexec(plan.backing_fd, 0);
  guard dup_fd >= 0 else { return false; }
  defer platform::close_fd(dup_fd);

  let buf = plan.buf;
  let job_id = state.shm_workers.next_job_id;
  state.shm_workers.next_job_id += 1;

  let job = ShmCopyJob {
    quit: false,
    session_id: state.shm_workers.session_id,
    job_id: job_id,
    fd: dup_fd,
    offset: buf.offset,
    width: buf.width,
    height: buf.height,
    stride: buf.stride,
    row_bytes: plan.row_bytes,
    copy_bytes: plan.copy_bytes,
    end_offset: plan.end_offset,
    shrink_sealed: plan.shrink_sealed,
    tracing: log::frame_trace_enabled(),
  };

  guard qput(job) else { return false; }
  dup_fd = -1;

  state.reserve_shm_copy_quota(plan.owner, plan.copy_bytes);

  let workers .= state.shm_workers;
  workers.jobs[job_slot] = ShmInflightJob {
    active: true,
    job_id: job_id,
    owner: plan.owner,
    format: buf.format,
    width: buf.width,
    height: buf.height,
    row_bytes: plan.row_bytes,
    byte_len: plan.copy_bytes,
    arrival_ns: arrival_ns,
  };
  workers.inflight += 1;
  workers.peak_inflight = max(workers.peak_inflight, workers.inflight);

  srv.clients[plan.owner.slot].paused = true;

  return true;
}

// Submits a validated replacement copy to a bounded worker or parks the client in FIFO order
// when all worker slots are busy. Reserves byte quota before launch so concurrent jobs stay bounded.
//
// **Parameters**
//
// - `srv` — Wire server owning client pause state.
// - `state` — Core state owning buffers, backings, limits, and the worker pool.
// - `plan` — Buffer layout and byte quota checked for this attempt.
// - `backing` — Live backing used to prepare the plan.
// - `arrival_ns` — Original socket-arrival timestamp for frame tracing.
//
// **Returns**
//
// `(ShmOffloadState.Sync, Ok)` to run synchronously, `(Deferred, Ok)` when paused for worker
// execution or queue capacity, or `(Failed, error_status)` on validation or submission failure.
fn try_offload_shm_copy(
  srv: server::Server&,
  state: State&,
  plan: const ShmCopyPlan&,
  backing: const ShmBacking&,
  arrival_ns: i64,
) -> ShmOffloadState, ShmCopyStatus {
  if !state.should_offload_shm_copy(backing, plan.buf, plan.row_bytes, plan.copy_bytes) {
    return ShmOffloadState.Sync, ShmCopyStatus.Ok;
  }

  let job_slot = state.shm_workers.find_free_shm_job_slot();
  if job_slot < 0 {
    let workers .= state.shm_workers;
    workers.queue_full += 1;
    let _ = workers.waiters.slot_queue_push(plan.owner.slot);
    srv.clients[plan.owner.slot].paused = true;

    return ShmOffloadState.Deferred, ShmCopyStatus.Ok;
  }

  guard srv.launch_shm_copy_job(state, job_slot, plan, arrival_ns) else {
    return ShmOffloadState.Failed, ShmCopyStatus.ReadError;
  }

  return ShmOffloadState.Deferred, ShmCopyStatus.Ok;
}

// Applies one terminal `ShmCopyResult` on the dispatch thread, rejecting stale or disconnected
// clients via generation checks while always releasing reserved quota and mappings cleanly.
//
// **Parameters**
//
// - `srv` — Wire server owning client slots and buffered masks.
// - `state` — Core state owning SHM images, quota accounting, and the worker pool.
// - `res` — Terminal completion emitted by a copy worker.
//
// **Returns**
//
// `true` if `res` matched an active in-flight job, `false` otherwise.
fn apply_shm_copy_result(srv: server::Server&, state: State&, res: ShmCopyResult) -> bool {
  var addr = res.addr;
  defer if addr != 0 { let _ = platform::munmap_anon(addr, res.byte_len as u64); }

  guard res.session_id == state.shm_workers.session_id else { return false; }

  var job = ShmInflightJob {};
  guard state.shm_workers.take_inflight_shm_job(res.job_id, job) else { return false; }

  let client = srv.live_client(job.owner.slot, job.owner.gen);
  if !client || client.closing {
    state.shm_workers.discarded += 1;
    state.release_shm_copy_quota(job.owner, job.byte_len);
    return true;
  }

  var ready_img = ds::Handle {};
  if res.status == ShmCopyStatus.Ok && addr != 0 {
    let owned = addr;
    addr = 0;
    ready_img = state.commit_mapped_shm_image(job, owned);
  } else {
    state.release_shm_copy_quota(job.owner, job.byte_len);
  }

  let slot = job.owner.slot;
  state.shm_workers.ready[slot] = ShmReadyCopy {
    done: true,
    gen: job.owner.gen,
    image: ready_img,
    status: res.status,
    arrival_ns: job.arrival_ns,
    fstat_ns: res.fstat_ns,
    alloc_ns: res.alloc_ns,
    read_ns: res.read_ns,
  };

  client.paused = false;
  srv.buffered_mask = srv.buffered_mask | server::slot_bit(slot);

  return true;
}

// Drains the worker completion eventfd, processes every ready completion, and wakes FIFO waiters.
//
// **Parameters**
//
// - `srv` — Wire server owning client slots and buffered masks.
// - `state` — Core state owning the SHM worker pool.
fn poll_shm_workers(srv: server::Server&, state: State&) {
  let _ = platform::wakeup_drain(state.shm_workers.wake_fd);

  loop {
    let res, found = qpoll<ShmCopyResult>();
    if !found { break; }

    let _ = srv.apply_shm_copy_result(state, res);
  }

  loop {
    let res, found = qpoll<ShmMetaResult>();
    if !found { break; }

    let _ = srv.apply_shm_meta_result(state, res);
  }

  srv.wake_pending_shm_waiters(state);
}

// Drains remaining copy, metadata, and exit queues during worker teardown.
fn drain_stopped_shm_queues(state: State&) {
  loop {
    let res, found = qpoll<ShmCopyResult>();
    if !found { break; }

    var job = ShmInflightJob {};
    if res.session_id == state.shm_workers.session_id && state.shm_workers.take_inflight_shm_job(res.job_id, job) {
      state.shm_workers.discarded += 1;
      state.release_shm_copy_quota(job.owner, job.byte_len);
    }

    if res.addr != 0 {
      let _ = platform::munmap_anon(res.addr, res.byte_len as u64);
    }
  }

  loop {
    let job, found = qpoll<ShmCopyJob>();
    if !found { break; }

    if !job.quit && job.fd >= 0 {
      platform::close_fd(job.fd);
    }
  }

  state.drain_stopped_shm_meta_queues();

  loop {
    let _, found = qpoll<ShmWorkerExit>();
    if !found { break; }
  }
}

// Waits up to `SHM_SHUTDOWN_GRACE_MS` for every started SHM copy and metadata worker to report exit.
fn wait_shm_worker_exits(state: State&, exited: bool[:]) -> i64 {
  let workers .= state.shm_workers;
  var remaining: i64 = 0;

  for i in SHM_WORKER_COUNT {
    if workers.workers[i] >= 0 {
      remaining += 1;
    } else {
      exited[i] = true;
    }
  }

  if state.shm_meta.worker >= 0 {
    remaining += 1;
  } else {
    exited[SHM_META_WORKER_SLOT] = true;
  }

  let deadline_ns = clock_ns() + SHM_SHUTDOWN_GRACE_MS * SHM_NS_PER_MS;
  while remaining > 0 {
    let rem_ns = deadline_ns - clock_ns();
    if rem_ns <= 0 { break; }

    let wait_ms = (rem_ns + SHM_NS_PER_MS - 1) / SHM_NS_PER_MS;
    let exit_msg, ok = qget<ShmWorkerExit>(wait_ms);
    if !ok { break; }

    if exit_msg.session_id != workers.session_id { continue; }

    let slot = exit_msg.slot as i64;
    if slot >= 0 && slot < exited.len && !exited[slot] {
      exited[slot] = true;
      remaining -= 1;
    }
  }

  return remaining;
}

// Joins one worker thread when its exit notice was received before shutdown timeout.
fn join_worker_if_exited(worker_id: i64&, done: bool) {
  if worker_id >= 0 && done {
    let id = worker_id;
    worker_id = -1;
    let _ = thread_wait(id);
  }
}

// Releases remaining copy-pool reservations, ready images, client pause flags, and waiter state.
fn reset_shm_copy_pool(srv: server::Server&, state: State&) {
  for i in SHM_MAX_INFLIGHT {
    if state.shm_workers.jobs[i].active {
      let job = state.shm_workers.jobs[i];
      state.shm_workers.jobs[i] = ShmInflightJob {};
      state.shm_workers.inflight -= 1;
      state.release_shm_copy_quota(job.owner, job.byte_len);
    }
  }

  for i in server::MAX_CLIENTS {
    state.release_ready_shm_copy(i as i32);
    if i < srv.clients.len {
      srv.clients[i].paused = false;
    }
  }

  state.shm_workers.waiters.slot_queue_clear();
}

// Stops all SHM copy and metadata workers with a bounded shutdown grace window, joins every
// worker that exits in time, reclaims pending resources, and closes the completion eventfd
// only when every worker has exited cleanly.
//
// **Parameters**
//
// - `srv` — Wire server owning epoll and client pause flags.
// - `state` — Core state owning the SHM worker pools, images, and accounting.
//
// **Returns**
//
// `true` when all workers exited cleanly (or were never started).
// `false` if one or more workers timed out (marks the pool poisoned and keeps `wake_fd` open
// so a late worker cannot signal a recycled numeric descriptor).
fn stop_shm_workers(srv: server::Server&, state: State&) -> bool {
  if !state.shm_workers.started {
    return !state.shm_workers.poisoned && !shm_queue_poisoned;
  }

  let session_id = state.shm_workers.session_id;
  for _ in SHM_WORKER_COUNT {
    let _ = qput(ShmCopyJob { quit: true, session_id: session_id, .. });
  }

  let _ = qput(ShmMetaJob { quit: true, session_id: session_id, .. });

  var exited = default<bool[SHM_TOTAL_WORKERS]>();
  let timed_out = state.wait_shm_worker_exits(exited);

  for i in SHM_WORKER_COUNT {
    join_worker_if_exited(state.shm_workers.workers[i], exited[i]);
  }

  join_worker_if_exited(state.shm_meta.worker, exited[SHM_META_WORKER_SLOT]);

  if state.shm_workers.wake_fd >= 0 && srv.epfd >= 0 {
    let _ = platform::poll_del(srv.epfd, state.shm_workers.wake_fd);
  }

  if timed_out == 0 {
    state.drain_stopped_shm_queues();
  }

  srv.reset_shm_copy_pool(state);
  state.reset_shm_meta_pool();
  state.shm_workers.started = false;

  if timed_out > 0 {
    state.shm_workers.poisoned = true;
    shm_queue_poisoned = true;

    // leave job queues, unjoined worker IDs, and wake_fd intact so late workers still receive quit sentinels
    log::warn("wayland", "shm worker timed out during shutdown; poisoning worker pool process-wide") {
      it.int("workers", timed_out);
    };

    return false;
  }

  platform::close_fd(state.shm_workers.wake_fd);
  state.shm_workers.wake_fd = -1;
  shm_queue_active = false;

  return true;
}
