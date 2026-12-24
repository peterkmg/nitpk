// Exercise mapping through the epoll loop, SCM_RIGHTS and a real peer disconnect.
namespace shm_mapping_test;

import slice_pool;

import goosetest;
import native.linux;
import src.platform.os;
import src.proto.wayland;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.live.peer;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

fn test_repeated_mapped_disconnect(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  live::init_server(t, srv, true);
  defer live::teardown_server(srv, rx, tx, state);

  let fd, _ = os_fd::make_backing_file(t, 64, false);
  defer platform::close_fd(fd);

  let fd_base = os_fd::probe_lowest_fd(t);
  var peer = live::Peer {};
  defer peer.close_fd();

  var req: u8[>..] = [];
  for turn in 32 {
    let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer);
    let format = if turn % 2 == 0 { wl::SHM_FORMAT_XRGB8888 } else { wl::SHM_FORMAT_ARGB8888 };
    let surface, buffer = live::send_initial_commit(t, peer, fd, format);
    live::pump(t, srv, rx, tx, state);
    let _ = peer.drain();
    t.assert_false(peer.has_error);
    t.assert_ne(0, peer.configure_serial);
    t.assert_eq(0, state.shm_images.live);

    var source: u8[64] = [turn as u8; 64];
    t.assert_true(platform::pwrite_all(fd, source, 0));

    req.clear();
    xdg_req::req_surface_ack_configure(req, peer.xdg_id, peer.configure_serial);
    wl_req::req_surface_attach(req, surface, buffer, 0, 0);
    wl_req::req_surface_commit(req, surface);
    t.assert_true(platform::socket_write(peer.peer_fd, req));

    live::pump(t, srv, rx, tx, state);
    let _ = peer.drain();

    t.assert_false(peer.has_error);
    t.assert_eq(1, peer.released_buffers.len);
    t.assert_eq(buffer, peer.released_buffers[0]);
    t.assert_eq(1, state.shm_images.live);
    t.assert_eq(1, state.shm.live_fds);
    t.assert_eq(64, state.shm.total_copy_bytes);
    t.assert_eq(64, state.shm.total_backing_bytes);

    var overwrite: u8[64] = [0xFF; 64];
    t.assert_true(platform::pwrite_all(fd, overwrite, 0));
    t.assert_true(state.view_shm_image(state.surfaces.items[0].image).bytes == source);

    peer.close_fd();
    live::pump(t, srv, rx, tx, state);
    t.assert_eq(0, srv.live_clients);
    t.assert_eq(0, srv.object_count());
    t.assert_eq(0, state.object_count());
    t.assert_eq(0, state.shm.live_fds);
    t.assert_eq(0, state.shm.total_copy_bytes);
    t.assert_eq(0, state.shm.total_backing_bytes);
    t.assert_eq(fd_base, os_fd::probe_lowest_fd(t));
  }

  t.assert_eq(2048, state.shm.total_copied_bytes);
  t.assert_eq(1, state.shm_images.items.len);
}

// Verifies padded-stride boundaries, truncation, and single-row copies on SHM rect shims.
fn test_shm_rect_padded_and_single_row(t: goosetest::Test&) {
  let fd = os_fd::make_memfd(t, 28);
  defer platform::close_fd(fd);
  var src_bytes = default<u8[28]>();
  for i in 28 { src_bytes[i] = (i + 1) as u8; }
  t.assert_true(platform::pwrite_all(fd, src_bytes, 0));

  let src = platform::map_shm_source(fd, 28);
  t.assert_true(src != 0);
  defer {
    let _ = platform::munmap_anon(src, 28);
  }
  let dst = platform::mmap_anon(64);
  t.assert_true(dst != 0);
  defer {
    let _ = platform::munmap_anon(dst, 64);
  }

  // exact padded-stride boundary: src_off=4, rows=2, src_stride=16, row_bytes=8 -> 4 + 16 + 8 = 28
  let exact = platform::ShmRectLayout {
    row_bytes: 8,
    src_stride: 16,
    rows: 2,
    dst_stride: 12,
    opaque: 1,
    strip_rows: 0,
  };
  t.assert_eq(0, platform::copy_shm_rect(src, 28, 4, dst, exact));
  t.assert_eq(0, platform::pread_shm_rect(fd, 4, dst, exact));
  t.assert_eq(-1, platform::copy_shm_rect(src, 27, 4, dst, exact));
  t.assert_eq(1, platform::pread_shm_rect(fd, 5, dst, exact));

  // single-row padded copy succeeds even when stride exceeds remaining file bytes
  let one_row = platform::ShmRectLayout {
    row_bytes: 4,
    src_stride: 1024,
    rows: 1,
    dst_stride: 1024,
    opaque: 0,
    strip_rows: 0,
  };
  t.assert_eq(0, platform::copy_shm_rect(src, 28, 24, dst, one_row));
  t.assert_eq(0, platform::pread_shm_rect(fd, 24, dst, one_row));
  t.assert_eq(-1, platform::copy_shm_rect(src, 28, 25, dst, one_row));
}

// Verifies checked-multiply and offset overflow rejection on SHM rect shims.
fn test_shm_rect_overflow_bounds(t: goosetest::Test&) {
  let fd = os_fd::make_memfd(t, 28);
  defer platform::close_fd(fd);
  let src = platform::map_shm_source(fd, 28);
  t.assert_true(src != 0);
  defer {
    let _ = platform::munmap_anon(src, 28);
  }
  let dst = platform::mmap_anon(64);
  t.assert_true(dst != 0);
  defer {
    let _ = platform::munmap_anon(dst, 64);
  }

  let huge_src = platform::ShmRectLayout {
    row_bytes: 4,
    src_stride: 0x100000000,
    rows: 0x100000000,
    dst_stride: 4,
    opaque: 0,
    strip_rows: 0,
  };
  t.assert_eq(-1, platform::copy_shm_rect(src, 28, 0, dst, huge_src));
  t.assert_eq(-1, platform::pread_shm_rect(fd, 0, dst, huge_src));

  let huge_dst = platform::ShmRectLayout {
    row_bytes: 4,
    src_stride: 4,
    rows: 0x100000000,
    dst_stride: 0x100000000,
    opaque: 0,
    strip_rows: 0,
  };
  t.assert_eq(-1, platform::copy_shm_rect(src, 28, 0, dst, huge_dst));
  t.assert_eq(-1, platform::pread_shm_rect(fd, 0, dst, huge_dst));

  let off_overflow = platform::ShmRectLayout {
    row_bytes: 4,
    src_stride: 4,
    rows: 2,
    dst_stride: 4,
    opaque: 0,
    strip_rows: 0,
  };
  t.assert_eq(-1, platform::pread_shm_rect(fd, 0x7FFFFFFFFFFFFFFA, dst, off_overflow));
}
