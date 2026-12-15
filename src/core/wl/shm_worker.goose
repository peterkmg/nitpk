// Bounded SHM copy worker lifecycle, job submission, completion handling, and teardown.
namespace core;

import os;

import .shm_meta;
import .shm_worker_io;
import .shm_worker_queue;
import src.log.log;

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
// `false` if setup failed (synchronous copying remains active).
fn start_shm_workers(state: State&, epfd: i32) -> bool {
  if state.shm_workers.started {
    return true;
  }

  guard epfd >= 0 else { return false; }

  let wake_fd = linux::eventfd_create(0, linux::EFD_CLOEXEC | linux::EFD_NONBLOCK);
  guard wake_fd >= 0 else {
    log::warn("core", "failed to create shm worker eventfd; using synchronous copies");
    return false;
  }

  guard linux::epoll_ctl(epfd, linux::EPOLL_CTL_ADD, wake_fd, linux::EPOLLIN, wire::TAG_SHM_WORKER) else {
    log::warn("core", "failed to register shm worker eventfd with epoll; using synchronous copies");
    linux::close_fd(wake_fd);
    return false;
  }

  qlimit<ShmCopyJob>(SHM_JOB_QUEUE_LIMIT);
  qlimit<ShmCopyResult>(SHM_RESULT_QUEUE_LIMIT);
  qlimit<ShmMetaJob>(SHM_META_JOB_QUEUE_LIMIT);
  qlimit<ShmMetaResult>(SHM_META_RESULT_QUEUE_LIMIT);
  qlimit<ShmWorkerExit>(SHM_EXIT_QUEUE_LIMIT);

  state.shm_workers.wake_fd = wake_fd;
  state.shm_workers.started = true;
  for i in SHM_WORKER_COUNT {
    state.shm_workers.workers[i] = thread_spawn(shm_copy_worker, wake_fd, i as i32);
  }
  state.shm_meta.worker = thread_spawn(shm_meta_worker, wake_fd, SHM_META_WORKER_SLOT as i32);

  return true;
}

// Duplicates the backing FD, enqueues the copy job, charges reserved quota, and records the active slot.
fn launch_shm_copy_job(
  srv: wire::Server&,
  state: State&,
  job_slot: i64,
  backing: ShmBacking,
  buf: ShmBuffer,
  meta: ShmInflightJob,
) -> bool {
  let dup_fd = linux::dup_fd_cloexec(backing.fd, 0);
  guard dup_fd >= 0 else { return false; }

  let end_offset = buf.offset + (buf.stride as i64) * buf.height;
  let job = ShmCopyJob {
    quit: false,
    job_id: meta.job_id,
    fd: dup_fd,
    offset: buf.offset,
    width: buf.width,
    height: buf.height,
    stride: buf.stride,
    row_bytes: meta.row_bytes,
    copy_bytes: meta.byte_len,
    end_offset: end_offset,
    shrink_sealed: backing.shrink_sealed,
    tracing: log::frame_trace_enabled(),
  };

  guard qput(job) else {
    linux::close_fd(dup_fd);
    return false;
  }

  reserve_shm_copy_quota(state, meta.owner, meta.byte_len);
  state.shm_workers.jobs[job_slot] = meta;
  state.shm_workers.inflight += 1;
  if state.shm_workers.inflight > state.shm_workers.peak_inflight {
    state.shm_workers.peak_inflight = state.shm_workers.inflight;
  }

  srv.clients[meta.owner.slot].paused = true;
  return true;
}

// Submits a validated replacement copy to a bounded worker or parks the client in FIFO order
// when all worker slots are busy. Reserves byte quota before launch so concurrent jobs stay bounded.
//
// **Parameters**
//
// - `srv` — Wire server owning client pause state.
// - `state` — Core state owning buffers, backings, limits, and the worker pool.
// - `buffer_handle` — Validated `ShmBuffer` handle.
// - `owner` — Live client handle `(slot, gen)`.
// - `arrival_ns` — Original socket-arrival timestamp for frame tracing.
//
// **Returns**
//
// `(ShmOffloadState.Sync, Ok)` to run synchronously, `(Deferred, Ok)` when paused for worker
// execution or queue capacity, or `(Failed, error_status)` on validation or submission failure.
fn try_offload_shm_copy(
  srv: wire::Server&,
  state: State&,
  buffer_handle: Handle,
  owner: Handle,
  arrival_ns: i64,
) -> ShmOffloadState, ShmCopyStatus {
  let buf_entry = live_slot(state.shm_buffers, buffer_handle);
  guard buf_entry else { return ShmOffloadState.Failed, ShmCopyStatus.InvalidBuffer; }

  let buf = buf_entry;
  let backing_entry = live_slot(state.shm_backings, buf.backing);
  guard backing_entry else { return ShmOffloadState.Failed, ShmCopyStatus.InvalidBuffer; }

  let backing = backing_entry;
  guard backing.fd >= 0 else { return ShmOffloadState.Failed, ShmCopyStatus.InvalidBuffer; }

  let _, layout_ok = validate_shm_layout(buf.offset, buf.width, buf.height, buf.stride, backing.size);
  guard layout_ok else { return ShmOffloadState.Failed, ShmCopyStatus.OutOfRange; }

  let row_bytes: i64 = buf.width * SHM_BYTES_PER_PIXEL;
  let copy_bytes = row_bytes * buf.height;

  if !should_offload_shm_copy(state, backing, buf, row_bytes, copy_bytes) {
    return ShmOffloadState.Sync, ShmCopyStatus.Ok;
  }

  guard can_reserve_copy(state, owner, copy_bytes) else { return ShmOffloadState.Failed, ShmCopyStatus.LimitExceeded; }

  let job_slot = find_free_shm_job_slot(state.shm_workers);
  if job_slot < 0 {
    state.shm_workers.queue_full += 1;
    enqueue_shm_waiter(state.shm_workers, owner.slot);
    srv.clients[owner.slot].paused = true;
    return ShmOffloadState.Deferred, ShmCopyStatus.Ok;
  }

  let job_id = state.shm_workers.next_job_id;
  state.shm_workers.next_job_id += 1;
  let meta = ShmInflightJob {
    active: true,
    job_id: job_id,
    owner: owner,
    format: buf.format,
    width: buf.width,
    height: buf.height,
    row_bytes: row_bytes,
    byte_len: copy_bytes,
    arrival_ns: arrival_ns,
  };

  guard launch_shm_copy_job(srv, state, job_slot, backing, buf, meta) else {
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
fn apply_shm_copy_result(srv: wire::Server&, state: State&, res: ShmCopyResult) -> bool {
  var match_slot: i64 = -1;
  for i in SHM_MAX_INFLIGHT {
    if state.shm_workers.jobs[i].active && state.shm_workers.jobs[i].job_id == res.job_id {
      match_slot = i;
      break;
    }
  }

  guard match_slot >= 0 else {
    if res.addr != 0 { let _ = linux::munmap_anon(res.addr, res.byte_len as u64); }
    return false;
  }

  let job = state.shm_workers.jobs[match_slot];
  state.shm_workers.jobs[match_slot] = ShmInflightJob {};
  state.shm_workers.inflight -= 1;
  state.shm_workers.completed += 1;

  let client = wire::live_client(srv, job.owner.slot, job.owner.gen);
  if !client || client.closing {
    state.shm_workers.discarded += 1;
    release_shm_copy_quota(state, job.owner, job.byte_len);
    if res.addr != 0 { let _ = linux::munmap_anon(res.addr, res.byte_len as u64); }
    return true;
  }

  var ready_img = Handle {};
  if res.status == ShmCopyStatus.Ok && res.addr != 0 {
    ready_img = commit_mapped_shm_image(state, job, res.addr);
  } else {
    release_shm_copy_quota(state, job.owner, job.byte_len);
    if res.addr != 0 { let _ = linux::munmap_anon(res.addr, res.byte_len as u64); }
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
  srv.buffered_mask = srv.buffered_mask | wire::slot_bit(slot);
  return true;
}

// Drains the worker completion eventfd, processes every ready completion, and wakes FIFO waiters.
//
// **Parameters**
//
// - `srv` — Wire server owning client slots and buffered masks.
// - `state` — Core state owning the SHM worker pool.
fn poll_shm_workers(srv: wire::Server&, state: State&) {
  let _ = linux::eventfd_drain(state.shm_workers.wake_fd);

  loop {
    let res, found = qpoll<ShmCopyResult>();
    if !found { break; }

    let _ = apply_shm_copy_result(srv, state, res);
  }

  loop {
    let res, found = qpoll<ShmMetaResult>();
    if !found { break; }

    let _ = apply_shm_meta_result(srv, state, res);
  }

  wake_shm_waiters(srv, state);
  wake_shm_meta_waiters(srv, state);
}

// Cancels waiter registration and releases any unconsumed completed copy or metadata state for a
// disconnecting client. In-flight worker jobs finish logically cancelled via generation checks.
//
// **Parameters**
//
// - `state` — Core state owning the SHM worker pools and images.
// - `client_slot` — Disconnecting client slot index.
fn cancel_client_shm_work(state: State&, client_slot: i32) {
  guard client_slot >= 0 && client_slot < wire::MAX_CLIENTS;

  remove_shm_waiter(state.shm_workers, client_slot);

  let ready = state.shm_workers.ready[client_slot];
  state.shm_workers.ready[client_slot] = ShmReadyCopy {};
  if is_set(ready.image) {
    let _ = release_shm_image(state, ready.image);
  }

  cancel_client_shm_meta(state, client_slot);
}

// Drains remaining copy, metadata, and exit queues during worker teardown.
fn drain_stopped_shm_queues(state: State&) {
  loop {
    let res, found = qpoll<ShmCopyResult>();
    if !found { break; }

    for i in SHM_MAX_INFLIGHT {
      if state.shm_workers.jobs[i].active && state.shm_workers.jobs[i].job_id == res.job_id {
        let job = state.shm_workers.jobs[i];
        state.shm_workers.jobs[i] = ShmInflightJob {};
        state.shm_workers.inflight -= 1;
        state.shm_workers.completed += 1;
        state.shm_workers.discarded += 1;
        release_shm_copy_quota(state, job.owner, job.byte_len);
        break;
      }
    }

    if res.addr != 0 {
      let _ = linux::munmap_anon(res.addr, res.byte_len as u64);
    }
  }

  loop {
    let job, found = qpoll<ShmCopyJob>();
    if !found { break; }
    if !job.quit && job.fd >= 0 {
      linux::close_fd(job.fd);
    }
  }

  drain_stopped_shm_meta_queues(state);

  loop {
    let _, found = qpoll<ShmWorkerExit>();
    if !found { break; }
  }
}

// Waits up to `SHM_SHUTDOWN_GRACE_MS` for every started SHM copy and metadata worker to report exit.
fn wait_shm_worker_exits(state: State&, exited: bool[:]) -> i64 {
  var remaining: i64 = 0;
  for i in SHM_WORKER_COUNT {
    if state.shm_workers.workers[i] != 0 {
      remaining += 1;
    } else {
      exited[i] = true;
    }
  }
  if state.shm_meta.worker != 0 {
    remaining += 1;
  } else {
    exited[SHM_META_WORKER_SLOT] = true;
  }

  let deadline_ns = clock_ns() + SHM_SHUTDOWN_GRACE_MS * 1_000_000;
  while remaining > 0 {
    let rem_ns = deadline_ns - clock_ns();
    if rem_ns <= 0 { break; }

    let wait_ms = (rem_ns + 999_999) / 1_000_000;
    let exit_msg, ok = qget<ShmWorkerExit>(wait_ms);
    if !ok { break; }

    let slot = exit_msg.slot as i64;
    if slot >= 0 && slot < exited.len && !exited[slot] {
      exited[slot] = true;
      remaining -= 1;
    }
  }

  return remaining;
}

// Releases remaining copy-pool reservations, ready images, client pause flags, and waiter state.
fn reset_shm_copy_pool(srv: wire::Server&, state: State&) {
  for i in SHM_MAX_INFLIGHT {
    if state.shm_workers.jobs[i].active {
      let job = state.shm_workers.jobs[i];
      state.shm_workers.jobs[i] = ShmInflightJob {};
      state.shm_workers.inflight -= 1;
      release_shm_copy_quota(state, job.owner, job.byte_len);
    }
  }

  for i in 64 as i64 {
    let ready = state.shm_workers.ready[i];
    state.shm_workers.ready[i] = ShmReadyCopy {};
    if is_set(ready.image) {
      let _ = release_shm_image(state, ready.image);
    }
    if i < srv.clients.len {
      srv.clients[i].paused = false;
    }
  }

  state.shm_workers.wait_head = 0;
  state.shm_workers.wait_len = 0;
  state.shm_workers.wait_mask = 0;
  for i in 64 as i64 {
    state.shm_workers.wait_ring[i] = -1;
  }
}

// Stops all SHM copy and metadata workers with a bounded shutdown grace window, joins every
// worker that exits in time, reclaims pending resources, and closes the completion eventfd.
//
// **Parameters**
//
// - `srv` — Wire server owning epoll and client pause flags.
// - `state` — Core state owning the SHM worker pools, images, and accounting.
fn stop_shm_workers(srv: wire::Server&, state: State&) {
  if !state.shm_workers.started {
    return;
  }

  for _ in SHM_WORKER_COUNT {
    let _ = qput(ShmCopyJob {
      quit: true,
      ..
    });
  }
  let _ = qput(ShmMetaJob {
    quit: true,
    ..
  });

  var exited: bool[SHM_TOTAL_WORKERS] = [false; SHM_TOTAL_WORKERS];
  let timed_out = wait_shm_worker_exits(state, exited);

  for i in SHM_WORKER_COUNT {
    let worker_id = state.shm_workers.workers[i];
    state.shm_workers.workers[i] = 0;
    if worker_id != 0 && exited[i] {
      let _ = thread_wait(worker_id);
    }
  }
  let meta_id = state.shm_meta.worker;
  state.shm_meta.worker = 0;
  if meta_id != 0 && exited[SHM_META_WORKER_SLOT] {
    let _ = thread_wait(meta_id);
  }
  if timed_out > 0 {
    log::warn("core", "shm worker timed out during shutdown; exiting without join") {
      it.int("workers", timed_out);
    };
  }

  drain_stopped_shm_queues(state);
  reset_shm_copy_pool(srv, state);
  reset_shm_meta_pool(state);

  if state.shm_workers.wake_fd >= 0 {
    if srv.epfd >= 0 {
      let _ = linux::epoll_ctl(srv.epfd, linux::EPOLL_CTL_DEL, state.shm_workers.wake_fd, 0, 0);
    }
    linux::close_fd(state.shm_workers.wake_fd);
    state.shm_workers.wake_fd = -1;
  }

  state.shm_workers.started = false;
}
