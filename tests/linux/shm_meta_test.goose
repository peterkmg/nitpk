// Behavioral and race tests for the dedicated SHM metadata worker and shutdown cleanup.
namespace shm_meta_test;

import os;
import slice_pool;

import goosetest;
import native.linux;
import src.core.dispatch;
import src.core.state;
import src.core.wl.shm_meta;
import src.core.wl.shm_worker;
import src.core.wl.shm_worker_io;
import src.core.wl.shm_worker_queue;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.runtime.event_loop;
import src.runtime.scheduler;
import src.wire.server;
import tests.common.live.peer;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

// Creates an unlinked regular file in `build/` so `F_GET_SEALS` returns `< 0` (non-shmem).
fn make_non_shmem_file(t: goosetest::Test&, size: i64) -> i32 {
  let stamp = clock_ns() as u64;
  var path: u8[>..] = [];
  var fd: i32 = -1;

  for attempt in 64 {
    path.clear();
    path.append("build/nitpk-meta-");
    os_fd::append_u64(path, stamp);
    path.push('-');
    os_fd::append_u64(path, attempt as u64);
    path.push(0);

    let flags = linux::O_RDWR | linux::O_CREAT | linux::O_EXCL | linux::O_CLOEXEC;
    fd = linux::open_with_mode(path[0], flags, 0x180);
    if fd >= 0 { break; }
  }

  t.assert_true(fd >= 0);
  t.assert_eq(0, linux::unlink(path[0]));
  if size > 0 {
    t.assert_eq(0, linux::ftruncate(fd, size));
  }
  t.assert_true(linux::get_fd_seals(fd) < 0);
  return fd;
}

// Sends `wl_shm.create_pool` followed by `wl_display.sync` on `peer`.
fn send_pool_and_sync(t: goosetest::Test&, peer: live::Peer&, fd: i32, size: i32) -> u32, u32 {
  let pool_id = live::send_create_pool(t, peer, fd, size);
  let sync_id = live::alloc_id(peer);
  var req: u8[>..] = [];
  wl_req::req_display_sync(req, wire::DISPLAY_ID, sync_id);
  t.assert_true(linux::socket_write(peer.peer_fd, req));
  return pool_id, sync_id;
}

// Sends `wl_shm_pool.resize` followed by `wl_display.sync` on `peer`.
fn send_resize_and_sync(t: goosetest::Test&, peer: live::Peer&, pool_id: u32, new_size: i32) -> u32 {
  let sync_id = live::alloc_id(peer);
  var req: u8[>..] = [];
  wl_req::req_shm_pool_resize(req, pool_id, new_size);
  wl_req::req_display_sync(req, wire::DISPLAY_ID, sync_id);
  t.assert_true(linux::socket_write(peer.peer_fd, req));
  return sync_id;
}

// Steps the server loop until `peer` finishes `sync_id` or receives a protocol error.
fn pump_until_sync_or_err(
  t: goosetest::Test&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  peer: live::Peer&,
) {
  var rt = runtime::Loop {};
  for _ in 64 {
    t.assert_true(live::step(srv, rx, tx, state, rt));
    let _ = live::drain(peer);
    if peer.done_ids.len > 0 || peer.has_error {
      return;
    }
  }

  t.assert_true(false);
}

// Asserts that `peer` finished `sync_id` without a protocol error and clears callback records.
fn assert_sync_ok(t: goosetest::Test&, peer: live::Peer&, sync_id: u32) {
  t.assert_true(!peer.has_error && peer.done_ids.len == 1 && peer.done_ids[0] == sync_id);
  peer.done_ids.clear();
}

// Drains any unconsumed copy or metadata jobs/results left by deterministic queue tests.
fn drain_all_queues() {
  loop {
    let job, found = qpoll<core::ShmCopyJob>();
    if !found { break; }
    if !job.quit && job.fd >= 0 { linux::close_fd(job.fd); }
  }
  loop {
    let res, found = qpoll<core::ShmCopyResult>();
    if !found { break; }
    if res.addr != 0 { let _ = linux::munmap_anon(res.addr, res.byte_len as u64); }
  }
  loop {
    let job, found = qpoll<core::ShmMetaJob>();
    if !found { break; }
    if !job.quit && job.fd >= 0 { linux::close_fd(job.fd); }
  }
  loop {
    let _, found = qpoll<core::ShmMetaResult>();
    if !found { break; }
  }
}

// Sends a 1024x1024 toplevel setup and stages an offloaded copy commit on `peer`.
fn stage_large_copy_peer(
  t: goosetest::Test&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  peer: live::Peer&,
) {
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer);
  let fd = os_fd::make_memfd(t, 4 * 1024 * 1024);
  defer linux::close_fd(fd);

  let pool_id = live::send_create_pool(t, peer, fd, 4 * 1024 * 1024);
  let buf_id = live::send_create_buffer(t, peer, pool_id, live::ShmBufferSpec {
    width: 1024,
    height: 1024,
    stride: 4096,
    ..
  });
  let comp = live::alloc_id(peer);
  let wm = live::alloc_id(peer);
  let surf = live::alloc_id(peer);
  peer.xdg_id = live::alloc_id(peer);
  let top = live::alloc_id(peer);

  var req: u8[>..] = [];
  wl_req::req_registry_bind(req, peer.registry_id, core::GLOBAL_COMPOSITOR, wl::COMPOSITOR_INTERFACE, 1, comp);
  wl_req::req_registry_bind(req, peer.registry_id, core::GLOBAL_XDG_WM_BASE, xdg::WM_BASE_INTERFACE, 1, wm);
  wl_req::req_compositor_create_surface(req, comp, surf);
  xdg_req::req_wm_base_get_xdg_surface(req, wm, peer.xdg_id, surf);
  xdg_req::req_surface_get_toplevel(req, peer.xdg_id, top);
  wl_req::req_surface_commit(req, surf);
  t.assert_true(linux::socket_write(peer.peer_fd, req));

  var rt = runtime::Loop {};
  t.assert_true(live::step(srv, rx, tx, state, rt));
  let _ = live::drain(peer);
  t.assert_true(peer.configure_serial != 0);

  req.clear();
  xdg_req::req_surface_ack_configure(req, peer.xdg_id, peer.configure_serial);
  wl_req::req_surface_attach(req, surf, buf_id, 0, 0);
  wl_req::req_surface_commit(req, surf);
  t.assert_true(linux::socket_write(peer.peer_fd, req));
  t.assert_true(live::step(srv, rx, tx, state, rt));
}

fn test_shm_meta_live_create_resize_and_pipe(t: goosetest::Test&) {
  let fd_before = os_fd::probe_lowest_fd(t);
  {
    var srv = wire::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var pixels = slice_pool<u8> {};
    var state = core::State {};
    live::init_server(t, srv, true);
    state.pixels .= pixels;
    t.assert_true(core::start_shm_workers(state, srv.epfd));
    defer {
      core::stop_shm_workers(srv, state);
      live::teardown_server(srv, rx, tx, state);
    }

    var p0 = live::Peer {};
    defer live::close_fd(p0);
    let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, p0);

    // shmem memfd stays synchronous and never touches the metadata worker
    let mfd = os_fd::make_memfd(t, 8192);
    defer linux::close_fd(mfd);
    let mpool,
    msync = send_pool_and_sync(t, p0, mfd, 4096);
    pump_until_sync_or_err(t, srv, rx, tx, state, p0);
    assert_sync_ok(t, p0, msync);
    let rsync = send_resize_and_sync(t, p0, mpool, 8192);
    pump_until_sync_or_err(t, srv, rx, tx, state, p0);
    assert_sync_ok(t, p0, rsync);
    t.assert_eq(0, state.shm_meta.completed);

    // non-shmem regular file offloads create_pool, grow resize, and undersized resize
    let disk_fd = make_non_shmem_file(t, 4096);
    defer linux::close_fd(disk_fd);
    let dpool,
    dsync = send_pool_and_sync(t, p0, disk_fd, 4096);
    pump_until_sync_or_err(t, srv, rx, tx, state, p0);
    assert_sync_ok(t, p0, dsync);
    t.assert_eq(1, state.shm_meta.completed);

    t.assert_eq(0, linux::ftruncate(disk_fd, 8192));
    let gsync = send_resize_and_sync(t, p0, dpool, 8192);
    pump_until_sync_or_err(t, srv, rx, tx, state, p0);
    assert_sync_ok(t, p0, gsync);
    t.assert_eq(2, state.shm_meta.completed);
    t.assert_eq(16384, state.shm.total_backing_bytes);

    let _ = send_resize_and_sync(t, p0, dpool, 16384);
    pump_until_sync_or_err(t, srv, rx, tx, state, p0);
    t.assert_true(p0.has_error && p0.error_code == wl::SHM_ERROR_INVALID_FD);
    t.assert_eq(3, state.shm_meta.completed);

    // non-regular pipe FD is rejected asynchronously with invalid_fd
    var p1 = live::Peer {};
    defer live::close_fd(p1);
    let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, p1);
    let pr,
    pw = os_fd::make_pipe(t);
    defer linux::close_fd(pr);
    defer linux::close_fd(pw);
    let _,
    _ = send_pool_and_sync(t, p1, pr, 4096);
    pump_until_sync_or_err(t, srv, rx, tx, state, p1);
    t.assert_true(p1.has_error && p1.error_code == wl::SHM_ERROR_INVALID_FD);
    t.assert_eq(4, state.shm_meta.completed);
  }
  t.assert_eq(fd_before, os_fd::probe_lowest_fd(t));
}

fn test_shm_meta_isolated_from_copy_workers(t: goosetest::Test&) {
  let fd_before = os_fd::probe_lowest_fd(t);
  {
    var srv = wire::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var pixels = slice_pool<u8> {};
    var state = core::State {};
    live::init_server(t, srv, true);
    state.pixels .= pixels;
    state.shm_workers.started = true;
    defer {
      drain_all_queues();
      state.shm_workers.started = false;
      live::teardown_server(srv, rx, tx, state);
    }

    // saturate both copy worker slots
    var c0 = live::Peer {};
    var c1 = live::Peer {};
    defer live::close_fd(c0);
    defer live::close_fd(c1);
    stage_large_copy_peer(t, srv, rx, tx, state, c0);
    stage_large_copy_peer(t, srv, rx, tx, state, c1);
    t.assert_eq(2, state.shm_workers.inflight);

    // non-shmem create_pool must still launch immediately on the dedicated metadata worker
    var m0 = live::Peer {};
    defer live::close_fd(m0);
    let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, m0);
    let disk_fd = make_non_shmem_file(t, 4096);
    defer linux::close_fd(disk_fd);
    let _,
    msync = send_pool_and_sync(t, m0, disk_fd, 4096);

    var rt = runtime::Loop {};
    t.assert_true(live::step(srv, rx, tx, state, rt));
    t.assert_eq(true, state.shm_meta.inflight);
    t.assert_eq(true, srv.clients[m0.slot].paused);
    t.assert_eq(0, state.shm_meta.wait_len);

    // complete the metadata job while copy workers remain saturated
    let mjob,
    mok = qpoll<core::ShmMetaJob>();
    t.assert_true(mok && core::apply_shm_meta_result(srv, state, core::execute_shm_meta_job(mjob)));
    pump_until_sync_or_err(t, srv, rx, tx, state, m0);
    assert_sync_ok(t, m0, msync);
    t.assert_eq(2, state.shm_workers.inflight);

    // verify reverse isolation: busy metadata worker does not block copy submission
    let _,
    _ = send_pool_and_sync(t, m0, disk_fd, 4096);
    t.assert_true(live::step(srv, rx, tx, state, rt));
    let cjob,
    cok = qpoll<core::ShmCopyJob>();
    t.assert_true(cok && core::apply_shm_copy_result(srv, state, core::execute_shm_copy_job(cjob)));

    var c2 = live::Peer {};
    defer live::close_fd(c2);
    stage_large_copy_peer(t, srv, rx, tx, state, c2);
    t.assert_true(state.shm_workers.inflight == 2 && state.shm_meta.inflight);
  }
  t.assert_eq(fd_before, os_fd::probe_lowest_fd(t));
}

// Drives parked disconnect, in-flight slot reuse, and FIFO wakeup for `test_shm_meta_fifo_disconnect_and_reuse`.
fn verify_fifo_disconnect_and_reuse(
  t: goosetest::Test&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  p1: live::Peer&,
) {
  let s0: i32 = 0;
  let s1: i32 = 1;
  let s2: i32 = 2;

  core::disconnect_client(srv, rx, tx, state, s2);
  t.assert_eq(1, state.shm_meta.wait_len);
  t.assert_eq(-1, state.shm_meta.pending_fd[s2]);

  core::disconnect_client(srv, rx, tx, state, s0);
  t.assert_eq(-1, state.shm_meta.pending_fd[s0]);
  var p3 = live::Peer {};
  defer live::close_fd(p3);
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, p3);
  t.assert_eq(s0, p3.slot);

  let j0, ok0 = qpoll<core::ShmMetaJob>();
  t.assert_eq(true, ok0);
  t.assert_eq(true, core::apply_shm_meta_result(srv, state, core::execute_shm_meta_job(j0)));
  t.assert_eq(1, state.shm_meta.discarded);
  t.assert_eq(false, srv.clients[p3.slot].paused);
  t.assert_eq(false, state.shm_meta.ready[p3.slot].done);

  var rt = runtime::Loop {};
  core::wake_shm_meta_waiters(srv, state);
  t.assert_true(live::step(srv, rx, tx, state, rt));
  let j1, ok1 = qpoll<core::ShmMetaJob>();
  t.assert_true(ok1 && core::apply_shm_meta_result(srv, state, core::execute_shm_meta_job(j1)));
  pump_until_sync_or_err(t, srv, rx, tx, state, p1);
  t.assert_eq(-1, state.shm_meta.pending_fd[s1]);
}

fn test_shm_meta_fifo_disconnect_and_reuse(t: goosetest::Test&) {
  let fd_before = os_fd::probe_lowest_fd(t);
  {
    var srv = wire::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var pixels = slice_pool<u8> {};
    var state = core::State {};
    live::init_server(t, srv, true);
    state.pixels .= pixels;
    state.shm_workers.started = true;
    defer {
      drain_all_queues();
      state.shm_workers.started = false;
      live::teardown_server(srv, rx, tx, state);
    }

    let disk_fd = make_non_shmem_file(t, 4096);
    defer linux::close_fd(disk_fd);

    var p0 = live::Peer {};
    var p1 = live::Peer {};
    var p2 = live::Peer {};
    defer live::close_fd(p0);
    defer live::close_fd(p1);
    defer live::close_fd(p2);

    let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, p0);
    let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, p1);
    let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, p2);
    t.assert_true(p0.slot == 0 && p1.slot == 1 && p2.slot == 2);

    var rt = runtime::Loop {};
    let _,
    _ = send_pool_and_sync(t, p0, disk_fd, 4096);
    t.assert_true(live::step(srv, rx, tx, state, rt));
    let _,
    sync1 = send_pool_and_sync(t, p1, disk_fd, 4096);
    t.assert_true(live::step(srv, rx, tx, state, rt));
    let _,
    _ = send_pool_and_sync(t, p2, disk_fd, 4096);
    t.assert_true(live::step(srv, rx, tx, state, rt));

    t.assert_true(state.shm_meta.inflight && state.shm_meta.wait_len == 2 && state.shm_meta.queue_full == 2);
    t.assert_true(state.shm_meta.pending_fd[0] >= 0 && state.shm_meta.pending_fd[1] >= 0);
    t.assert_true(state.shm_meta.pending_fd[2] >= 0);

    verify_fifo_disconnect_and_reuse(t, srv, rx, tx, state, p1);
    assert_sync_ok(t, p1, sync1);
  }
  t.assert_eq(fd_before, os_fd::probe_lowest_fd(t));
}

fn test_shm_meta_cap_recheck_on_resume(t: goosetest::Test&) {
  let fd_before = os_fd::probe_lowest_fd(t);
  {
    var srv = wire::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var pixels = slice_pool<u8> {};
    var state = core::State {};
    live::init_server(t, srv, true);
    state.pixels .= pixels;
    state.shm.limits.max_server_backing_bytes = 8192;
    state.shm_workers.started = true;
    defer {
      drain_all_queues();
      state.shm_workers.started = false;
      live::teardown_server(srv, rx, tx, state);
    }

    let disk_fd = make_non_shmem_file(t, 8192);
    let mfd = os_fd::make_memfd(t, 4096);
    defer linux::close_fd(disk_fd);
    defer linux::close_fd(mfd);

    var p0 = live::Peer {};
    var p1 = live::Peer {};
    defer live::close_fd(p0);
    defer live::close_fd(p1);
    let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, p0);
    let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, p1);

    // pause p0 for an 8192-byte non-shmem create_pool
    var rt = runtime::Loop {};
    let _,
    _ = send_pool_and_sync(t, p0, disk_fd, 8192);
    t.assert_true(live::step(srv, rx, tx, state, rt));
    t.assert_true(state.shm_meta.inflight && state.shm_meta.pending_fd[p0.slot] >= 0);

    // while p0 is paused, p1 consumes 4096 bytes of the 8192 server backing cap
    let _,
    sync1 = send_pool_and_sync(t, p1, mfd, 4096);
    t.assert_true(live::step(srv, rx, tx, state, rt));
    let _ = live::drain(p1);
    assert_sync_ok(t, p1, sync1);

    // p0's metadata check succeeds, but resume re-checks backing caps and rejects with NO_MEMORY
    let j0,
    ok0 = qpoll<core::ShmMetaJob>();
    t.assert_true(ok0 && core::apply_shm_meta_result(srv, state, core::execute_shm_meta_job(j0)));
    t.assert_true(live::step(srv, rx, tx, state, rt));
    let _ = live::drain(p0);
    t.assert_true(p0.has_error && p0.error_code == wl::DISPLAY_ERROR_NO_MEMORY);
    t.assert_true(state.shm_meta.pending_fd[p0.slot] == -1 && state.shm.total_backing_bytes == 4096);
  }
  t.assert_eq(fd_before, os_fd::probe_lowest_fd(t));
}

fn test_shm_meta_shutdown_cleanup(t: goosetest::Test&) {
  let fd_before = os_fd::probe_lowest_fd(t);
  {
    var srv = wire::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var pixels = slice_pool<u8> {};
    var state = core::State {};
    live::init_server(t, srv, true);
    state.pixels .= pixels;
    t.assert_true(core::start_shm_workers(state, srv.epfd));
    state.shm_meta.pending_fd[0] = os_fd::make_memfd(t, 4096);
    state.shm_meta.pending_gen[0] = 1;
    core::stop_shm_workers(srv, state);
    t.assert_true(!state.shm_workers.started && state.shm_workers.wake_fd < 0);
    t.assert_eq(-1, state.shm_meta.pending_fd[0]);
    live::teardown_server(srv, rx, tx, state);
  }
  t.assert_eq(fd_before, os_fd::probe_lowest_fd(t));
}
