// End-to-end Vulkan tests for single-thread StandaloneOutput DMA, overlap, fallback, and teardown safety.
namespace standalone_test;

import slice_pool;

import goosetest;
import native.linux;
import native.vulkan;
import src.core.dispatch;
import src.core.state;
import src.geom.geom;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.render.device;
import src.render.standalone;
import src.render.standalone_submit;
import src.runtime.event_loop;
import src.runtime.scheduler;
import src.wire.server;
import tests.common.live.peer;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;
import tests.common.vulkan;

namespace vk = vulkan;

// Pairs Vulkan standalone output state with its runtime scheduler for concise test helpers.
struct StandaloneLoop {
  device: render::Device&? = null,
  out: render::StandaloneOutput&? = null,
  rt: runtime::Loop&? = null,
}

// Fills a rectangle in a tightly packed 4-byte pixel buffer with `pixel`.
fn fill_rect(buf: u8[:], width: i32, area: geom::Rect, pixel: u8[4]) {
  let stride = (width as i64) * 4;
  for y in area.height {
    for x in area.width {
      let off = (area.y + y) * stride + (area.x + x) * 4;
      buf[off] = pixel[0];
      buf[off + 1] = pixel[1];
      buf[off + 2] = pixel[2];
      buf[off + 3] = pixel[3];
    }
  }
}

// Drives the standalone event loop until the submitted GPU frame has retired.
fn pump_standalone<C>(
  t: C&,
  loop_ctx: StandaloneLoop&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
) {
  let device = loop_ctx.device;
  let out = loop_ctx.out;
  let rt = loop_ctx.rt;
  guard device && out && rt else {
    t.assert_true(false);
    return;
  }

  var events: linux::PollEvent[16] = [linux::PollEvent {
    tag: 0,
    events: 0
  }; 16];
  for i in 32 {
    let ok = runtime::step_with_output(srv, rx, tx, state, rt, events, core::drain_requests) {
      s,
      st,
      loop_rt => render::service_standalone(device, out, s, tx, st, loop_rt)
    };
    t.assert_true(ok);
    if out.ready && !out.submitted && srv.flush_mask == 0 && srv.buffered_mask == 0 {
      return;
    }
    t.assert_true(i < 31);
  }
}

// Sends compositor/xdg_wm_base binds and an initial empty toplevel commit on `peer`.
fn send_map_toplevel<C>(t: C&, peer: live::Peer&) -> u32 {
  let compositor = live::alloc_id(peer);
  let wm = live::alloc_id(peer);
  let surface = live::alloc_id(peer);
  let xdg_surf = live::alloc_id(peer);
  let top = live::alloc_id(peer);
  peer.xdg_id = xdg_surf;

  var req: u8[>..] = [];
  wl_req::req_registry_bind(req, peer.registry_id, core::GLOBAL_COMPOSITOR, wl::COMPOSITOR_INTERFACE, 4, compositor);
  wl_req::req_registry_bind(req, peer.registry_id, core::GLOBAL_XDG_WM_BASE, xdg::WM_BASE_INTERFACE, 1, wm);
  wl_req::req_compositor_create_surface(req, compositor, surface);
  xdg_req::req_wm_base_get_xdg_surface(req, wm, xdg_surf, surface);
  xdg_req::req_surface_get_toplevel(req, xdg_surf, top);
  wl_req::req_surface_commit(req, surface);
  t.assert_true(linux::socket_write(peer.peer_fd, req));
  return surface;
}

// Sends attach, damage, and commit for `buffer` on `surface`.
fn commit_buffer<C>(
  t: C&,
  peer: live::Peer&,
  surface: u32,
  buffer: u32,
  damage: geom::Rect,
  ack_configure: bool,
) {
  var req: u8[>..] = [];
  if ack_configure {
    xdg_req::req_surface_ack_configure(req, peer.xdg_id, peer.configure_serial);
  }
  wl_req::req_surface_attach(req, surface, buffer, 0, 0);
  if damage.width > 0 && damage.height > 0 {
    wl_req::req_surface_damage(req, surface, damage.x, damage.y, damage.width, damage.height);
  }
  wl_req::req_surface_commit(req, surface);
  t.assert_true(linux::socket_write(peer.peer_fd, req));
}

// Rotate the previous image without attaching another buffer.
fn rotate_retained_frame<C>(t: C&, peer: live::Peer&, surface: u32) {
  let cb = live::alloc_id(peer);
  var req: u8[>..] = [];
  wl_req::req_surface_set_buffer_transform(req, surface, 1);
  wl_req::req_surface_frame(req, surface, cb);
  wl_req::req_surface_commit(req, surface);
  t.assert_true(linux::socket_write(peer.peer_fd, req));
}

// Verifies one 4-byte pixel in `pixels` at offset `off` matches expected `(r, g, b, a)` for target format.
fn assert_target_rgba<C>(t: C&, pixels: const u8[:], off: i64, is_bgra: bool, rgba: u8[4]) {
  if is_bgra {
    t.assert_eq(rgba[2], pixels[off]);
    t.assert_eq(rgba[1], pixels[off + 1]);
    t.assert_eq(rgba[0], pixels[off + 2]);
    t.assert_eq(rgba[3], pixels[off + 3]);
  } else {
    t.assert_eq(rgba[0], pixels[off]);
    t.assert_eq(rgba[1], pixels[off + 1]);
    t.assert_eq(rgba[2], pixels[off + 2]);
    t.assert_eq(rgba[3], pixels[off + 3]);
  }
}

// Allocates an XRGB8888 and ARGB8888 buffer pair from `fd` on `peer`.
fn create_format_buffers<C>(t: C&, peer: live::Peer&, fd: i32, w: i32) -> u32, u32 {
  let bytes = (w as i64) * w * 4;
  let pool = live::send_create_pool(t, peer, fd, bytes as i32);
  let xrgb = live::send_create_buffer(t, peer, pool, live::ShmBufferSpec {
    width: w,
    height: w,
    stride: w * 4,
    format: wl::SHM_FORMAT_XRGB8888,
    ..
  });
  let argb = live::send_create_buffer(t, peer, pool, live::ShmBufferSpec {
    width: w,
    height: w,
    stride: w * 4,
    format: wl::SHM_FORMAT_ARGB8888,
    ..
  });
  return xrgb, argb;
}

// Verifies DMA full, VRAM patch, unchanged-buffer restore after DMA, and ARGB8888 overlap readback.
fn verify_dma_frames<C>(
  t: C&,
  loop_ctx: StandaloneLoop&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
) {
  let device = loop_ctx.device;
  let out = loop_ctx.out;
  guard device && out else {
    t.assert_true(false);
    return;
  }

  let w: i32 = 64;
  let bytes = (w as i64) * w * 4;
  var peer = live::Peer {};
  defer live::close_fd(peer);
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer);
  let surface = send_map_toplevel(t, peer);
  pump_standalone(t, loop_ctx, srv, rx, tx, state);
  let _ = live::drain(peer);
  t.assert_ne(0, peer.configure_serial);

  let fd = os_fd::make_memfd(t, bytes);
  defer linux::close_fd(fd);
  let xrgb_buf, argb_buf = create_format_buffers(t, peer, fd, w);
  let is_bgra = device.dma != 0;
  let existing = vk_harness::Control.Existing;
  var src: u8[>..] = [];
  src.resize(bytes, 0);
  var rb: u8[>..] = [];
  rb.resize(bytes, 0);

  fill_rect(src, w, geom::rect(0, 0, w, w), [30, 20, 10, 7]);
  t.assert_true(linux::pwrite_all(fd, src, 0));
  commit_buffer(t, peer, surface, xrgb_buf, geom::rect(0, 0, w, w), true);
  pump_standalone(t, loop_ctx, srv, rx, tx, state);
  let _ = live::drain(peer);
  t.assert_false(peer.has_error);
  t.assert_eq(1, out.serial);
  let _ = vk_harness::draw_and_read(t, device, out.targets[0], existing, rb);
  assert_target_rgba(t, rb, (4 * w + 4) * 4, is_bgra, [10, 20, 30, 255]);

  fill_rect(src, w, geom::rect(16, 16, 8, 8), [77, 88, 99, 5]);
  t.assert_true(linux::pwrite_all(fd, src, 0));
  commit_buffer(t, peer, surface, xrgb_buf, geom::rect(16, 16, 8, 8), false);
  pump_standalone(t, loop_ctx, srv, rx, tx, state);
  let _ = live::drain(peer);
  t.assert_eq(2, out.serial);
  if is_bgra { t.assert_true(out.vram_copies >= 1); }
  let _ = vk_harness::draw_and_read(t, device, out.targets[1], existing, rb);
  assert_target_rgba(t, rb, (4 * w + 4) * 4, is_bgra, [10, 20, 30, 255]);
  assert_target_rgba(t, rb, (18 * w + 18) * 4, is_bgra, [99, 88, 77, 255]);

  // restore the saved DMA image before sampling it with a new transform
  rotate_retained_frame(t, peer, surface);
  pump_standalone(t, loop_ctx, srv, rx, tx, state);
  let _ = live::drain(peer);
  t.assert_eq(3, out.serial);
  let _ = vk_harness::draw_and_read(t, device, out.targets[2], existing, rb);
  assert_target_rgba(t, rb, (4 * w + 4) * 4, is_bgra, [10, 20, 30, 255]);
  assert_target_rgba(t, rb, (18 * w + 18) * 4, is_bgra, [10, 20, 30, 255]);
  assert_target_rgba(t, rb, (18 * w + 45) * 4, is_bgra, [99, 88, 77, 255]);

  fill_rect(src, w, geom::rect(0, 0, w, w), [200, 100, 50, 255]);
  t.assert_true(linux::pwrite_all(fd, src, 0));
  commit_buffer(t, peer, surface, argb_buf, geom::rect(0, 0, w, w), false);
  pump_standalone(t, loop_ctx, srv, rx, tx, state);
  let _ = live::drain(peer);
  t.assert_eq(4, out.serial);
  let _ = vk_harness::draw_and_read(t, device, out.targets[0], existing, rb);
  assert_target_rgba(t, rb, (10 * w + 10) * 4, is_bgra, [50, 100, 200, 255]);
  live::close_fd(peer);
  pump_standalone(t, loop_ctx, srv, rx, tx, state);
}

// Verifies full, partial-damage, and coalesced multi-commit readback on single-queue fallback.
fn verify_fallback_frames<C>(
  t: C&,
  loop_ctx: StandaloneLoop&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
) {
  let device = loop_ctx.device;
  let out = loop_ctx.out;
  guard device && out else {
    t.assert_true(false);
    return;
  }

  let w: i32 = 64;
  let bytes = (w as i64) * w * 4;
  var peer = live::Peer {};
  defer live::close_fd(peer);
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, peer);

  let surface = send_map_toplevel(t, peer);
  pump_standalone(t, loop_ctx, srv, rx, tx, state);
  let _ = live::drain(peer);
  t.assert_ne(0, peer.configure_serial);

  let fd = os_fd::make_memfd(t, bytes);
  defer linux::close_fd(fd);
  let pool = live::send_create_pool(t, peer, fd, bytes as i32);
  let buf = live::send_create_buffer(t, peer, pool, live::ShmBufferSpec {
    width: w,
    height: w,
    stride: w * 4,
    format: wl::SHM_FORMAT_XRGB8888,
    ..
  });

  var src: u8[>..] = [];
  src.resize(bytes, 0);
  fill_rect(src, w, geom::rect(0, 0, w, w), [60, 120, 180, 9]);
  t.assert_true(linux::pwrite_all(fd, src, 0));
  commit_buffer(t, peer, surface, buf, geom::rect(0, 0, w, w), true);
  pump_standalone(t, loop_ctx, srv, rx, tx, state);
  let _ = live::drain(peer);
  t.assert_false(peer.has_error);
  t.assert_eq(1, out.serial);

  let existing = vk_harness::Control.Existing;
  var rb: u8[>..] = [];
  rb.resize(bytes, 0);
  let _ = vk_harness::draw_and_read(t, device, out.targets[0], existing, rb);
  assert_target_rgba(t, rb, (8 * w + 8) * 4, false, [180, 120, 60, 255]);

  // Two disjoint partial commits coalesced before latch must upload both rects without losing the first.
  fill_rect(src, w, geom::rect(8, 8, 8, 8), [15, 25, 35, 1]);
  t.assert_true(linux::pwrite_all(fd, src, 0));
  commit_buffer(t, peer, surface, buf, geom::rect(8, 8, 8, 8), false);
  live::pump(t, srv, rx, tx, state);

  fill_rect(src, w, geom::rect(40, 40, 8, 8), [200, 150, 100, 1]);
  t.assert_true(linux::pwrite_all(fd, src, 0));
  commit_buffer(t, peer, surface, buf, geom::rect(40, 40, 8, 8), false);
  pump_standalone(t, loop_ctx, srv, rx, tx, state);
  let _ = live::drain(peer);
  t.assert_eq(2, out.serial);

  let _ = vk_harness::draw_and_read(t, device, out.targets[1], existing, rb);
  assert_target_rgba(t, rb, 0, false, [180, 120, 60, 255]);
  assert_target_rgba(t, rb, (10 * w + 10) * 4, false, [35, 25, 15, 255]);
  assert_target_rgba(t, rb, (42 * w + 42) * 4, false, [100, 150, 200, 255]);

  live::close_fd(peer);
  pump_standalone(t, loop_ctx, srv, rx, tx, state);
}

fn test_standalone_dma_replay_patch_and_readback(t: goosetest::Test&) {
  var device = render::Device {};
  t.assert_true(render::open_standalone_device(device, true));
  defer render::close_device(device);

  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  live::init_server(t, srv, true);
  defer live::teardown_server(srv, rx, tx, state);

  var out = render::StandaloneOutput {};
  t.assert_true(render::open_standalone_output(device, out, state, 64, 64));
  defer render::close_standalone_output(device, out, srv.epfd, state);

  var rt = runtime::Loop {};
  rt.link.repaint.restricted = true;
  var loop_ctx = StandaloneLoop {};
  loop_ctx.device .= device;
  loop_ctx.out .= out;
  loop_ctx.rt .= rt;

  verify_dma_frames(t, loop_ctx, srv, rx, tx, state);
  t.assert_eq(0, state.shm.live_fds);
  t.assert_eq(0, state.shm.total_copy_bytes);
}

fn test_standalone_single_queue_fallback_readback(t: goosetest::Test&) {
  var device = render::Device {};
  t.assert_true(render::open_standalone_device(device, false));
  defer render::close_device(device);
  t.assert_eq(0, device.dma);

  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  live::init_server(t, srv, true);
  defer live::teardown_server(srv, rx, tx, state);

  var out = render::StandaloneOutput {};
  t.assert_true(render::open_standalone_output(device, out, state, 64, 64));
  defer render::close_standalone_output(device, out, srv.epfd, state);

  var rt = runtime::Loop {};
  rt.link.repaint.restricted = true;
  var loop_ctx = StandaloneLoop {};
  loop_ctx.device .= device;
  loop_ctx.out .= out;
  loop_ctx.rt .= rt;

  verify_fallback_frames(t, loop_ctx, srv, rx, tx, state);
  t.assert_eq(0, state.shm.live_fds);
  t.assert_eq(0, state.shm.total_copy_bytes);
}

// Verifies idempotent double-close, reopen, surviving direct-image detachment, and overlap fault recovery.
fn test_standalone_reopen_and_overlap_fault(t: goosetest::Test&) {
  var device = render::Device {};
  t.assert_true(render::open_standalone_device(device, true));
  defer render::close_device(device);

  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  live::init_server(t, srv, true);
  defer live::teardown_server(srv, rx, tx, state);

  var out = render::StandaloneOutput {};
  t.assert_true(render::open_standalone_output(device, out, state, 64, 64));
  render::close_standalone_output(device, out, srv.epfd, state);
  // Second close must be a safe no-op and leave `out` ready for reopen.
  render::close_standalone_output(device, out, srv.epfd, state);
  t.assert_true(render::open_standalone_output(device, out, state, 64, 64));
  defer render::close_standalone_output(device, out, srv.epfd, state);

  if device.dma != 0 {
    let changed, tex_ok = render::ensure_standalone_texture(device, out, 64, 64, core::ShmFormat.Argb8888);
    t.assert_true(changed && tex_ok);
    var frame = render::StandaloneFrame {
      src_buf: out.direct[0].buffer,
      direct_slot: 0,
      img_format: core::ShmFormat.Argb8888,
      idx: 0,
      full_bytes: 64 * 64 * 4,
      covers_target: true,
      ..
    };
    frame.snapshot.bounds = geom::rect(0, 0, 64, 64);
    var outcome = render::SubmitOutcome {};
    // Accept the DMA submission on device.dma, then inject failure on device.queue.
    let ok = render::submit_standalone_overlap(device, out, frame, false, false, outcome) {
      q,
      desc => if q == device.dma { vk::submit_ex(q, desc) } else { -1 as i32 }
    };
    t.assert_false(ok);
  }
}
