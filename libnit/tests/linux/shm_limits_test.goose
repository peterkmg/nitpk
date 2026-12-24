// Live limit-enforcement tests for per-client and server-wide wl_shm backing, FD, and private copy caps.
namespace shm_limits_test;

import slice_pool;

import goosetest;
import native.linux;
import src.platform.os;
import src.proto.wayland;
import src.server.lifecycle;
import src.server.objects;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.live.peer;
import tests.common.os_fd;
import tests.common.proto.wayland_client;

// Configures tight SHM limits for deterministic per-client and server-wide cap testing.
fn configure_tight_limits(state: wayland::State&) {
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
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  file_fd: i32,
) {
  // single pool larger than max_pool_bytes (128)
  {
    var peer = live::Peer {};
    let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer);
    defer peer.close_fd();

    let _ = live::send_create_pool(t, peer, file_fd, 160);
    live::pump(t, srv, rx, tx, state);
    let _ = peer.drain();
    live::assert_error(t, peer, wire::DISPLAY_ID, wl::DISPLAY_ERROR_NO_MEMORY);
    t.assert_eq(0, state.shm.live_fds);
  }

  // third pool exceeds max_client_backings (2) even though total bytes stay within 192
  {
    var peer = live::Peer {};
    let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer);
    defer peer.close_fd();

    let _ = live::send_create_pool(t, peer, file_fd, 32);
    let _ = live::send_create_pool(t, peer, file_fd, 32);
    let _ = live::send_create_pool(t, peer, file_fd, 32);
    live::pump(t, srv, rx, tx, state);
    let _ = peer.drain();
    live::assert_error(t, peer, wire::DISPLAY_ID, wl::DISPLAY_ERROR_NO_MEMORY);
    t.assert_eq(0, state.shm.live_fds);
  }
}

// Verifies per-client and server-wide copy and backing limits across two live peers.
fn run_two_peer_cap_checks(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  state.configure_tight_limits();
  live::init_server(t, srv, true);
  defer live::teardown_server(srv, rx, tx, state);

  let file_fd, _ = os_fd::make_backing_file(t, 256, false);
  defer platform::close_fd(file_fd);
  assert_single_pool_and_fd_caps(t, srv, rx, tx, state, file_fd);

  var p1 = live::Peer {};
  var p2 = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, p1);
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, p2);
  defer p1.close_fd();
  defer p2.close_fd();

  let p1_pool = live::send_create_pool(t, p1, file_fd, 128);
  let _ = live::send_create_pool(t, p1, file_fd, 64);
  let p1_b1 = live::send_create_buffer(t, p1, p1_pool, live::ShmBufferSpec { format: wl::SHM_FORMAT_ARGB8888, .. });
  let p1_b2 = live::send_create_buffer(t, p1, p1_pool, live::ShmBufferSpec { offset: 64, .. });

  let p2_pool = live::send_create_pool(t, p2, file_fd, 64);
  let p2_buf = live::send_create_buffer(t, p2, p2_pool, live::ShmBufferSpec {});
  live::pump(t, srv, rx, tx, state);
  t.assert_eq(256, state.shm.total_backing_bytes);
  t.assert_eq(3, state.shm.live_fds);

  let img1, st1 = live::copy_buffer(t, srv, state, p1, p1_b1);
  t.assert_eq(wayland::ShmCopyStatus.Ok, st1);
  let _, st1b = live::copy_buffer(t, srv, state, p1, p1_b2);
  t.assert_eq(wayland::ShmCopyStatus.LimitExceeded, st1b);
  let _, st2_over = live::copy_buffer(t, srv, state, p2, p2_buf);
  t.assert_eq(wayland::ShmCopyStatus.LimitExceeded, st2_over);

  t.assert_true(state.release_shm_image(img1));
  let img2, st2_ok = live::copy_buffer(t, srv, state, p2, p2_buf);
  t.assert_eq(wayland::ShmCopyStatus.Ok, st2_ok);
  t.assert_true(state.release_shm_image(img2));

  var bad_resize: u8[>..] = [];
  t.assert_true(wl_req::req_shm_pool_resize(bad_resize, p2_pool, 128));
  t.assert_true(platform::socket_write(p2.peer_fd, bad_resize));
  live::pump(t, srv, rx, tx, state);
  let _ = p2.drain();
  live::assert_error(t, p2, wire::DISPLAY_ID, wl::DISPLAY_ERROR_NO_MEMORY);
  t.assert_eq(192, state.shm.total_backing_bytes);
  t.assert_eq(2, state.shm.live_fds);

  live::assert_sync(t, srv, rx, tx, state, p1);
}

fn test_shm_client_and_server_limits(t: goosetest::Test&) {
  let fd_base = os_fd::probe_lowest_fd(t);
  run_two_peer_cap_checks(t);
  t.assert_eq(fd_base, os_fd::probe_lowest_fd(t));
}
