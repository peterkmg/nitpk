// Fault-injection tests for wl_shm copy paths: shrink before/during copy, short reads, ReadError, and error codes.
namespace shm_fault_test;

import slice_pool;

import goosetest;
import native.linux;
import src.platform.os;
import src.proto.wayland;
import src.server.lifecycle;
import src.wayland.state;
import tests.common.live.peer;
import tests.common.os_fd;
import tests.common.proto.wayland_client;

// Exercises a full pool/buffer/copy/destroy/sync round-trip on an already-bound healthy peer.
fn assert_healthy_peer_progress(
  t: goosetest::Test&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  peer: live::Peer&,
) {
  let file_fd, _ = os_fd::make_backing_file(t, 64, false);
  defer platform::close_fd(file_fd);

  peer.clear_events();
  let pool_id = live::send_create_pool(t, peer, file_fd, 64);
  let buf_id = peer.alloc_id();
  let sync_id = peer.alloc_id();
  var req: u8[>..] = [];
  t.assert_true(wl_req::req_shm_pool_create_buffer(req, pool_id, buf_id, 0, 2, 2, 8, wl::SHM_FORMAT_ARGB8888));
  t.assert_true(wl_req::req_display_sync(req, wire::DISPLAY_ID, sync_id));
  t.assert_true(platform::socket_write(peer.peer_fd, req));
  live::pump(t, srv, rx, tx, state);
  let _ = peer.drain();
  live::assert_sync_done(t, peer, sync_id);

  let img_h, status = live::copy_buffer(t, srv, state, peer, buf_id);
  t.assert_eq(wayland::ShmCopyStatus.Ok, status);
  t.assert_true(state.release_shm_image(img_h));

  var cleanup: u8[>..] = [];
  t.assert_true(wl_req::req_buffer_destroy(cleanup, buf_id));
  t.assert_true(wl_req::req_shm_pool_destroy(cleanup, pool_id));
  t.assert_true(platform::socket_write(peer.peer_fd, cleanup));
  live::pump(t, srv, rx, tx, state);
}

// Forces a backing file truncation before copy starts and verifies rollback and v1 error delivery.
fn run_shrink_before_copy(
  t: goosetest::Test&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) {
  let bad_fd, _ = os_fd::make_backing_file(t, 128, false);
  defer platform::close_fd(bad_fd);

  var bad_peer = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, bad_peer);
  defer bad_peer.close_fd();

  let pool_id = live::send_create_pool(t, bad_peer, bad_fd, 128);
  let buf_id = live::send_create_buffer(t, bad_peer, pool_id, live::ShmBufferSpec {
    width: 8,
    height: 4,
    stride: 32,
    ..
  });
  live::pump(t, srv, rx, tx, state);

  t.assert_eq(0, linux::ftruncate(bad_fd, 40));
  let buf_h, ok = wayland::resolve_object(srv, state, bad_peer.slot, buf_id, wayland::ObjectKind.Buffer);
  t.assert_true(ok);
  let img_h, st = state.copy_shm_buffer(buf_h, srv.clients[bad_peer.slot].gen);
  t.assert_eq(wayland::ShmCopyStatus.BackingTruncated, st);
  t.assert_false(img_h.is_set());
  t.assert_eq(0, state.shm_images.live);
  t.assert_eq(0, state.shm.total_copy_bytes);

  wayland::post_shm_copy_error(srv, tx, state, buf_h, st);
  live::pump(t, srv, rx, tx, state);
  let _ = bad_peer.drain();
  live::assert_error(t, bad_peer, buf_id, wl::SHM_ERROR_INVALID_FD);
  t.assert_eq(0, state.shm.live_fds);
}

// Forces a backing file truncation mid-copy between short reads and verifies zero partial image exposure.
fn run_shrink_during_copy(
  t: goosetest::Test&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) {
  let bad_fd, _ = os_fd::make_backing_file(t, 128, false);
  defer platform::close_fd(bad_fd);
  var data: u8[128] = [0x42; 128];
  t.assert_true(platform::pwrite_all(bad_fd, data, 0));

  var bad_peer = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, bad_peer);
  defer bad_peer.close_fd();

  let pool_id = live::send_create_pool(t, bad_peer, bad_fd, 128);
  let buf_id = live::send_create_buffer(t, bad_peer, pool_id, live::ShmBufferSpec {
    width: 8,
    height: 4,
    stride: 32,
    format: wl::SHM_FORMAT_ARGB8888,
    ..
  });
  live::pump(t, srv, rx, tx, state);

  let buf_h, ok = wayland::resolve_object(srv, state, bad_peer.slot, buf_id, wayland::ObjectKind.Buffer);
  t.assert_true(ok);

  var chunks: i64 = 0;
  let img_h, st = state.copy_shm_buffer_with(buf_h, srv.clients[bad_peer.slot].gen) {
    fd,
    dst,
    offset =>
      chunks += 1;
    if chunks == 2 {
      let _ = linux::ftruncate(bad_fd, 16);
    }
    let cap = if dst.len > 16 { 16 } else { dst.len };
    platform::pread_once(fd, dst[..cap], offset)
  };

  t.assert_eq(wayland::ShmCopyStatus.BackingTruncated, st);
  t.assert_false(img_h.is_set());
  t.assert_eq(2, chunks);
  t.assert_eq(0, state.shm_images.live);
  t.assert_eq(0, state.shm.total_copy_bytes);

  wayland::post_shm_copy_error(srv, tx, state, buf_h, st);
  live::pump(t, srv, rx, tx, state);
  let _ = bad_peer.drain();
  live::assert_error(t, bad_peer, buf_id, wl::SHM_ERROR_INVALID_FD);
  t.assert_eq(0, state.shm.live_fds);
}

fn test_shm_shrink_before_and_during_copy(t: goosetest::Test&) {
  let fd_base = os_fd::probe_lowest_fd(t);
  {
    var srv = server::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var pixels = slice_pool<u8> {};
    var state = wayland::State {};
    state.pixels .= pixels;
    live::init_server(t, srv, true);
    defer live::teardown_server(srv, rx, tx, state);

    var healthy_peer = live::Peer {};
    let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, healthy_peer);
    defer healthy_peer.close_fd();

    run_shrink_before_copy(t, srv, rx, tx, state);
    run_shrink_during_copy(t, srv, rx, tx, state);

    t.assert_true(srv.running);
    assert_healthy_peer_progress(t, srv, rx, tx, state, healthy_peer);
    t.assert_eq(0, state.shm.live_fds);
    t.assert_eq(0, state.shm.total_backing_bytes);
    t.assert_eq(0, state.shm.total_copy_bytes);
  }

  t.assert_eq(fd_base, os_fd::probe_lowest_fd(t));
}

// Fills a 1x`rows` padded buffer (stride 8) with distinct per-row BGRA bytes and 0xEE poison padding.
fn write_tall_padded_pattern(t: goosetest::Test&, fd: i32, rows: i64) {
  var row = default<u8[8]>();
  for y in rows {
    row[0] = (y & 0xFF) as! u8;
    row[1] = ((y * 3 + 17) & 0xFF) as! u8;
    row[2] = ((y * 7 + 91) & 0xFF) as! u8;
    row[3] = ((y * 5 + 3) & 0xFF) as! u8;
    row[4] = 0xEE;
    row[5] = 0xEE;
    row[6] = 0xEE;
    row[7] = 0xEE;
    t.assert_true(platform::pwrite_all(fd, row, y * 8));
  }
}

// Verifies packed 1x`rows` pixels match `write_tall_padded_pattern` with zero 0xEE padding leakage.
fn assert_tall_padded_view(t: goosetest::Test&, view: wayland::PixelView, rows: i64) {
  t.assert_true(view.valid);
  t.assert_eq(1, view.width);
  t.assert_eq(rows as i32, view.height);
  t.assert_eq(4, view.stride);
  t.assert_eq(rows * 4, view.bytes.len);

  for y in rows {
    let base = y * 4;
    t.assert_eq((y & 0xFF) as! u8, view.bytes[base]);
    t.assert_eq(((y * 3 + 17) & 0xFF) as! u8, view.bytes[base + 1]);
    t.assert_eq(((y * 7 + 91) & 0xFF) as! u8, view.bytes[base + 2]);
    t.assert_eq(((y * 5 + 3) & 0xFF) as! u8, view.bytes[base + 3]);
  }
}

// Verifies 2-byte short reads, injected ReadError (-1), and oversized read return on a padded 1x64 buffer.
fn assert_padded_short_and_err_reads(
  t: goosetest::Test&,
  state: wayland::State&,
  buf_h: ds::Handle,
  gen: u32,
  rows: i64,
) {
  var short_calls: i64 = 0;
  let img_ok, st_ok = state.copy_shm_buffer_with(buf_h, gen) {
    src_fd,
    dst,
    offset =>
      short_calls += 1;
    let cap = if dst.len > 2 { 2 } else { dst.len };
    platform::pread_once(src_fd, dst[..cap], offset)
  };
  t.assert_eq(wayland::ShmCopyStatus.Ok, st_ok);
  // one strip includes the interior gaps but ends at the last pixel
  t.assert_eq((rows * 8 - 4) / 2, short_calls);
  assert_tall_padded_view(t, state.view_shm_image(img_ok), rows);
  t.assert_true(state.release_shm_image(img_ok));

  // injected ReadError (-1) mid-row rolls back cleanly without leaking images or bytes
  var fail_calls: i64 = 0;
  let img_err, st_err = state.copy_shm_buffer_with(buf_h, gen) {
    src_fd,
    dst,
    offset =>
      fail_calls += 1;
    if fail_calls == 19 {
      -1 as i64
    } else {
      let cap = if dst.len > 2 { 2 } else { dst.len };
      platform::pread_once(src_fd, dst[..cap], offset)
    }
  };
  t.assert_eq(wayland::ShmCopyStatus.ReadError, st_err);
  t.assert_false(img_err.is_set());
  t.assert_eq(0, state.shm_images.live);
  t.assert_eq(0, state.shm.total_copy_bytes);

  // injected bogus oversized return (> dst.len) also fails cleanly as ReadError
  let img_over, st_over = state.copy_shm_buffer_with(buf_h, gen) {
    src_fd,
    dst,
    offset => dst.len + 1
  };
  t.assert_eq(wayland::ShmCopyStatus.ReadError, st_over);
  t.assert_false(img_over.is_set());
}

// Runs bounded short-read, ReadError, and mid-row truncation faults on a padded 1x64 buffer.
fn run_padded_fault_cases(
  t: goosetest::Test&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  use_memfd: bool,
) {
  let rows: i64 = 64;
  let pool_bytes = rows * 8;
  let fd = if use_memfd {
    os_fd::make_memfd(t, pool_bytes)
  } else {
    let regular_fd, _ = os_fd::make_backing_file(t, pool_bytes, false);
    regular_fd
  };
  defer platform::close_fd(fd);
  write_tall_padded_pattern(t, fd, rows);

  var peer = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer);
  defer peer.close_fd();

  let pool_id = live::send_create_pool(t, peer, fd, pool_bytes as i32);
  let buf_id = live::send_create_buffer(t, peer, pool_id, live::ShmBufferSpec {
    width: 1,
    height: rows as i32,
    stride: 8,
    ..
  });
  live::pump(t, srv, rx, tx, state);

  let buf_h, ok = wayland::resolve_object(srv, state, peer.slot, buf_id, wayland::ObjectKind.Buffer);
  t.assert_true(ok);
  let gen = srv.clients[peer.slot].gen;
  assert_padded_short_and_err_reads(t, state, buf_h, gen, rows);

  // truncation during a short strip read returns BackingTruncated and posts SHM_ERROR_INVALID_FD
  let img_tr, st_tr = state.copy_shm_buffer_with(buf_h, gen) {
    src_fd,
    dst,
    offset =>
      if offset == 160 { let _ = linux::ftruncate(fd, 160); }
    let cap = if dst.len > 2 { 2 } else { dst.len };
    platform::pread_once(src_fd, dst[..cap], offset)
  };
  t.assert_eq(wayland::ShmCopyStatus.BackingTruncated, st_tr);
  t.assert_false(img_tr.is_set());
  t.assert_eq(0, state.shm_images.live);
  t.assert_eq(0, state.shm.total_copy_bytes);

  wayland::post_shm_copy_error(srv, tx, state, buf_h, st_tr);
  live::pump(t, srv, rx, tx, state);
  let _ = peer.drain();
  live::assert_error(t, peer, buf_id, wl::SHM_ERROR_INVALID_FD);
}

// Exercises post_shm_copy_error mappings for ReadError, OutOfRange, and LimitExceeded.
fn run_copy_error_code_cases(
  t: goosetest::Test&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) {
  let fd = os_fd::make_memfd(t, 64);
  defer platform::close_fd(fd);

  let statuses = [
    wayland::ShmCopyStatus.ReadError,
    wayland::ShmCopyStatus.OutOfRange,
    wayland::ShmCopyStatus.LimitExceeded,
  ];
  let codes = [wl::SHM_ERROR_INVALID_FD, wl::SHM_ERROR_INVALID_STRIDE, wl::DISPLAY_ERROR_NO_MEMORY];

  for status, idx in statuses {
    var peer = live::Peer {};
    let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer);
    defer peer.close_fd();

    let pool_id = live::send_create_pool(t, peer, fd, 64);
    let buf_id = live::send_create_buffer(t, peer, pool_id, live::ShmBufferSpec {});
    live::pump(t, srv, rx, tx, state);

    let buf_h, ok = wayland::resolve_object(srv, state, peer.slot, buf_id, wayland::ObjectKind.Buffer);
    t.assert_true(ok);
    wayland::post_shm_copy_error(srv, tx, state, buf_h, status);
    live::pump(t, srv, rx, tx, state);
    let _ = peer.drain();

    let expected_id = if status == wayland::ShmCopyStatus.LimitExceeded { wire::DISPLAY_ID } else { buf_id };
    live::assert_error(t, peer, expected_id, codes[idx]);
  }
}

fn test_padded_shm_faults_with_healthy_peer(t: goosetest::Test&) {
  let fd_base = os_fd::probe_lowest_fd(t);
  {
    var srv = server::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var pixels = slice_pool<u8> {};
    var state = wayland::State {};
    state.pixels .= pixels;
    live::init_server(t, srv, true);
    defer live::teardown_server(srv, rx, tx, state);

    var healthy = live::Peer {};
    let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, healthy);
    defer healthy.close_fd();

    run_padded_fault_cases(t, srv, rx, tx, state, true);
    live::assert_sync(t, srv, rx, tx, state, healthy);

    run_padded_fault_cases(t, srv, rx, tx, state, false);
    run_copy_error_code_cases(t, srv, rx, tx, state);
    assert_healthy_peer_progress(t, srv, rx, tx, state, healthy);
  }

  t.assert_eq(fd_base, os_fd::probe_lowest_fd(t));
}
