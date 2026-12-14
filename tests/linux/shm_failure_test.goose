// Live failure-path tests for wl_shm v1: shrink before/during copy, bad FDs, resize errors, and invalid layouts.
namespace shm_failure_test;

import slice_pool;

import goosetest;
import native.linux;
import src.core.dispatch;
import src.core.state;
import src.io.fd_queue;
import src.proto.wayland;
import src.wire.objects;
import src.wire.server;
import tests.common.proto.wayland_client;
import tests.common.shm;
import tests.common.socket_peer;

// Parameters for one invalid `wl_shm.create_pool` rejection check.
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

// Exercises a full pool/buffer/copy/destroy/sync round-trip on an already-bound healthy peer.
fn assert_healthy_peer_progress(
  t: goosetest::Test&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  peer: socket_peer::Peer&,
) {
  let file_fd, _ = shm_util::make_backing_file(t, 64, false);
  defer linux::close_fd(file_fd);

  socket_peer::clear_events(peer);
  let pool_id = shm_util::send_create_pool(t, peer, file_fd, 64);
  let buf_id = socket_peer::alloc_id(peer);
  let sync_id = socket_peer::alloc_id(peer);
  var req: u8[>..] = [];
  t.assert_true(wl_req::req_shm_pool_create_buffer(req, pool_id, buf_id, 0, 2, 2, 8, wl::SHM_FORMAT_ARGB8888));
  t.assert_true(wl_req::req_display_sync(req, wire::DISPLAY_ID, sync_id));
  t.assert_true(linux::socket_write(peer.peer_fd, req));
  shm_util::pump(t, srv, rx, tx, state);
  let _ = socket_peer::drain(peer);

  t.assert_false(peer.has_error);
  t.assert_eq(1, peer.done_ids.len);
  t.assert_eq(sync_id, peer.done_ids[0]);

  let buf_h, ok = core::resolve_object(srv, state, peer.slot, buf_id, core::ObjectKind.Buffer);
  t.assert_true(ok);
  let img_h, status = core::copy_shm_buffer(state, buf_h, srv.clients[peer.slot].gen);
  t.assert_eq(core::ShmCopyStatus.Ok, status);
  t.assert_true(core::release_shm_image(state, img_h));

  var cleanup: u8[>..] = [];
  t.assert_true(wl_req::req_buffer_destroy(cleanup, buf_id));
  t.assert_true(wl_req::req_shm_pool_destroy(cleanup, pool_id));
  t.assert_true(linux::socket_write(peer.peer_fd, cleanup));
  shm_util::pump(t, srv, rx, tx, state);
}

// Forces a backing file truncation before copy starts and verifies rollback and v1 error delivery.
fn run_shrink_before_copy(
  t: goosetest::Test&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
) {
  let bad_fd, _ = shm_util::make_backing_file(t, 128, false);
  defer linux::close_fd(bad_fd);

  var bad_peer = socket_peer::Peer {};
  let _ = shm_util::attach_and_bind_shm(t, srv, rx, tx, state, bad_peer);
  defer socket_peer::close_fd(bad_peer);

  let pool_id = shm_util::send_create_pool(t, bad_peer, bad_fd, 128);
  let buf_id = socket_peer::alloc_id(bad_peer);
  var req: u8[>..] = [];
  t.assert_true(wl_req::req_shm_pool_create_buffer(req, pool_id, buf_id, 0, 8, 4, 32, wl::SHM_FORMAT_XRGB8888));
  t.assert_true(linux::socket_write(bad_peer.peer_fd, req));
  shm_util::pump(t, srv, rx, tx, state);

  t.assert_eq(0, linux::ftruncate(bad_fd, 40));
  let buf_h, ok = core::resolve_object(srv, state, bad_peer.slot, buf_id, core::ObjectKind.Buffer);
  t.assert_true(ok);
  let img_h, st = core::copy_shm_buffer(state, buf_h, srv.clients[bad_peer.slot].gen);
  t.assert_eq(core::ShmCopyStatus.BackingTruncated, st);
  t.assert_false(core::is_set(img_h));
  t.assert_eq(0, state.live_shm_images);
  t.assert_eq(0, state.shm.total_copy_bytes);

  core::post_shm_copy_error(srv, tx, state, buf_h, st);
  shm_util::pump(t, srv, rx, tx, state);
  let _ = socket_peer::drain(bad_peer);
  t.assert_true(bad_peer.has_error);
  t.assert_eq(buf_id, bad_peer.error_id);
  t.assert_eq(wl::SHM_ERROR_INVALID_FD, bad_peer.error_code);
  t.assert_eq(0, state.shm.live_fds);
}

// Forces a backing file truncation mid-copy between short reads and verifies zero partial image exposure.
fn run_shrink_during_copy(
  t: goosetest::Test&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
) {
  let bad_fd, _ = shm_util::make_backing_file(t, 128, false);
  defer linux::close_fd(bad_fd);
  var data: u8[128] = [0x42; 128];
  t.assert_true(linux::pwrite_all(bad_fd, data, 0));

  var bad_peer = socket_peer::Peer {};
  let _ = shm_util::attach_and_bind_shm(t, srv, rx, tx, state, bad_peer);
  defer socket_peer::close_fd(bad_peer);

  let pool_id = shm_util::send_create_pool(t, bad_peer, bad_fd, 128);
  let buf_id = socket_peer::alloc_id(bad_peer);
  var req: u8[>..] = [];
  t.assert_true(wl_req::req_shm_pool_create_buffer(req, pool_id, buf_id, 0, 8, 4, 32, wl::SHM_FORMAT_ARGB8888));
  t.assert_true(linux::socket_write(bad_peer.peer_fd, req));
  shm_util::pump(t, srv, rx, tx, state);

  let buf_h, ok = core::resolve_object(srv, state, bad_peer.slot, buf_id, core::ObjectKind.Buffer);
  t.assert_true(ok);

  var chunks: i64 = 0;
  let img_h, st = core::copy_shm_buffer_with(state, buf_h, srv.clients[bad_peer.slot].gen) {
    fd,
    dst,
    offset =>
      chunks += 1;
    if chunks == 2 {
      let _ = linux::ftruncate(bad_fd, 16);
    }
    let cap = if dst.len > 16 { 16 } else { dst.len };
    linux::pread_once(fd, dst[..cap], offset)
  };

  t.assert_eq(core::ShmCopyStatus.BackingTruncated, st);
  t.assert_false(core::is_set(img_h));
  t.assert_eq(2, chunks);
  t.assert_eq(0, state.live_shm_images);
  t.assert_eq(0, state.shm.total_copy_bytes);

  core::post_shm_copy_error(srv, tx, state, buf_h, st);
  shm_util::pump(t, srv, rx, tx, state);
  let _ = socket_peer::drain(bad_peer);
  t.assert_true(bad_peer.has_error);
  t.assert_eq(buf_id, bad_peer.error_id);
  t.assert_eq(wl::SHM_ERROR_INVALID_FD, bad_peer.error_code);
  t.assert_eq(0, state.shm.live_fds);
}

fn test_shm_shrink_before_and_during_copy(t: goosetest::Test&) {
  let fd_base = shm_util::probe_lowest_fd(t);
  {
    var srv = wire::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var pixels = slice_pool<u8> {};
    var state = core::State {};
    state.pixels .= pixels;
    shm_util::init_server(t, srv, true);
    defer shm_util::teardown_server(srv, rx, tx, state);

    var healthy_peer = socket_peer::Peer {};
    let _ = shm_util::attach_and_bind_shm(t, srv, rx, tx, state, healthy_peer);
    defer socket_peer::close_fd(healthy_peer);

    run_shrink_before_copy(t, srv, rx, tx, state);
    run_shrink_during_copy(t, srv, rx, tx, state);

    t.assert_true(srv.running);
    assert_healthy_peer_progress(t, srv, rx, tx, state, healthy_peer);
    t.assert_eq(0, state.shm.live_fds);
    t.assert_eq(0, state.shm.total_backing_bytes);
    t.assert_eq(0, state.shm.total_copy_bytes);
  }

  t.assert_eq(fd_base, shm_util::probe_lowest_fd(t));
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
  var peer = socket_peer::Peer {};
  let shm_id = shm_util::attach_and_bind_shm(t, srv, rx, tx, state, peer);
  defer socket_peer::close_fd(peer);

  let _ = shm_util::send_create_pool(t, peer, c.fd, c.size);
  shm_util::pump(t, srv, rx, tx, state);
  let _ = socket_peer::drain(peer);

  t.assert_true(peer.has_error);
  t.assert_eq(shm_id, peer.error_id);
  t.assert_eq(c.expected_code, peer.error_code);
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
  var peer = socket_peer::Peer {};
  let _ = shm_util::attach_and_bind_shm(t, srv, rx, tx, state, peer);
  defer socket_peer::close_fd(peer);

  let pool_id = shm_util::send_create_pool(t, peer, c.fd, 64);
  var req: u8[>..] = [];
  t.assert_true(wl_req::req_shm_pool_resize(req, pool_id, c.size));
  t.assert_true(linux::socket_write(peer.peer_fd, req));
  shm_util::pump(t, srv, rx, tx, state);
  let _ = socket_peer::drain(peer);

  t.assert_true(peer.has_error);
  t.assert_eq(pool_id, peer.error_id);
  t.assert_eq(c.expected_code, peer.error_code);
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
  var dup_peer = socket_peer::Peer {};
  let shm_id = shm_util::attach_and_bind_shm(t, srv, rx, tx, state, dup_peer);
  defer socket_peer::close_fd(dup_peer);

  let dup_fd = linux::dup_fd_cloexec(rw_fd, 0);
  t.assert_true(dup_fd >= 0);

  var dup_req: u8[>..] = [];
  var dup_fds = io::FdQueue {};
  defer io::close_fd_queue(dup_fds);
  t.assert_true(wl_req::req_shm_create_pool(dup_req, dup_fds, shm_id, shm_id, dup_fd, 64));
  let send_fds = dup_fds.fds[dup_fds.head..dup_fds.fds.len];
  t.assert_eq(dup_req.len, linux::send_msg(dup_peer.peer_fd, dup_req, send_fds));

  shm_util::pump(t, srv, rx, tx, state);
  let _ = socket_peer::drain(dup_peer);
  t.assert_true(dup_peer.has_error);
  t.assert_eq(wire::DISPLAY_ID, dup_peer.error_id);
  t.assert_eq(wl::DISPLAY_ERROR_INVALID_OBJECT, dup_peer.error_code);
  t.assert_eq(0, state.shm.live_fds);
}

fn test_shm_reject_bad_fds_and_resize(t: goosetest::Test&) {
  let fd_base = shm_util::probe_lowest_fd(t);
  {
    var srv = wire::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var pixels = slice_pool<u8> {};
    var state = core::State {};
    state.pixels .= pixels;
    shm_util::init_server(t, srv, true);
    defer shm_util::teardown_server(srv, rx, tx, state);

    let rw_fd,
    wo_fd = shm_util::make_backing_file(t, 64, true);
    defer linux::close_fd(rw_fd);
    defer linux::close_fd(wo_fd);

    var pipe_ends: i32[2] = [-1; 2];
    t.assert_eq(0, linux::pipe2(pipe_ends[0], linux::SOCK_NONBLOCK | linux::SOCK_CLOEXEC));
    defer linux::close_fd(pipe_ends[0]);
    defer linux::close_fd(pipe_ends[1]);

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
      fd: pipe_ends[0],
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

  t.assert_eq(fd_base, shm_util::probe_lowest_fd(t));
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
  var peer = socket_peer::Peer {};
  let _ = shm_util::attach_and_bind_shm(t, srv, rx, tx, state, peer);
  defer socket_peer::close_fd(peer);

  let pool_id = shm_util::send_create_pool(t, peer, c.file_fd, 64);
  let buf_id = socket_peer::alloc_id(peer);
  var req: u8[>..] = [];
  t.assert_true(
    wl_req::req_shm_pool_create_buffer(req, pool_id, buf_id, c.offset, c.width, c.height, c.stride, c.format),
  );
  t.assert_true(linux::socket_write(peer.peer_fd, req));
  shm_util::pump(t, srv, rx, tx, state);
  let _ = socket_peer::drain(peer);

  t.assert_true(peer.has_error);
  t.assert_eq(pool_id, peer.error_id);
  t.assert_eq(c.expected_code, peer.error_code);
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
    wl::SHM_ERROR_INVALID_STRIDE
  } else {
    wl::SHM_ERROR_INVALID_FORMAT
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
  let fd_base = shm_util::probe_lowest_fd(t);
  {
    var srv = wire::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var pixels = slice_pool<u8> {};
    var state = core::State {};
    state.pixels .= pixels;
    shm_util::init_server(t, srv, true);
    defer shm_util::teardown_server(srv, rx, tx, state);

    let fd,
    _ = shm_util::make_backing_file(t, 64, false);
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

  t.assert_eq(fd_base, shm_util::probe_lowest_fd(t));
}
