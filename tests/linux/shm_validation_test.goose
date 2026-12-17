// Live validation tests for wl_shm: bad FDs, resize errors, duplicate pool IDs, and invalid layouts.
namespace shm_validation_test;

import slice_pool;

import goosetest;
import native.linux;
import src.core.state;
import src.io.fd_queue;
import src.proto.wayland;
import src.wire.server;
import tests.common.live.peer;
import tests.common.os_fd;
import tests.common.proto.wayland_client;

// Parameters for one invalid `wl_shm.create_pool` or `wl_shm_pool.resize` rejection check.
struct PoolErrorCase {
  fd: i32,
  size: i32,
  expected_code: u32,
}

// Parameters for one invalid `wl_shm_pool.create_buffer` layout or format check.
struct LayoutErrorCase {
  file_fd: i32,
  offset: i32,
  width: i32,
  height: i32,
  stride: i32,
  format: u32,
  expected_code: u32,
}

// Helper asserting one invalid `wl_shm.create_pool` call fails on `wl_shm` with `c.expected_code`.
fn assert_bad_create_pool(
  t: goosetest::Test&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  c: PoolErrorCase,
) {
  var peer = live::Peer {};
  let shm_id = live::attach_and_bind_shm(t, srv, rx, tx, state, peer);
  defer live::close_fd(peer);

  let _ = live::send_create_pool(t, peer, c.fd, c.size);
  live::pump(t, srv, rx, tx, state);
  let _ = live::drain(peer);

  live::assert_error(t, peer, shm_id, c.expected_code);
  t.assert_eq(0, state.shm.live_fds);
  t.assert_eq(0, state.shm.total_backing_bytes);
}

// Helper asserting one invalid `wl_shm_pool.resize` call fails on `wl_shm_pool` with `c.expected_code`.
fn assert_bad_resize(
  t: goosetest::Test&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  c: PoolErrorCase,
) {
  var peer = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer);
  defer live::close_fd(peer);

  let pool_id = live::send_create_pool(t, peer, c.fd, 64);
  var req: u8[>..] = [];
  t.assert_true(wl_req::req_shm_pool_resize(req, pool_id, c.size));
  t.assert_true(linux::socket_write(peer.peer_fd, req));
  live::pump(t, srv, rx, tx, state);
  let _ = live::drain(peer);

  live::assert_error(t, peer, pool_id, c.expected_code);
  t.assert_eq(0, state.shm.live_fds);
  t.assert_eq(0, state.shm.total_backing_bytes);
}

// Verifies that a duplicate `new_id` in `wl_shm.create_pool` posts `invalid_object` on `wl_display` and closes its FD.
fn assert_duplicate_pool_id_closes_fd(
  t: goosetest::Test&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  rw_fd: i32,
) {
  var dup_peer = live::Peer {};
  let shm_id = live::attach_and_bind_shm(t, srv, rx, tx, state, dup_peer);
  defer live::close_fd(dup_peer);

  let dup_fd = linux::dup_fd_cloexec(rw_fd, 0);
  t.assert_true(dup_fd >= 0);

  var dup_req: u8[>..] = [];
  var dup_fds = io::FdQueue {};
  defer io::close_fd_queue(dup_fds);
  t.assert_true(wl_req::req_shm_create_pool(dup_req, dup_fds, shm_id, shm_id, dup_fd, 64));
  let send_fds = dup_fds.fds[dup_fds.head..dup_fds.fds.len];
  t.assert_eq(dup_req.len, linux::send_msg(dup_peer.peer_fd, dup_req, send_fds));

  live::pump(t, srv, rx, tx, state);
  let _ = live::drain(dup_peer);
  live::assert_error(t, dup_peer, wire::DISPLAY_ID, wl::DISPLAY_ERROR_INVALID_OBJECT);
  t.assert_eq(0, state.shm.live_fds);
}

fn test_shm_reject_bad_fds_and_resize(t: goosetest::Test&) {
  let fd_base = os_fd::probe_lowest_fd(t);
  {
    var srv = wire::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var pixels = slice_pool<u8> {};
    var state = core::State {};
    state.pixels .= pixels;
    live::init_server(t, srv, true);
    defer live::teardown_server(srv, rx, tx, state);

    let rw_fd,
    wo_fd = os_fd::make_backing_file(t, 64, true);
    defer linux::close_fd(rw_fd);
    defer linux::close_fd(wo_fd);

    let pipe_r,
    pipe_w = os_fd::make_pipe(t);
    defer linux::close_fd(pipe_r);
    defer linux::close_fd(pipe_w);

    let stride_err = wl::SHM_ERROR_INVALID_STRIDE;
    let fd_err = wl::SHM_ERROR_INVALID_FD;
    assert_bad_create_pool(t, srv, rx, tx, state, PoolErrorCase {
      fd: rw_fd,
      size: 0,
      expected_code: stride_err
    });
    assert_bad_create_pool(t, srv, rx, tx, state, PoolErrorCase {
      fd: rw_fd,
      size: -16,
      expected_code: stride_err
    });
    assert_bad_create_pool(t, srv, rx, tx, state, PoolErrorCase {
      fd: pipe_r,
      size: 64,
      expected_code: fd_err
    });
    assert_bad_create_pool(t, srv, rx, tx, state, PoolErrorCase {
      fd: wo_fd,
      size: 64,
      expected_code: fd_err
    });
    assert_bad_create_pool(t, srv, rx, tx, state, PoolErrorCase {
      fd: rw_fd,
      size: 128,
      expected_code: fd_err
    });

    assert_bad_resize(t, srv, rx, tx, state, PoolErrorCase {
      fd: rw_fd,
      size: 32,
      expected_code: stride_err
    });
    assert_bad_resize(t, srv, rx, tx, state, PoolErrorCase {
      fd: rw_fd,
      size: 0,
      expected_code: stride_err
    });
    assert_bad_resize(t, srv, rx, tx, state, PoolErrorCase {
      fd: rw_fd,
      size: 128,
      expected_code: fd_err
    });
    assert_duplicate_pool_id_closes_fd(t, srv, rx, tx, state, rw_fd);
  }

  t.assert_eq(fd_base, os_fd::probe_lowest_fd(t));
}

// Helper asserting one invalid `wl_shm_pool.create_buffer` call fails on `wl_shm_pool` with `c.expected_code`.
fn assert_bad_buffer_layout(
  t: goosetest::Test&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  c: LayoutErrorCase,
) {
  var peer = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer);
  defer live::close_fd(peer);

  let pool_id = live::send_create_pool(t, peer, c.file_fd, 64);
  let _ = live::send_create_buffer(t, peer, pool_id, live::ShmBufferSpec {
    offset: c.offset,
    width: c.width,
    height: c.height,
    stride: c.stride,
    format: c.format,
  });
  live::pump(t, srv, rx, tx, state);
  let _ = live::drain(peer);

  live::assert_error(t, peer, pool_id, c.expected_code);
  t.assert_eq(0, state.shm.live_fds);
  t.assert_eq(0, state.live_shm_buffers);
}

// Builds a `LayoutErrorCase` value for one invalid `wl_shm_pool.create_buffer` check.
fn make_layout_case(
  file_fd: i32,
  offset: i32,
  width: i32,
  height: i32,
  stride: i32,
  format: u32,
) -> LayoutErrorCase {
  let expected_code = if format == wl::SHM_FORMAT_XRGB8888 || format == wl::SHM_FORMAT_ARGB8888 {
    wl::SHM_POOL_ERROR_INVALID_STRIDE
  } else {
    wl::SHM_POOL_ERROR_INVALID_FORMAT
  };
  return LayoutErrorCase {
    file_fd,
    offset,
    width,
    height,
    stride,
    format,
    expected_code
  };
}

fn test_shm_reject_bad_layouts_and_formats(t: goosetest::Test&) {
  let fd_base = os_fd::probe_lowest_fd(t);
  {
    var srv = wire::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var pixels = slice_pool<u8> {};
    var state = core::State {};
    state.pixels .= pixels;
    live::init_server(t, srv, true);
    defer live::teardown_server(srv, rx, tx, state);

    let fd,
    _ = os_fd::make_backing_file(t, 64, false);
    defer linux::close_fd(fd);

    let xrgb = wl::SHM_FORMAT_XRGB8888;
    let cases: LayoutErrorCase[7] = [
      make_layout_case(fd, 0, 2, 2, 8, wl::SHM_FORMAT_RGB565),
      make_layout_case(fd, -4, 2, 2, 8, xrgb),
      make_layout_case(fd, 0, 0, 2, 8, xrgb),
      make_layout_case(fd, 0, 2, -1, 8, xrgb),
      make_layout_case(fd, 0, 4, 2, 12, xrgb),
      make_layout_case(fd, 4, 4, 4, 16, xrgb),
      make_layout_case(fd, 0, 65536, 65536, 262144, xrgb),
    ];

    for c in cases {
      assert_bad_buffer_layout(t, srv, rx, tx, state, c);
    }
  }

  t.assert_eq(fd_base, os_fd::probe_lowest_fd(t));
}
