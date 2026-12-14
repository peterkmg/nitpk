// Live limit-enforcement tests for per-client and server-wide wl_shm backing, FD, and private copy caps.
namespace shm_limits_test;

import slice_pool;

import goosetest;
import native.linux;
import src.core.dispatch;
import src.core.state;
import src.proto.wayland;
import src.wire.objects;
import src.wire.server;
import tests.common.proto.wayland_client;
import tests.common.shm;
import tests.common.socket_peer;

// Configures tight SHM limits for deterministic per-client and server-wide cap testing.
fn configure_tight_limits(state: core::State&) {
  state.shm.limits.max_pool_bytes = 128;
  state.shm.limits.max_client_backing_bytes = 192;
  state.shm.limits.max_server_backing_bytes = 256;
  state.shm.limits.max_client_copy_bytes = 64;
  state.shm.limits.max_server_copy_bytes = 96;
  state.shm.limits.max_client_backings = 2;
}

// Verifies oversized pool creation and exceeding per-client backing FD caps both post NO_MEMORY on wl_display.
fn assert_single_pool_and_fd_caps(
  t: goosetest::Test&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  file_fd: i32,
) {
  // single pool larger than max_pool_bytes (128)
  {
    var peer = socket_peer::Peer {};
    let _ = shm_util::attach_and_bind_shm(t, srv, rx, tx, state, peer);
    defer socket_peer::close_fd(peer);

    let _ = shm_util::send_create_pool(t, peer, file_fd, 160);
    shm_util::pump(t, srv, rx, tx, state);
    let _ = socket_peer::drain(peer);
    t.assert_true(peer.has_error);
    t.assert_eq(wire::DISPLAY_ID, peer.error_id);
    t.assert_eq(wl::DISPLAY_ERROR_NO_MEMORY, peer.error_code);
    t.assert_eq(0, state.shm.live_fds);
  }

  // third pool exceeds max_client_backings (2) even though total bytes stay within 192
  {
    var peer = socket_peer::Peer {};
    let _ = shm_util::attach_and_bind_shm(t, srv, rx, tx, state, peer);
    defer socket_peer::close_fd(peer);

    let _ = shm_util::send_create_pool(t, peer, file_fd, 32);
    let _ = shm_util::send_create_pool(t, peer, file_fd, 32);
    let _ = shm_util::send_create_pool(t, peer, file_fd, 32);
    shm_util::pump(t, srv, rx, tx, state);
    let _ = socket_peer::drain(peer);
    t.assert_true(peer.has_error);
    t.assert_eq(wire::DISPLAY_ID, peer.error_id);
    t.assert_eq(wl::DISPLAY_ERROR_NO_MEMORY, peer.error_code);
    t.assert_eq(0, state.shm.live_fds);
  }
}

// Sends a pool resize that exceeds the server backing cap and checks that p1 remains healthy.
fn assert_resize_over_server_cap(
  t: goosetest::Test&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  p1: socket_peer::Peer&,
) {
  let sync_id, sent = socket_peer::send_sync(p1);
  t.assert_true(sent);
  shm_util::pump(t, srv, rx, tx, state);
  let _ = socket_peer::drain(p1);
  t.assert_false(p1.has_error);
  t.assert_eq(1, p1.done_ids.len);
  t.assert_eq(sync_id, p1.done_ids[0]);
}

// Verifies per-client and server-wide copy and backing limits across two live peers.
fn run_two_peer_cap_checks(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  configure_tight_limits(state);
  shm_util::init_server(t, srv, true, true);
  defer shm_util::teardown_server(srv, rx, tx, state);

  let file_fd, _ = shm_util::make_backing_file(t, 256, false);
  defer linux::close_fd(file_fd);
  assert_single_pool_and_fd_caps(t, srv, rx, tx, state, file_fd);

  var p1 = socket_peer::Peer {};
  var p2 = socket_peer::Peer {};
  let _ = shm_util::attach_and_bind_shm(t, srv, rx, tx, state, p1);
  let _ = shm_util::attach_and_bind_shm(t, srv, rx, tx, state, p2);
  defer socket_peer::close_fd(p1);
  defer socket_peer::close_fd(p2);

  let p1_pool = shm_util::send_create_pool(t, p1, file_fd, 128);
  let _ = shm_util::send_create_pool(t, p1, file_fd, 64);
  let p1_b1 = socket_peer::alloc_id(p1);
  let p1_b2 = socket_peer::alloc_id(p1);
  var req1: u8[>..] = [];
  t.assert_true(wl_req::req_shm_pool_create_buffer(req1, p1_pool, p1_b1, 0, 4, 4, 16, wl::SHM_FORMAT_ARGB8888));
  t.assert_true(wl_req::req_shm_pool_create_buffer(req1, p1_pool, p1_b2, 64, 4, 4, 16, wl::SHM_FORMAT_XRGB8888));
  t.assert_true(linux::socket_write(p1.peer_fd, req1));

  let p2_pool = shm_util::send_create_pool(t, p2, file_fd, 64);
  let p2_buf = socket_peer::alloc_id(p2);
  var req2: u8[>..] = [];
  t.assert_true(wl_req::req_shm_pool_create_buffer(req2, p2_pool, p2_buf, 0, 4, 4, 16, wl::SHM_FORMAT_XRGB8888));
  t.assert_true(linux::socket_write(p2.peer_fd, req2));
  shm_util::pump(t, srv, rx, tx, state);
  t.assert_eq(256, state.shm.total_backing_bytes);
  t.assert_eq(3, state.shm.live_fds);

  let h1a, _ = core::resolve_object(srv, state, p1.slot, p1_b1, core::ObjectKind.Buffer);
  let h1b, _ = core::resolve_object(srv, state, p1.slot, p1_b2, core::ObjectKind.Buffer);
  let h2, _ = core::resolve_object(srv, state, p2.slot, p2_buf, core::ObjectKind.Buffer);
  let img1, st1 = core::copy_shm_buffer(state, pixels, h1a, srv.clients[p1.slot].gen);
  t.assert_eq(core::ShmCopyStatus.Ok, st1);
  let _, st1b = core::copy_shm_buffer(state, pixels, h1b, srv.clients[p1.slot].gen);
  t.assert_eq(core::ShmCopyStatus.LimitExceeded, st1b);
  let _, st2_over = core::copy_shm_buffer(state, pixels, h2, srv.clients[p2.slot].gen);
  t.assert_eq(core::ShmCopyStatus.LimitExceeded, st2_over);

  t.assert_true(core::release_shm_image(state, pixels, img1));
  let img2, st2_ok = core::copy_shm_buffer(state, pixels, h2, srv.clients[p2.slot].gen);
  t.assert_eq(core::ShmCopyStatus.Ok, st2_ok);
  t.assert_true(core::release_shm_image(state, pixels, img2));

  var bad_resize: u8[>..] = [];
  t.assert_true(wl_req::req_shm_pool_resize(bad_resize, p2_pool, 128));
  t.assert_true(linux::socket_write(p2.peer_fd, bad_resize));
  shm_util::pump(t, srv, rx, tx, state);
  let _ = socket_peer::drain(p2);
  t.assert_true(p2.has_error);
  t.assert_eq(wire::DISPLAY_ID, p2.error_id);
  t.assert_eq(wl::DISPLAY_ERROR_NO_MEMORY, p2.error_code);
  t.assert_eq(192, state.shm.total_backing_bytes);
  t.assert_eq(2, state.shm.live_fds);

  assert_resize_over_server_cap(t, srv, rx, tx, state, p1);
}

fn test_shm_client_and_server_limits(t: goosetest::Test&) {
  let fd_base = shm_util::probe_lowest_fd(t);
  run_two_peer_cap_checks(t);
  t.assert_eq(fd_base, shm_util::probe_lowest_fd(t));
}
