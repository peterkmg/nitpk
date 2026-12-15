// Multi-client SHM fairness tests for sparse padded row fan-out and large contiguous copies.
namespace shm_fairness_test;

import slice_pool;

import goosetest;
import native.linux;
import src.core.state;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.runtime.scheduler;
import src.wire.server;
import tests.common.live.peer;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

// Maps a peer's 4x4 surface with distinct pixel bytes and verifies release and sync completion.
fn assert_healthy_shm_commit(
  t: goosetest::Test&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  peer: live::Peer&,
) {
  let fd = os_fd::make_memfd(t, 64);
  defer linux::close_fd(fd);

  var pixels: u8[64] = [0x6D; 64];
  t.assert_true(linux::pwrite_all(fd, pixels, 0));

  live::clear_events(peer);
  let surface, buffer = live::send_initial_commit(t, peer, fd, wl::SHM_FORMAT_ARGB8888);
  live::pump(t, srv, rx, tx, state);
  let _ = live::drain(peer);
  t.assert_false(peer.has_error);
  t.assert_ne(0, peer.configure_serial);

  var req: u8[>..] = [];
  xdg_req::req_surface_ack_configure(req, peer.xdg_id, peer.configure_serial);
  wl_req::req_surface_attach(req, surface, buffer, 0, 0);
  wl_req::req_surface_commit(req, surface);
  let sync_id = live::alloc_id(peer);
  wl_req::req_display_sync(req, wire::DISPLAY_ID, sync_id);
  t.assert_true(linux::socket_write(peer.peer_fd, req));

  live::pump(t, srv, rx, tx, state);
  let _ = live::drain(peer);
  t.assert_false(peer.has_error);
  t.assert_eq(1, peer.released_buffers.len);
  t.assert_eq(buffer, peer.released_buffers[0]);
  live::assert_sync_done(t, peer, sync_id);

  let surf_h, ok = core::resolve_object(srv, state, peer.slot, surface, core::ObjectKind.Surface);
  t.assert_true(ok);
  let img = state.surfaces[surf_h.slot].image;
  t.assert_true(core::view_shm_image(state, img).bytes == pixels);
}

// Writes sentinel pixels at rows 0, 511, and 1023 of a sparse 1x1024 padded file (stride 8).
fn write_sparse_fanout_sentinels(t: goosetest::Test&, fd: i32) {
  let first: u8[8] = [0x11, 0x22, 0x33, 0x44, 0xDD, 0xDD, 0xDD, 0xDD];
  let mid: u8[8] = [0x55, 0x66, 0x77, 0x88, 0xDD, 0xDD, 0xDD, 0xDD];
  let last: u8[8] = [0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xDD, 0xDD, 0xDD];
  t.assert_true(linux::pwrite_all(fd, first, 0));
  t.assert_true(linux::pwrite_all(fd, mid, 511 * 8));
  t.assert_true(linux::pwrite_all(fd, last, 1023 * 8));
}

// Creates a pool, buffer, and toplevel on `peer` and sends the initial configure commit.
fn send_custom_initial_commit(
  t: goosetest::Test&,
  peer: live::Peer&,
  fd: i32,
  pool_size: i32,
  spec: live::ShmBufferSpec,
) -> u32, u32 {
  let pool_id = live::send_create_pool(t, peer, fd, pool_size);
  let buf_id = live::send_create_buffer(t, peer, pool_id, spec);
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
  return surf, buf_id;
}

// Sends `ack_configure` (when nonzero), `attach`, and `commit` on `peer`.
fn send_peer_attach_commit(t: goosetest::Test&, peer: live::Peer&, surf: u32, buf_id: u32, ack: u32) {
  var req: u8[>..] = [];
  if ack != 0 {
    xdg_req::req_surface_ack_configure(req, peer.xdg_id, ack);
  }
  wl_req::req_surface_attach(req, surf, buf_id, 0, 0);
  wl_req::req_surface_commit(req, surf);
  t.assert_true(linux::socket_write(peer.peer_fd, req));
}

// Runs the sparse 1x1024 padded fan-out and mid-run truncation scenario alongside a healthy peer.
fn run_sparse_padded_fanout_scenario(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  live::init_server(t, srv, true);
  defer live::teardown_server(srv, rx, tx, state);

  var heavy = live::Peer {};
  var healthy = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, heavy);
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, healthy);
  defer live::close_fd(heavy);
  defer live::close_fd(healthy);

  // sparse regular file with 1x1024 padded rows (1024 per-row preads) alongside healthy peer
  let sparse_fd, _ = os_fd::make_backing_file(t, 1024 * 8, false);
  defer linux::close_fd(sparse_fd);
  write_sparse_fanout_sentinels(t, sparse_fd);

  let spec = live::ShmBufferSpec {
    width: 1,
    height: 1024,
    stride: 8,
    ..
  };
  let heavy_surf, sparse_buf = send_custom_initial_commit(t, heavy, sparse_fd, 1024 * 8, spec);
  live::pump(t, srv, rx, tx, state);
  let _ = live::drain(heavy);
  t.assert_ne(0, heavy.configure_serial);

  send_peer_attach_commit(t, heavy, heavy_surf, sparse_buf, heavy.configure_serial);
  let h_sync, sent = live::send_sync(healthy);
  t.assert_true(sent);
  live::pump(t, srv, rx, tx, state);
  let _ = live::drain(heavy);
  let _ = live::drain(healthy);

  t.assert_false(heavy.has_error);
  t.assert_eq(1, heavy.released_buffers.len);
  t.assert_eq(sparse_buf, heavy.released_buffers[0]);
  live::assert_sync_done(t, healthy, h_sync);

  let heavy_h, ok_h = core::resolve_object(srv, state, heavy.slot, heavy_surf, core::ObjectKind.Surface);
  t.assert_true(ok_h);
  let view = core::view_shm_image(state, state.surfaces[heavy_h.slot].image);
  t.assert_eq(4096, view.bytes.len);
  t.assert_eq(0x11, view.bytes[0]);
  t.assert_eq(0, view.bytes[4]);
  t.assert_eq(0x55, view.bytes[511 * 4]);
  t.assert_eq(0xCC, view.bytes[1023 * 4 + 3]);

  // truncating the sparse file before re-committing fails only heavy while healthy maps cleanly
  t.assert_eq(0, linux::ftruncate(sparse_fd, 4096));
  live::clear_events(heavy);
  send_peer_attach_commit(t, heavy, heavy_surf, sparse_buf, 0);
  live::pump(t, srv, rx, tx, state);
  let _ = live::drain(heavy);
  live::assert_error(t, heavy, sparse_buf, wl::SHM_ERROR_INVALID_FD);
  t.assert_false(srv.clients[heavy.slot].active);

  assert_healthy_shm_commit(t, srv, rx, tx, state, healthy);
}

fn test_sparse_padded_fanout_and_truncation(t: goosetest::Test&) {
  let fd_base = os_fd::probe_lowest_fd(t);
  run_sparse_padded_fanout_scenario(t);
  t.assert_eq(fd_base, os_fd::probe_lowest_fd(t));
}

// Crosses a strip boundary with a nonzero offset and a final row without trailing padding.
fn test_padded_strip_bounds(t: goosetest::Test&) {
  let strides: i32[2] = [8, 4096];
  for stride in strides {
    let buf = core::ShmBuffer {
      offset: 7,
      width: 1,
      height: 1025,
      stride: stride,
      ..
    };
    var pixels: u8[4100] = [0; 4100];
    var calls: i64 = 0;
    var bytes: i64 = 0;

    let status = core::copy_shm_pixels_with(0, pixels, buf, 4) {
      _,
      chunk,
      offset =>
        calls += 1;
      bytes += chunk.len;
      for i in chunk.len { chunk[i] = ((offset + i) % 251) as! u8; }
      chunk.len
    };

    t.assert_eq(core::ShmCopyStatus.Ok, status);
    t.assert_eq(if stride == 8 { 2 } else { 1025 }, calls);
    t.assert_eq(if stride == 8 { 8192 } else { 4100 }, bytes);

    for row in 1025 {
      for col in 4 {
        t.assert_eq(((7 + row * stride + col) % 251) as! u8, pixels[row * 4 + col]);
      }
    }
  }
}

fn test_large_contiguous_shm_copy_fairness(t: goosetest::Test&) {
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

    var heavy = live::Peer {};
    var healthy = live::Peer {};
    let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, heavy);
    let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, healthy);
    defer live::close_fd(heavy);
    defer live::close_fd(healthy);

    let big_bytes: i64 = 512 * 512 * 4;
    let big_fd = os_fd::make_memfd(t, big_bytes);
    defer linux::close_fd(big_fd);
    let corner_a: u8[4] = [0xA1, 0xB2, 0xC3, 0xD4];
    let corner_b: u8[4] = [0x4E, 0x3D, 0x2C, 0x1B];
    t.assert_true(linux::pwrite_all(big_fd, corner_a, 0));
    t.assert_true(linux::pwrite_all(big_fd, corner_b, big_bytes - 4));

    let spec = live::ShmBufferSpec {
      width: 512,
      height: 512,
      stride: 512 * 4,
      ..
    };
    let heavy_surf,
    big_buf = send_custom_initial_commit(t, heavy, big_fd, big_bytes as i32, spec);
    live::pump(t, srv, rx, tx, state);
    let _ = live::drain(heavy);
    t.assert_ne(0, heavy.configure_serial);

    send_peer_attach_commit(t, heavy, heavy_surf, big_buf, heavy.configure_serial);
    let h_sync,
    sent = live::send_sync(healthy);
    t.assert_true(sent);
    live::pump(t, srv, rx, tx, state);
    let _ = live::drain(heavy);
    let _ = live::drain(healthy);

    t.assert_false(heavy.has_error);
    t.assert_eq(1, heavy.released_buffers.len);
    t.assert_eq(big_buf, heavy.released_buffers[0]);
    live::assert_sync_done(t, healthy, h_sync);

    let heavy_h,
    ok_h = core::resolve_object(srv, state, heavy.slot, heavy_surf, core::ObjectKind.Surface);
    t.assert_true(ok_h);
    let big_view = core::view_shm_image(state, state.surfaces[heavy_h.slot].image);
    t.assert_eq(big_bytes, big_view.bytes.len);
    t.assert_eq(0xA1, big_view.bytes[0]);
    t.assert_eq(0x1B, big_view.bytes[big_bytes - 1]);

    assert_healthy_shm_commit(t, srv, rx, tx, state, healthy);
  }

  t.assert_eq(fd_base, os_fd::probe_lowest_fd(t));
}

// Leaves only the next replacement commit buffered and resumes it without another socket write.
fn test_copy_budget_revisit(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  live::init_server(t, srv, true);
  defer live::teardown_server(srv, rx, tx, state);

  var peer = live::Peer {};
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer);
  defer live::close_fd(peer);

  let size = 4 * 1024 * 1024;
  let fd = os_fd::make_memfd(t, size);
  defer linux::close_fd(fd);
  let surface, buffer = send_custom_initial_commit(t, peer, fd, size as i32, live::ShmBufferSpec {
    width: 1024,
    height: 1024,
    stride: 4096,
    ..
  });
  live::pump(t, srv, rx, tx, state);
  let _ = live::drain(peer);

  var req: u8[>..] = [];
  xdg_req::req_surface_ack_configure(req, peer.xdg_id, peer.configure_serial);
  wl_req::req_surface_attach(req, surface, buffer, 0, 0);
  wl_req::req_surface_commit(req, surface);
  wl_req::req_surface_attach(req, surface, buffer, 0, 0);
  wl_req::req_surface_commit(req, surface);
  let sync_id = live::alloc_id(peer);
  wl_req::req_display_sync(req, wire::DISPLAY_ID, sync_id);
  t.assert_true(linux::socket_write(peer.peer_fd, req));

  var rt = runtime::Loop {};
  t.assert_true(live::step(srv, rx, tx, state, rt));
  let _ = live::drain(peer);
  t.assert_eq(wire::slot_bit(peer.slot), srv.buffered_mask);
  t.assert_eq(1, peer.released_buffers.len);
  t.assert_eq(size as u64, state.shm.total_copied_bytes);

  t.assert_true(live::step(srv, rx, tx, state, rt));
  let _ = live::drain(peer);
  t.assert_eq(0, srv.buffered_mask);
  t.assert_eq(2, peer.released_buffers.len);
  t.assert_eq((size * 2) as u64, state.shm.total_copied_bytes);
  live::assert_sync_done(t, peer, sync_id);
}
