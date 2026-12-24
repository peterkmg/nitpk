// Deterministic SHM worker race tests: out-of-order completion, FIFO saturation, disconnect,
// generation reuse, worker error reporting, quota enforcement, and shutdown cleanup.
namespace shm_worker_race_test;

import slice_pool;

import goosetest;
import native.linux;
import src.platform.os;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.reactor.event_loop;
import src.reactor.scheduler;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.shm.worker;
import src.wayland.shm.worker_io;
import src.wayland.shm.worker_queue;
import src.wayland.state;
import tests.common.live.peer;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

// Sends pool, buffer, and toplevel initial configure requests on `peer`.
fn send_setup(t: goosetest::Test&, peer: live::Peer&, fd: i32, size: i32) -> u32, u32 {
  let pool_id = live::send_create_pool(t, peer, fd, size);
  let buf_id = live::send_create_buffer(t, peer, pool_id, live::ShmBufferSpec {
    width: 1024,
    height: 1024,
    stride: 4096,
    ..
  });
  let comp = peer.alloc_id();
  let wm = peer.alloc_id();
  let surf = peer.alloc_id();
  peer.xdg_id = peer.alloc_id();
  let top = peer.alloc_id();

  var req: u8[>..] = [];
  wl_req::req_registry_bind(req, peer.registry_id, wayland::GLOBAL_COMPOSITOR, wl::COMPOSITOR_INTERFACE, 1, comp);
  wl_req::req_registry_bind(req, peer.registry_id, wayland::GLOBAL_XDG_WM_BASE, xdg::WM_BASE_INTERFACE, 1, wm);
  wl_req::req_compositor_create_surface(req, comp, surf);
  xdg_req::req_wm_base_get_xdg_surface(req, wm, peer.xdg_id, surf);
  xdg_req::req_surface_get_toplevel(req, peer.xdg_id, top);
  wl_req::req_surface_commit(req, surf);
  t.assert_true(platform::socket_write(peer.peer_fd, req));
  return surf, buf_id;
}

// Sends `ack_configure`, `attach`, `commit`, and trailing `wl_display.sync`.
fn send_commit_sync(t: goosetest::Test&, peer: live::Peer&, surf: u32, buf_id: u32) -> u32 {
  var req: u8[>..] = [];
  if peer.configure_serial != 0 {
    xdg_req::req_surface_ack_configure(req, peer.xdg_id, peer.configure_serial);
  }
  wl_req::req_surface_attach(req, surf, buf_id, 0, 0);
  wl_req::req_surface_commit(req, surf);
  let sync_id = peer.alloc_id();
  wl_req::req_display_sync(req, wire::DISPLAY_ID, sync_id);
  t.assert_true(platform::socket_write(peer.peer_fd, req));
  return sync_id;
}

// Drains any unconsumed worker jobs or results left by a deterministic queue test.
fn drain_queues() {
  loop {
    let job, found = qpoll<wayland::ShmCopyJob>();
    if !found { break; }
    if !job.quit && job.fd >= 0 { platform::close_fd(job.fd); }
  }

  loop {
    let res, found = qpoll<wayland::ShmCopyResult>();
    if !found { break; }
    if res.addr != 0 { let _ = linux::munmap_anon(res.addr, res.byte_len as u64); }
  }
}

// Finishes out-of-order completion, FIFO wakeup, parked disconnect, and remaining jobs.
fn drive_fifo_completion_steps(
  t: goosetest::Test&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  p3_slot: i32,
) -> wayland::ShmCopyJob, wayland::ShmCopyJob {
  let j0, ok0 = qpoll<wayland::ShmCopyJob>();
  let j1, ok1 = qpoll<wayland::ShmCopyJob>();
  t.assert_true(ok0 && ok1);

  t.assert_true(wayland::apply_shm_copy_result(srv, state, j1.execute_shm_copy_job()));
  wayland::wake_shm_waiters(srv, state);
  wayland::disconnect_client(srv, rx, tx, state, p3_slot);
  t.assert_eq(0, state.shm_workers.waiters.len);

  var rt = reactor::Loop {};
  t.assert_true(live::step(srv, rx, tx, state, rt));
  let j2, ok2 = qpoll<wayland::ShmCopyJob>();
  t.assert_true(ok2);
  return j0, j2;
}

// Attaches, binds SHM, and stages a 1024x1024 toplevel buffer on `peer`.
fn attach_and_setup(
  t: goosetest::Test&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  peer: live::Peer&,
) {
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer);
}

// Exercises 4 saturated clients across 2 worker slots with out-of-order completion and FIFO wakeup.
fn run_saturation_and_fifo_scenario(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  live::init_server(t, srv, true);
  qlimit<wayland::ShmCopyJob>(wayland::SHM_JOB_QUEUE_LIMIT);
  qlimit<wayland::ShmCopyResult>(wayland::SHM_RESULT_QUEUE_LIMIT);
  state.shm_workers.started = true;
  defer {
    state.shm_workers.started = false;
    drain_queues();
    live::teardown_server(srv, rx, tx, state);
  }

  let size: i64 = 4 * 1024 * 1024;
  let fd = os_fd::make_memfd(t, size);
  defer platform::close_fd(fd);

  var p0 = live::Peer {};
  var p1 = live::Peer {};
  var p2 = live::Peer {};
  var p3 = live::Peer {};
  attach_and_setup(t, srv, rx, tx, state, p0);
  attach_and_setup(t, srv, rx, tx, state, p1);
  attach_and_setup(t, srv, rx, tx, state, p2);
  attach_and_setup(t, srv, rx, tx, state, p3);
  defer {
    p0.close_fd();
    p1.close_fd();
    p2.close_fd();
    p3.close_fd();
  }

  let s0, b0 = send_setup(t, p0, fd, size as i32);
  let s1, b1 = send_setup(t, p1, fd, size as i32);
  let s2, b2 = send_setup(t, p2, fd, size as i32);
  let s3, b3 = send_setup(t, p3, fd, size as i32);
  live::pump(t, srv, rx, tx, state);
  let _ = p0.drain() + p1.drain() + p2.drain() + p3.drain();

  let sync0 = send_commit_sync(t, p0, s0, b0);
  step_once(t, srv, rx, tx, state);
  let sync1 = send_commit_sync(t, p1, s1, b1);
  step_once(t, srv, rx, tx, state);
  let sync2 = send_commit_sync(t, p2, s2, b2);
  step_once(t, srv, rx, tx, state);
  let _ = send_commit_sync(t, p3, s3, b3);
  step_once(t, srv, rx, tx, state);
  t.assert_eq(2, state.shm_workers.inflight);
  t.assert_eq(2, state.shm_workers.waiters.len);
  t.assert_eq(2, state.shm_workers.queue_full);
  t.assert_eq(size * 2, state.shm.total_copy_bytes);

  let j0, j2 = drive_fifo_completion_steps(t, srv, rx, tx, state, p3.slot);
  let _ = p0.drain() + p1.drain();
  t.assert_eq(0, p0.released_buffers.len);
  live::assert_sync_done(t, p1, sync1);
  complete_and_apply(t, srv, state, j0);
  complete_and_apply(t, srv, state, j2);
  live::pump(t, srv, rx, tx, state);
  let _ = p0.drain() + p2.drain();
  live::assert_sync_done(t, p0, sync0);
  live::assert_sync_done(t, p2, sync2);
  t.assert_eq((size * 3) as u64, state.shm.total_copied_bytes);
  t.assert_eq(0, state.shm_workers.inflight);
}

// Steps the server loop once with a fresh scheduler.
fn step_once(
  t: goosetest::Test&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) {
  var rt = reactor::Loop {};
  t.assert_true(live::step(srv, rx, tx, state, rt));
}

// Executes one job on the calling thread and applies its terminal result to `state`.
fn complete_and_apply(t: goosetest::Test&, srv: server::Server&, state: wayland::State&, job: wayland::ShmCopyJob) {
  t.assert_true(wayland::apply_shm_copy_result(srv, state, job.execute_shm_copy_job()));
}

fn test_shm_worker_fifo_and_out_of_order(t: goosetest::Test&) {
  let fd_base = os_fd::probe_lowest_fd(t);
  run_saturation_and_fifo_scenario(t);
  t.assert_eq(fd_base, os_fd::probe_lowest_fd(t));
}

// Verifies worker-detected truncation posts SHM_ERROR_INVALID_FD with no release or leak.
fn assert_worker_shrink_error(
  t: goosetest::Test&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  peer: live::Peer&,
) {
  let size: i64 = 4 * 1024 * 1024;
  let shrink_fd = os_fd::make_memfd(t, size);
  defer platform::close_fd(shrink_fd);
  let f_surf, f_buf = send_setup(t, peer, shrink_fd, size as i32);
  live::pump(t, srv, rx, tx, state);
  let _ = peer.drain();
  t.assert_eq(0, linux::ftruncate(shrink_fd, 128));
  let _ = send_commit_sync(t, peer, f_surf, f_buf);

  var rt = reactor::Loop {};
  t.assert_true(live::step(srv, rx, tx, state, rt));

  let shrink_job, got_shrink = qpoll<wayland::ShmCopyJob>();
  t.assert_true(got_shrink);
  let shrink_res = shrink_job.execute_shm_copy_job();
  t.assert_eq(wayland::ShmCopyStatus.BackingTruncated, shrink_res.status);
  t.assert_eq(0, shrink_res.addr);
  t.assert_true(wayland::apply_shm_copy_result(srv, state, shrink_res));

  live::pump(t, srv, rx, tx, state);
  let _ = peer.drain();
  live::assert_error(t, peer, f_buf, wl::SHM_ERROR_INVALID_FD);
  t.assert_eq(0, peer.released_buffers.len);
  t.assert_eq(0, state.shm.total_copy_bytes);
  t.assert_eq(0, state.shm_images.live);
}

// Exercises disconnect + slot/gen reuse before late completion, worker shrink error, and cleanup.
fn run_disconnect_gen_reuse_scenario(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  live::init_server(t, srv, true);
  qlimit<wayland::ShmCopyJob>(wayland::SHM_JOB_QUEUE_LIMIT);
  qlimit<wayland::ShmCopyResult>(wayland::SHM_RESULT_QUEUE_LIMIT);
  state.shm_workers.started = true;
  defer {
    let _ = wayland::stop_shm_workers(srv, state);
    drain_queues();
    live::teardown_server(srv, rx, tx, state);
  }

  let size: i64 = 4 * 1024 * 1024;
  let fd = os_fd::make_memfd(t, size);
  defer platform::close_fd(fd);

  var old_peer = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, old_peer);
  defer old_peer.close_fd();
  let old_slot = old_peer.slot;
  let old_surf, old_buf = send_setup(t, old_peer, fd, size as i32);
  live::pump(t, srv, rx, tx, state);
  let _ = old_peer.drain();
  let _ = send_commit_sync(t, old_peer, old_surf, old_buf);

  var rt = reactor::Loop {};
  t.assert_true(live::step(srv, rx, tx, state, rt));
  let old_job, got_old = qpoll<wayland::ShmCopyJob>();
  t.assert_true(got_old);
  t.assert_eq(size, state.shm.total_copy_bytes);

  wayland::disconnect_client(srv, rx, tx, state, old_slot);
  t.assert_eq(size, state.shm.total_copy_bytes);

  // fresh client reuses the same slot with a newer generation while old_job is still in flight
  var fresh = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, fresh);
  defer fresh.close_fd();
  t.assert_eq(old_slot, fresh.slot);

  t.assert_true(wayland::apply_shm_copy_result(srv, state, old_job.execute_shm_copy_job()));
  t.assert_eq(1, state.shm_workers.discarded);
  t.assert_eq(0, state.shm.total_copy_bytes);
  t.assert_eq(0, state.shm.total_copied_bytes);
  live::assert_sync(t, srv, rx, tx, state, fresh);

  assert_worker_shrink_error(t, srv, rx, tx, state, fresh);
}

fn test_shm_worker_cancel_gen_reuse_and_error(t: goosetest::Test&) {
  let fd_base = os_fd::probe_lowest_fd(t);
  run_disconnect_gen_reuse_scenario(t);
  t.assert_eq(fd_base, os_fd::probe_lowest_fd(t));
}

fn test_shm_worker_quota_and_shutdown(t: goosetest::Test&) {
  let fd_base = os_fd::probe_lowest_fd(t);
  {
    var srv = server::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var pixels = slice_pool<u8> {};
    var state = wayland::State {};
    state.pixels .= pixels;
    state.shm.limits.max_server_copy_bytes = 6 * 1024 * 1024;
    live::init_server(t, srv, true);
    qlimit<wayland::ShmCopyJob>(wayland::SHM_JOB_QUEUE_LIMIT);
    qlimit<wayland::ShmCopyResult>(wayland::SHM_RESULT_QUEUE_LIMIT);
    state.shm_workers.started = true;
    defer {
      let _ = wayland::stop_shm_workers(srv, state);
      drain_queues();
      live::teardown_server(srv, rx, tx, state);
    }

    let size: i64 = 4 * 1024 * 1024;
    let fd = os_fd::make_memfd(t, size);
    defer platform::close_fd(fd);

    var a = live::Peer {};
    var b = live::Peer {};
    attach_and_setup(t, srv, rx, tx, state, a);
    attach_and_setup(t, srv, rx, tx, state, b);
    defer {
      a.close_fd();
      b.close_fd();
    }

    let sa,
    ba = send_setup(t, a, fd, size as i32);
    let sb,
    bb = send_setup(t, b, fd, size as i32);
    live::pump(t, srv, rx, tx, state);
    let _ = a.drain() + b.drain();

    // first 4 MiB job reserves 4 MiB; second 4 MiB commit exceeds 6 MiB server cap
    var rt = reactor::Loop {};
    let _ = send_commit_sync(t, a, sa, ba);
    t.assert_true(live::step(srv, rx, tx, state, rt));
    let _ = send_commit_sync(t, b, sb, bb);
    t.assert_true(live::step(srv, rx, tx, state, rt));
    let _ = b.drain();

    t.assert_eq(1, state.shm_workers.inflight);
    t.assert_eq(size, state.shm.total_copy_bytes);
    live::assert_error(t, b, wire::DISPLAY_ID, wl::DISPLAY_ERROR_NO_MEMORY);

    // stopping workers with an in-flight job reclaims its FD and quota cleanly
    let _ = wayland::stop_shm_workers(srv, state);
    t.assert_eq(0, state.shm_workers.inflight);
    t.assert_eq(0, state.shm.total_copy_bytes);
  }

  t.assert_eq(fd_base, os_fd::probe_lowest_fd(t));
}
