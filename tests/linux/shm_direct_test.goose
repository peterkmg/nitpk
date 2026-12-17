// Integration tests for direct SHM staging slots, lazy mmap, in-place repair, and truncation safety.
namespace shm_direct_test;

import slice_pool;

import goosetest;
import native.linux;
import src.core.dispatch;
import src.core.state;
import src.geom.geom;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.wire.server;
import tests.common.live.peer;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

// Installs two anonymous mappings as renderer-owned direct staging slots on `state`.
fn install_direct_slots<C>(t: C&, state: core::State&, capacity: i64) {
  for i in core::DIRECT_SLOT_COUNT {
    let addr = linux::mmap_anon(capacity as u64);
    t.assert_ne(0, addr);
    state.direct_slots.slots[i] = core::DirectSlot {
      addr: addr,
      capacity: capacity,
      ..
    };
  }
  state.direct_slots.enabled = true;
}

// Releases anonymous direct staging slots installed by `install_direct_slots`.
fn release_direct_slots(state: core::State&) {
  state.direct_slots.enabled = false;
  for i in core::DIRECT_SLOT_COUNT {
    let slot .= state.direct_slots.slots[i];
    if slot.addr != 0 {
      linux::munmap_anon(slot.addr, slot.capacity as u64);
      slot = core::DirectSlot {};
    }
  }
}

// Sends a Wayland attach, optional damage rect, and commit on `surface`.
fn send_buffer_commit<C>(t: C&, peer: live::Peer&, surface: u32, buffer: u32, damage: geom::Rect) {
  var req: u8[>..] = [];
  wl_req::req_surface_attach(req, surface, buffer, 0, 0);
  if damage.width > 0 && damage.height > 0 {
    wl_req::req_surface_damage(req, surface, damage.x, damage.y, damage.width, damage.height);
  }
  wl_req::req_surface_commit(req, surface);
  t.assert_true(linux::socket_write(peer.peer_fd, req));
}

// Binds compositor and xdg_wm_base, creates a toplevel surface, and pumps initial configure.
fn map_shm_toplevel<C>(
  t: C&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  peer: live::Peer&,
) -> u32, u32 {
  let compositor = live::alloc_id(peer);
  let wm = live::alloc_id(peer);
  let surface = live::alloc_id(peer);
  let xdg_surf = live::alloc_id(peer);
  let top = live::alloc_id(peer);
  peer.xdg_id = xdg_surf;

  var req: u8[>..] = [];
  wl_req::req_registry_bind(req, peer.registry_id, core::GLOBAL_COMPOSITOR, wl::COMPOSITOR_INTERFACE, 1, compositor);
  wl_req::req_registry_bind(req, peer.registry_id, core::GLOBAL_XDG_WM_BASE, xdg::WM_BASE_INTERFACE, 1, wm);
  wl_req::req_compositor_create_surface(req, compositor, surface);
  xdg_req::req_wm_base_get_xdg_surface(req, wm, xdg_surf, surface);
  xdg_req::req_surface_get_toplevel(req, xdg_surf, top);
  wl_req::req_surface_commit(req, surface);
  t.assert_true(linux::socket_write(peer.peer_fd, req));
  live::pump(t, srv, rx, tx, state);
  let _ = live::drain(peer);
  t.assert_ne(0, peer.configure_serial);
  return surface, xdg_surf;
}

// Creates an XRGB8888 buffer from `fd` and commits it after acknowledging configure.
fn attach_and_commit_shm<C>(
  t: C&,
  peer: live::Peer&,
  surface: u32,
  fd: i32,
  size: geom::Rect,
  stride: i32,
) -> u32 {
  let pool_bytes = (stride as i64) * size.height;
  let pool = live::send_create_pool(t, peer, fd, pool_bytes as i32);
  let buf = live::alloc_id(peer);

  var req: u8[>..] = [];
  wl_req::req_shm_pool_create_buffer(req, pool, buf, 0, size.width, size.height, stride, wl::SHM_FORMAT_XRGB8888);
  xdg_req::req_surface_ack_configure(req, peer.xdg_id, peer.configure_serial);
  wl_req::req_surface_attach(req, surface, buf, 0, 0);
  wl_req::req_surface_damage(req, surface, 0, 0, size.width, size.height);
  wl_req::req_surface_commit(req, surface);
  t.assert_true(linux::socket_write(peer.peer_fd, req));
  return buf;
}

// Fills a sub-rectangle of a strided BGRA/BGRX buffer with a constant 4-byte pixel value.
fn fill_rect(buf: u8[:], stride: i32, area: geom::Rect, pixel: u8[4]) {
  for y in area.height {
    for x in area.width {
      let off = (area.y + y) * (stride as i64) + (area.x + x) * 4;
      buf[off] = pixel[0];
      buf[off + 1] = pixel[1];
      buf[off + 2] = pixel[2];
      buf[off + 3] = pixel[3];
    }
  }
}

// Verifies four consecutive BGRA bytes at `off` in `out` match `expected`.
fn assert_pixel<C>(t: C&, out: const u8[:], off: i64, expected: u8[4]) {
  t.assert_eq(expected[0], out[off]);
  t.assert_eq(expected[1], out[off + 1]);
  t.assert_eq(expected[2], out[off + 2]);
  t.assert_eq(expected[3], out[off + 3]);
}

fn test_direct_shm_copy_lazy_mmap_and_repair(t: goosetest::Test&) {
  let w: i32 = 64;
  let h: i32 = 64;
  let stride: i32 = w * 4 + 4;
  let pool_bytes = (stride as i64) * h;
  let copy_bytes = (w as i64) * h * 4;

  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  live::init_server(t, srv, true);
  defer live::teardown_server(srv, rx, tx, state);
  install_direct_slots(t, state, copy_bytes);
  defer release_direct_slots(state);

  var peer = live::Peer {};
  defer live::close_fd(peer);
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer);
  let fd = os_fd::make_memfd(t, pool_bytes);
  defer linux::close_fd(fd);

  var src: u8[>..] = [];
  src.resize(pool_bytes, 0);
  fill_rect(src, stride, geom::rect(0, 0, w, h), [10, 20, 30, 7]);
  t.assert_true(linux::pwrite_all(fd, src, 0));

  let surface, _ = map_shm_toplevel(t, srv, rx, tx, state, peer);
  let buf = attach_and_commit_shm(t, peer, surface, fd, geom::rect(0, 0, w, h), stride);
  live::pump(t, srv, rx, tx, state);
  let _ = live::drain(peer);
  t.assert_false(peer.has_error);
  t.assert_eq(1, state.direct_slots.direct_copies);
  t.assert_eq(0, state.shm_backings[0].map_addr);

  let img0 = core::live_slot(state.shm_images, state.surfaces[0].image);
  guard img0 else {
    t.assert_true(false);
    return;
  }
  let slot_addr = state.direct_slots.slots[img0.direct_slot].addr;
  var out: u8[>..] = [];
  out.resize(copy_bytes, 0);
  linux::read_mapped(slot_addr, 0, out[0], copy_bytes as u64);
  assert_pixel(t, out, 0, [10, 20, 30, 255]);

  fill_rect(src, stride, geom::rect(16, 16, 8, 8), [99, 88, 77, 3]);
  t.assert_true(linux::pwrite_all(fd, src, 0));
  send_buffer_commit(t, peer, surface, buf, geom::rect(16, 16, 8, 8));
  live::pump(t, srv, rx, tx, state);
  let _ = live::drain(peer);
  t.assert_false(peer.has_error);
  t.assert_eq(2, state.direct_slots.direct_copies);
  t.assert_eq(1, state.direct_slots.direct_repairs);
  t.assert_eq(256, state.direct_slots.repair_bytes);
  t.assert_ne(0, state.shm_backings[0].map_addr);

  linux::read_mapped(slot_addr, 0, out[0], copy_bytes as u64);
  assert_pixel(t, out, 0, [10, 20, 30, 255]);
  assert_pixel(t, out, (16 * w + 16) * 4, [99, 88, 77, 255]);

  live::close_fd(peer);
  live::pump(t, srv, rx, tx, state);
  t.assert_eq(0, state.shm.live_fds);
  t.assert_eq(0, state.shm.total_copy_bytes);
}

fn test_direct_shm_truncation_and_fallback(t: goosetest::Test&) {
  let w: i32 = 32;
  let h: i32 = 32;
  let copy_bytes = (w as i64) * h * 4;

  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  live::init_server(t, srv, true);
  defer live::teardown_server(srv, rx, tx, state);

  install_direct_slots(t, state, 256);
  defer release_direct_slots(state);

  var peer = live::Peer {};
  defer live::close_fd(peer);
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer);

  let fd = os_fd::make_memfd(t, copy_bytes);
  defer linux::close_fd(fd);
  var fill: u8[>..] = [];
  fill.resize(copy_bytes, 42);
  t.assert_true(linux::pwrite_all(fd, fill, 0));

  let surface, _ = map_shm_toplevel(t, srv, rx, tx, state, peer);
  let buf = attach_and_commit_shm(t, peer, surface, fd, geom::rect(0, 0, w, h), w * 4);
  live::pump(t, srv, rx, tx, state);
  let _ = live::drain(peer);

  t.assert_false(peer.has_error);
  t.assert_eq(0, state.direct_slots.direct_copies);
  t.assert_eq(1, peer.released_buffers.len);

  release_direct_slots(state);
  install_direct_slots(t, state, copy_bytes);
  peer.released_buffers.clear();
  t.assert_eq(0, linux::ftruncate(fd, copy_bytes - 1));

  send_buffer_commit(t, peer, surface, buf, geom::rect(0, 0, w, h));
  live::pump(t, srv, rx, tx, state);
  let _ = live::drain(peer);

  t.assert_true(peer.has_error);
  t.assert_eq(0, peer.released_buffers.len);
  t.assert_eq(0, state.direct_slots.direct_copies);
}
