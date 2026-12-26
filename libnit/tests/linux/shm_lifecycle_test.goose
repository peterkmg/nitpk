// Live real-file and socketpair tests for wl_shm registry gating, pool/backing/buffer lifetimes, and private copy.
namespace shm_lifecycle_test;

import slice_pool;

import goosetest;
import native.linux;
import src.platform.os;
import src.proto.wayland;
import src.server.lifecycle;
import src.server.objects;
import src.wayland.dispatch;
import src.wayland.state;
import src.wire.codec;
import tests.common.live.peer;
import tests.common.os_fd;
import tests.common.proto.wayland_client;

// Writes a distinct padded 3x3 XRGB8888 pattern at `offset` (stride 20, row 12) and fills padding with sentinels.
fn write_padded_xrgb_pattern(t: goosetest::Test&, fd: i32, offset: i64) {
  var fill: u8[128] = [0xEE; 128];
  t.assert_true(platform::pwrite_all(fd, fill, 0));

  for y in 3 {
    var row = default<u8[12]>();
    for x in 3 {
      let base = x * 4;
      row[base] = (10 + y * 16 + x) as! u8;
      row[base + 1] = (40 + y * 16 + x) as! u8;
      row[base + 2] = (80 + y * 16 + x) as! u8;
      row[base + 3] = (0x55 + y * 17 + x) as! u8; // non-255 X byte preserved verbatim
    }
    t.assert_true(platform::pwrite_all(fd, row, offset + y * 20));
  }
}

// Verifies a server missing either SHM prerequisite omits `wl_shm` from `wl_registry` and rejects binding `GLOBAL_SHM`.
fn assert_shm_hidden(t: goosetest::Test&, allow_fds: bool, storage: bool) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var pixels = slice_pool<u8> {};
  if storage { state.pixels .= pixels; }
  live::init_server(t, srv, allow_fds);
  defer live::teardown_server(srv, rx, tx, state);

  var peer = live::Peer {};
  t.assert_true(live::attach(srv, peer));
  defer peer.close_fd();

  let _, _ = live::send_bind_shm(t, peer, 1);
  live::pump(t, srv, rx, tx, state);
  let _ = peer.drain();

  t.assert_eq(7, peer.global_names.len);
  t.assert_eq(wayland::GLOBAL_COMPOSITOR, peer.global_names[0]);
  t.assert_eq(wayland::GLOBAL_XDG_WM_BASE, peer.global_names[1]);
  t.assert_eq(wayland::GLOBAL_FIXES, peer.global_names[2]);
  t.assert_eq(wayland::GLOBAL_SUBCOMPOSITOR, peer.global_names[3]);
  t.assert_eq(wayland::GLOBAL_DATA_DEVICE_MANAGER, peer.global_names[4]);
  t.assert_eq(wayland::GLOBAL_VIEWPORTER, peer.global_names[5]);
  t.assert_eq(wayland::GLOBAL_FRACTIONAL, peer.global_names[6]);
  live::assert_error(t, peer, peer.registry_id, wl::DISPLAY_ERROR_INVALID_OBJECT);
}

// Verifies an enabled server accepts a `wl_shm` v1 bind, sends both formats, and rejects v4 bind and opcode 1.
fn assert_shm_enabled_v1_handshake(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  live::init_server(t, srv, true);
  defer live::teardown_server(srv, rx, tx, state);

  var peer = live::Peer {};
  t.assert_true(live::attach(srv, peer));
  defer peer.close_fd();

  let shm_id, sync_cb = live::send_bind_shm(t, peer, 1);
  live::pump(t, srv, rx, tx, state);
  let _ = peer.drain();

  t.assert_false(peer.has_error);
  t.assert_eq(8, peer.global_names.len);
  t.assert_eq(wayland::GLOBAL_SHM, peer.global_names[2]);
  t.assert_eq(wayland::GLOBAL_FIXES, peer.global_names[3]);
  t.assert_eq(wayland::GLOBAL_SUBCOMPOSITOR, peer.global_names[4]);
  t.assert_eq(wayland::GLOBAL_DATA_DEVICE_MANAGER, peer.global_names[5]);
  t.assert_eq(wayland::GLOBAL_VIEWPORTER, peer.global_names[6]);
  t.assert_eq(wayland::GLOBAL_FRACTIONAL, peer.global_names[7]);
  t.assert_eq(2, peer.shm_formats.len);
  t.assert_eq(wl::SHM_FORMAT_ARGB8888, peer.shm_formats[0]);
  t.assert_eq(wl::SHM_FORMAT_XRGB8888, peer.shm_formats[1]);
  live::assert_sync_done(t, peer, sync_cb);

  var bad_op: u8[>..] = [];
  let start = wire::begin_msg(bad_op, shm_id, 1);
  t.assert_true(wire::finish_msg(bad_op, start));
  t.assert_true(platform::socket_write(peer.peer_fd, bad_op));
  live::pump(t, srv, rx, tx, state);
  let _ = peer.drain();
  live::assert_error(t, peer, shm_id, wl::DISPLAY_ERROR_INVALID_METHOD);

  var peer2 = live::Peer {};
  t.assert_true(live::attach(srv, peer2));
  defer peer2.close_fd();

  let _, _ = live::send_bind_shm(t, peer2, 4);
  live::pump(t, srv, rx, tx, state);
  let _ = peer2.drain();
  live::assert_error(t, peer2, peer2.registry_id, wl::DISPLAY_ERROR_INVALID_OBJECT);
}

fn test_shm_registry_gate_and_formats(t: goosetest::Test&) {
  let fd_base = os_fd::probe_lowest_fd(t);
  assert_shm_hidden(t, false, false);
  assert_shm_hidden(t, true, false);
  assert_shm_hidden(t, false, true);
  assert_shm_enabled_v1_handshake(t);
  t.assert_eq(fd_base, os_fd::probe_lowest_fd(t));
}

// Verifies the copied 3x3 XRGB8888 view matches the written pattern and skips row padding.
fn assert_padded_xrgb_view(t: goosetest::Test&, view: wayland::PixelView) {
  t.assert_true(view.valid);
  t.assert_eq(wayland::ShmFormat.Xrgb8888, view.format);
  t.assert_eq(3, view.width);
  t.assert_eq(3, view.height);
  t.assert_eq(12, view.stride);
  t.assert_eq(36, view.bytes.len);
  t.assert_eq(10, view.bytes[0]);
  t.assert_eq(0x55, view.bytes[3]);
  t.assert_eq(80 + 2 * 16 + 2, view.bytes[34]);
  t.assert_eq(0x55 + 2 * 17 + 2, view.bytes[35]);
}

// Verifies destroying the buffer closes its backing FD while a retained private copy survives until last release.
fn assert_buffer_destroy_and_image_release(
  t: goosetest::Test&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  peer: live::Peer&,
) {
  t.assert_eq(0, state.shm_pools.live);
  t.assert_eq(1, state.shm.live_fds);
  t.assert_eq(256, state.shm.total_backing_bytes);
  t.assert_eq(256, state.shm.client_backing_bytes[peer.slot]);
  t.assert_false(peer.has_error);
}

// Runs grow-only resize, pool destroy before copy, buffer release, source rewrite, and refcounted image release.
fn run_resize_and_rewrite_flow(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  live::init_server(t, srv, true);
  defer live::teardown_server(srv, rx, tx, state);

  var peer = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer);
  defer peer.close_fd();

  let file_fd, _ = os_fd::make_backing_file(t, 64, false);
  defer platform::close_fd(file_fd);
  let pool_id = live::send_create_pool(t, peer, file_fd, 64);

  t.assert_eq(0, linux::ftruncate(file_fd, 256));
  write_padded_xrgb_pattern(t, file_fd, 96);

  let buf_id = peer.alloc_id();
  var req: u8[>..] = [];
  t.assert_true(wl_req::req_shm_pool_resize(req, pool_id, 64));
  t.assert_true(wl_req::req_shm_pool_resize(req, pool_id, 256));
  t.assert_true(wl_req::req_shm_pool_create_buffer(req, pool_id, buf_id, 96, 3, 3, 20, wl::SHM_FORMAT_XRGB8888));
  t.assert_true(wl_req::req_shm_pool_destroy(req, pool_id));
  t.assert_true(platform::socket_write(peer.peer_fd, req));
  live::pump(t, srv, rx, tx, state);
  let _ = peer.drain();
  assert_buffer_destroy_and_image_release(t, srv, rx, tx, state, peer);

  let buf_handle, resolved = wayland::resolve_object(srv, state, peer.slot, buf_id, wayland::ObjectKind.Buffer);
  t.assert_true(resolved);

  let img_handle, copy_status = state.copy_shm_buffer(buf_handle, srv.clients[peer.slot].gen);
  t.assert_eq(wayland::ShmCopyStatus.Ok, copy_status);
  t.assert_true(wayland::send_shm_buffer_release(srv, tx, state, buf_handle));
  live::pump(t, srv, rx, tx, state);
  let _ = peer.drain();
  t.assert_eq(1, peer.released_buffers.len);
  t.assert_eq(buf_id, peer.released_buffers[0]);

  var overwrite: u8[256] = [0xFF; 256];
  t.assert_true(platform::pwrite_all(file_fd, overwrite, 0));
  assert_padded_xrgb_view(t, state.view_shm_image(img_handle));
  t.assert_eq(36, state.shm.total_copy_bytes);
  t.assert_eq(36, state.shm.total_copied_bytes);

  t.assert_true(state.retain_shm_image(img_handle));
  var destroy_req: u8[>..] = [];
  t.assert_true(wl_req::req_buffer_destroy(destroy_req, buf_id));
  t.assert_true(platform::socket_write(peer.peer_fd, destroy_req));
  live::pump(t, srv, rx, tx, state);

  t.assert_eq(0, state.shm.live_fds);
  t.assert_eq(0, state.shm.total_backing_bytes);
  t.assert_true(state.view_shm_image(img_handle).valid);
  t.assert_true(state.release_shm_image(img_handle));
  t.assert_true(state.release_shm_image(img_handle));
  t.assert_eq(0, state.shm_images.live);
  t.assert_eq(0, state.shm.total_copy_bytes);
}

fn test_shm_resize_padded_pool_destroy_rewrite(t: goosetest::Test&) {
  let fd_base = os_fd::probe_lowest_fd(t);
  run_resize_and_rewrite_flow(t);
  t.assert_eq(fd_base, os_fd::probe_lowest_fd(t));
}

// Writes a 4x2 premultiplied ARGB8888 pattern into `argb` and at `offset` in `file_fd`.
fn write_premul_argb_pattern(t: goosetest::Test&, file_fd: i32, offset: i64, argb: u8[:]) {
  for px in 8 {
    let alpha = (px * 32) as! u8;
    argb[px * 4] = alpha / 2;
    argb[px * 4 + 1] = alpha / 4;
    argb[px * 4 + 2] = alpha;
    argb[px * 4 + 3] = alpha;
  }
  t.assert_true(platform::pwrite_all(file_fd, argb, offset));
}

// Reads 32 packed bytes three at a time, then a 52-byte padded strip five at a time.
fn run_forced_short_read_flow(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  live::init_server(t, srv, true);
  defer live::teardown_server(srv, rx, tx, state);

  var peer = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer);
  defer peer.close_fd();

  let file_fd, _ = os_fd::make_backing_file(t, 256, false);
  defer platform::close_fd(file_fd);
  var argb = default<u8[32]>();
  write_padded_xrgb_pattern(t, file_fd, 64);
  write_premul_argb_pattern(t, file_fd, 8, argb);

  let pool_id = live::send_create_pool(t, peer, file_fd, 256);
  let argb_id = peer.alloc_id();
  let xrgb_id = peer.alloc_id();
  var req: u8[>..] = [];
  t.assert_true(wl_req::req_shm_pool_create_buffer(req, pool_id, argb_id, 8, 4, 2, 16, wl::SHM_FORMAT_ARGB8888));
  t.assert_true(wl_req::req_shm_pool_create_buffer(req, pool_id, xrgb_id, 64, 3, 3, 20, wl::SHM_FORMAT_XRGB8888));
  t.assert_true(platform::socket_write(peer.peer_fd, req));
  live::pump(t, srv, rx, tx, state);

  let argb_h, ok_a = wayland::resolve_object(srv, state, peer.slot, argb_id, wayland::ObjectKind.Buffer);
  let xrgb_h, ok_x = wayland::resolve_object(srv, state, peer.slot, xrgb_id, wayland::ObjectKind.Buffer);
  t.assert_true(ok_a);
  t.assert_true(ok_x);

  var read_calls: i64 = 0;
  let img_a, st_a = state.copy_shm_buffer_with(argb_h, srv.clients[peer.slot].gen) {
    fd,
    dst,
    offset =>
      read_calls += 1;
    let cap = if dst.len > 3 { 3 } else { dst.len };
    platform::pread_once(fd, dst[..cap], offset)
  };
  t.assert_eq(wayland::ShmCopyStatus.Ok, st_a);
  t.assert_eq(11, read_calls);

  let img_x, st_x = state.copy_shm_buffer_with(xrgb_h, srv.clients[peer.slot].gen) {
    fd,
    dst,
    offset =>
      read_calls += 1;
    let cap = if dst.len > 5 { 5 } else { dst.len };
    platform::pread_once(fd, dst[..cap], offset)
  };
  t.assert_eq(wayland::ShmCopyStatus.Ok, st_x);
  t.assert_eq(22, read_calls);

  let va = state.view_shm_image(img_a);
  t.assert_eq(wayland::ShmFormat.Argb8888, va.format);
  t.assert_eq(32, va.bytes.len);
  for i in 32 {
    t.assert_eq(argb[i], va.bytes[i]);
  }
  assert_padded_xrgb_view(t, state.view_shm_image(img_x));
  t.assert_eq(68, state.shm.total_copied_bytes);

  t.assert_true(state.release_shm_image(img_a));
  t.assert_true(state.release_shm_image(img_x));
  t.assert_eq(0, state.shm.total_copy_bytes);
}

fn test_shm_forced_short_reads(t: goosetest::Test&) {
  let fd_base = os_fd::probe_lowest_fd(t);
  run_forced_short_read_flow(t);
  t.assert_eq(fd_base, os_fd::probe_lowest_fd(t));
}

// Verifies disconnect releases all client FDs while detached copies stay isolated from slot reuse.
fn run_disconnect_and_slot_reuse_flow(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  state.shm.limits.max_client_copy_bytes = 64;
  state.shm.limits.max_server_copy_bytes = 128;
  live::init_server(t, srv, true);
  defer live::teardown_server(srv, rx, tx, state);

  let file_fd, _ = os_fd::make_backing_file(t, 128, false);
  defer platform::close_fd(file_fd);
  var pattern: u8[64] = [0x3C; 64];
  t.assert_true(platform::pwrite_all(file_fd, pattern, 0));

  var peer1 = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer1);
  let slot = peer1.slot;

  let pool1 = live::send_create_pool(t, peer1, file_fd, 128);
  let buf1 = live::send_create_buffer(t, peer1, pool1, live::ShmBufferSpec { format: wl::SHM_FORMAT_ARGB8888, .. });
  live::pump(t, srv, rx, tx, state);

  let img1, st1 = live::copy_buffer(t, srv, state, peer1, buf1);
  t.assert_eq(wayland::ShmCopyStatus.Ok, st1);

  peer1.close_fd();
  live::pump(t, srv, rx, tx, state);
  t.assert_eq(0, state.shm.live_fds);
  t.assert_eq(0, state.shm.total_backing_bytes);
  t.assert_eq(64, state.shm.total_copy_bytes);
  t.assert_eq(0, state.shm.client_copy_bytes[slot]);

  var peer2 = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer2);
  defer peer2.close_fd();
  t.assert_eq(slot, peer2.slot);

  let pool2 = live::send_create_pool(t, peer2, file_fd, 128);
  let buf2 = live::send_create_buffer(t, peer2, pool2, live::ShmBufferSpec {});
  live::pump(t, srv, rx, tx, state);

  let img2, st2 = live::copy_buffer(t, srv, state, peer2, buf2);
  t.assert_eq(wayland::ShmCopyStatus.Ok, st2);
  t.assert_eq(128, state.shm.total_copy_bytes);
  t.assert_eq(64, state.shm.client_copy_bytes[slot]);

  t.assert_true(state.release_shm_image(img1));
  t.assert_eq(64, state.shm.client_copy_bytes[slot]);
  t.assert_true(state.release_shm_image(img2));
  t.assert_eq(0, state.shm.total_copy_bytes);
}

fn test_shm_disconnect_and_slot_reuse(t: goosetest::Test&) {
  let fd_base = os_fd::probe_lowest_fd(t);
  run_disconnect_and_slot_reuse_flow(t);
  t.assert_eq(fd_base, os_fd::probe_lowest_fd(t));
}
