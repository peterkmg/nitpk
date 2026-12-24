// Offscreen Vulkan pixel, damage, hit-test, and in-flight pin tests for subsurface trees.
namespace vk_subsurface_test;

import slice_pool;

import goosetest;
import native.linux;
import native.vulkan;
import src.backend.offscreen;
import src.geom.geom;
import src.platform.os;
import src.proto.wayland;
import src.reactor.event_loop;
import src.render.renderer;
import src.scene.damage;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.harness.harness;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;
import tests.common.vulkan;

namespace vk = vulkan;

const WIDTH: i32 = 160;
const HEIGHT: i32 = 120;

// Specification for a solid-color SHM test buffer.
struct BufSpec {
  width: i32,
  height: i32,
  red: u8,
  hole: bool = false,
}

// Grouped offscreen Vulkan display references.
struct Display {
  device: render::Device&? = null,
  out: render::Renderer&? = null,
  srv: server::Server&? = null,
  tx: slice_pool<u8>&? = null,
  state: wayland::State&? = null,
}

// Handles and wire IDs for the four-layer subsurface scene (`below`, `root`, `above`, `grand`).
struct TreeIds {
  root_wl: u32 = 0,
  sub_below: u32 = 0,
  above_wl: u32 = 0,
  sub_grand: u32 = 0,
  root_h: ds::Handle = ds::Handle {},
  below_h: ds::Handle = ds::Handle {},
  above_h: ds::Handle = ds::Handle {},
  grand_h: ds::Handle = ds::Handle {},
}

// Creates a solid-color SHM buffer (optionally with a transparent center hole for ARGB8888).
fn make_color_buffer<C>(t: C&, srv: server::Server&, s: harness::Session&, spec: BufSpec) -> u32, i32 {
  let bytes = spec.width * spec.height * 4;
  let fd, _ = os_fd::make_backing_file(t, bytes, false);
  var raw: u8[>..] = [];
  raw.resize(bytes, 0);
  for y in spec.height {
    for x in spec.width {
      if spec.hole && x >= 12 && x < 28 && y >= 12 && y < 28 { continue; }
      let pos = (y * spec.width + x) * 4;
      raw[pos + 2] = spec.red;
      raw[pos + 3] = 255;
    }
  }
  t.assert_true(platform::pwrite_all(fd, raw, 0));
  let pool = harness::stage_shm_pool(t, srv, s, fd, bytes);
  let buf = s.alloc_id();
  s.track(buf, harness::TrackKind.Buffer);
  let fmt = if spec.hole { wl::SHM_FORMAT_ARGB8888 } else { wl::SHM_FORMAT_XRGB8888 };
  wl_req::req_shm_pool_create_buffer(s.req, pool, buf, 0, spec.width, spec.height, spec.width * 4, fmt);
  return buf, fd;
}

// Renders incrementally on target 0 and full-redraw on target 1, asserting byte-for-byte equality.
fn render_and_verify<C>(t: C&, display: Display&, actual: u8[>..]&) {
  let device = display.device;
  let out = display.out;
  let srv = display.srv;
  let tx = display.tx;
  let state = display.state;
  guard device && out && srv && tx && state else {
    t.assert_true(false);
    return;
  }
  var rt = reactor::Loop {};
  var full: u8[>..] = [];
  full.resize(actual.len, 0);
  let existing = vk_harness::Control.Existing;
  for i in 2 {
    if i == 1 {
      out.targets[i].history.reset_history(0);
      out.redraw = true;
    }
    let ok = device.service_frame(out, srv, tx, state, rt) {
      serial => render::Acquisition { index: i, .. }
    };
    t.assert_true(ok);
    if out.submitted {
      t.assert_eq(vk::SUCCESS, vk::wait_fence(device.handle, out.rendered, vk::WAIT_FOREVER));
      t.assert_true(device.retire_frame(out, -1, state, rt));
    }
    if i == 0 {
      vk_harness::draw_and_read(t, device, out.targets[i], existing, actual);
    } else {
      vk_harness::draw_and_read(t, device, out.targets[i], existing, full);
    }
  }
  t.assert_true(actual[..] == full[..]);
}

// Reads the red channel (byte 0 in readback RGBA) at `(x, y)`.
fn pixel_r(pixels: const u8[:], x: i32, y: i32) -> u8 {
  pixels[4 * (y * WIDTH + x)]
}

// Attaches a subsurface onto `parent`, sets `(x, y)`, attaches `buf`, and optionally commits it.
fn attach_sub(
  s: harness::Session&,
  subcomp: u32,
  parent: u32,
  buf: u32,
  x: i32,
  y: i32,
) -> u32, u32 {
  let surf = s.create_surface();
  let sub = s.alloc_id();
  wl_req::req_subcompositor_get_subsurface(s.req, subcomp, sub, surf, parent);
  wl_req::req_subsurface_set_position(s.req, sub, x, y);
  wl_req::req_surface_attach(s.req, surf, buf, 0, 0);
  return surf, sub;
}

// Builds the four-surface tree (`below` < `root` < `above` < `grand`) and positions root at `(40, 20)`.
fn build_tree<C>(
  t: C&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  s: harness::Session&,
) -> TreeIds {
  let subcomp = s.alloc_id();
  wl_req::req_registry_bind(s.req, s.registry, wayland::GLOBAL_SUBCOMPOSITOR, wl::SUBCOMPOSITOR_INTERFACE, 1, subcomp);
  let b_root, fd0 = make_color_buffer(t, srv, s, BufSpec { width: 60, height: 60, red: 40, hole: true });
  defer platform::close_fd(fd0);
  let b_below, fd1 = make_color_buffer(t, srv, s, BufSpec { width: 40, height: 40, red: 80 });
  defer platform::close_fd(fd1);
  let b_above, fd2 = make_color_buffer(t, srv, s, BufSpec { width: 30, height: 30, red: 120 });
  defer platform::close_fd(fd2);
  let b_grand, fd3 = make_color_buffer(t, srv, s, BufSpec { width: 12, height: 12, red: 200 });
  defer platform::close_fd(fd3);

  let root, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, s);
  xdg_req::req_surface_ack_configure(s.req, root.xdg_id, serial);
  let reg = s.alloc_id();
  wl_req::req_compositor_create_region(s.req, s.compositor, reg);
  wl_req::req_region_add(s.req, reg, 0, 0, 60, 60);
  wl_req::req_region_subtract(s.req, reg, 12, 12, 16, 16);
  wl_req::req_surface_set_input_region(s.req, root.wl_id, reg);
  wl_req::req_region_destroy(s.req, reg);
  wl_req::req_surface_attach(s.req, root.wl_id, b_root, 0, 0);

  let below, sub_below = s.attach_sub(subcomp, root.wl_id, b_below, -10, 0);
  wl_req::req_subsurface_place_below(s.req, sub_below, root.wl_id);
  wl_req::req_surface_commit(s.req, below);
  let above, _ = s.attach_sub(subcomp, root.wl_id, b_above, 30, 20);
  let grand, sub_grand = s.attach_sub(subcomp, above, b_grand, 5, 5);
  wl_req::req_surface_commit(s.req, grand);
  wl_req::req_surface_commit(s.req, above);
  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  let ids = TreeIds {
    root_wl: root.wl_id,
    sub_below: sub_below,
    above_wl: above,
    sub_grand: sub_grand,
    root_h: harness::resolve_surface(t, srv, state, s.slot, root.wl_id),
    below_h: harness::resolve_surface(t, srv, state, s.slot, below),
    above_h: harness::resolve_surface(t, srv, state, s.slot, above),
    grand_h: harness::resolve_surface(t, srv, state, s.slot, grand),
  };
  // combined default geometry has x=-10 (from `below`), so moving window geometry to (30, 20)
  // places `below` at (30, 20) and `root` at (40, 20)
  t.assert_true(wayland::move_window(srv, tx, state, state.surfaces.items[ids.root_h.slot].window.toplevel, 30, 20));
  return ids;
}

fn test_subsurface_pixels_and_hit_oracle(t: goosetest::Test&) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;

  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);
  let ids = build_tree(t, srv, rx, tx, state, s);

  var device = render::Device {};
  t.assert_true(device.open_render_device(false));
  defer device.close_device();
  var out = render::Renderer {};
  t.assert_true(backend::open_offscreen(device, out, state, WIDTH as u32, HEIGHT as u32));
  defer device.close_renderer(out, -1, state);
  var display = Display {};
  display.device .= device;
  display.out .= out;
  display.srv .= srv;
  display.tx .= tx;
  display.state .= state;
  var actual: u8[>..] = [];
  actual.resize(WIDTH * HEIGHT * 4, 0);

  render_and_verify(t, display, actual);
  t.assert_eq(4, out.painted().len);

  t.assert_eq(80, pixel_r(actual, 35, 35));
  t.assert_true(ids.below_h.same_handle(wayland::hit_test(srv, state, 35, 35).surface));
  t.assert_eq(80, pixel_r(actual, 55, 35));
  t.assert_true(ids.below_h.same_handle(wayland::hit_test(srv, state, 55, 35).surface));
  t.assert_eq(40, pixel_r(actual, 45, 25));
  t.assert_true(ids.root_h.same_handle(wayland::hit_test(srv, state, 45, 25).surface));
  t.assert_eq(120, pixel_r(actual, 72, 42));
  t.assert_true(ids.above_h.same_handle(wayland::hit_test(srv, state, 72, 42).surface));
  t.assert_eq(200, pixel_r(actual, 80, 50));
  t.assert_true(ids.grand_h.same_handle(wayland::hit_test(srv, state, 80, 50).surface));

  // raise below above root and shift grand inside above; verify incremental repair and hit-test match
  wl_req::req_subsurface_place_above(s.req, ids.sub_below, ids.root_wl);
  wl_req::req_subsurface_set_position(s.req, ids.sub_grand, 14, 14);
  wl_req::req_surface_commit(s.req, ids.above_wl);
  wl_req::req_surface_commit(s.req, ids.root_wl);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  render_and_verify(t, display, actual);
  t.assert_eq(80, pixel_r(actual, 45, 25));
  t.assert_true(ids.below_h.same_handle(wayland::hit_test(srv, state, 45, 25).surface));
  t.assert_eq(120, pixel_r(actual, 80, 50));
  t.assert_true(ids.above_h.same_handle(wayland::hit_test(srv, state, 80, 50).surface));
  t.assert_eq(200, pixel_r(actual, 90, 60));
  t.assert_true(ids.grand_h.same_handle(wayland::hit_test(srv, state, 90, 60).surface));
}

// Maps a toplevel + single synchronized 8x8 subsurface with a frame callback and returns `(root_h, child_h, cb_id)`.
fn map_root_with_child<C>(
  t: C&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  s: harness::Session&,
) -> ds::Handle, ds::Handle, u32 {
  let root = harness::map_toplevel(t, srv, rx, tx, state, s);
  let subcomp = s.alloc_id();
  wl_req::req_registry_bind(s.req, s.registry, wayland::GLOBAL_SUBCOMPOSITOR, wl::SUBCOMPOSITOR_INTERFACE, 1, subcomp);
  let buf, fd = make_color_buffer(t, srv, s, BufSpec { width: 8, height: 8, red: 150 });
  defer platform::close_fd(fd);
  let child = s.create_surface();
  let sub = s.alloc_id();
  wl_req::req_subcompositor_get_subsurface(s.req, subcomp, sub, child, root.wl_id);
  wl_req::req_surface_attach(s.req, child, buf, 0, 0);
  let cb = s.commit_frame(child);
  wl_req::req_surface_commit(s.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  return harness::resolve_surface(t, srv, state, s.slot, root.wl_id),
  harness::resolve_surface(t, srv, state, s.slot, child),
  cb;
}

// Verifies GPU-pinned subsurface images survive parent destruction, block stale credit, and credit live children.
fn latch_ready(srv: server::Server&, out: render::Renderer&, state: wayland::State&, frame: render::Frame&) -> bool {
  return match render::latch_frame(srv, out, state, frame) {
    Ready => true,
    _ => false,
  };
}

fn test_subsurface_inflight_loss_and_reuse(t: goosetest::Test&) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  var device = render::Device {};
  t.assert_true(device.open_render_device(true));
  defer device.close_device();
  var out = render::Renderer {};
  t.assert_true(backend::open_offscreen(device, out, state, 32, 32));
  defer device.close_renderer(out, -1, state);

  var a = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, a);
  let _, child_h, _ = map_root_with_child(t, srv, rx, tx, state, a);

  var frame = render::Frame { idx: 0, .. };
  t.assert_true(srv.latch_ready(out, state, frame));
  t.assert_true(device.prepare_frame(out, state, frame));
  t.assert_true(device.submit_frame(out, state, frame, -1));
  t.assert_eq(2, out.painted().len);
  let child_img = out.painted()[1].image;
  t.assert_eq(2, state.shm_images.items[child_img.slot].ref_count);

  // disconnect client A while GPU frame is in flight; pinned child image stays alive at ref_count=1
  wayland::disconnect_client(srv, rx, tx, state, a.slot);
  t.assert_eq(1, state.shm_images.items[child_img.slot].ref_count);

  // connect client B reusing A's surface slots, then retire A's GPU frame
  var b = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, b);
  defer wayland::disconnect_client(srv, rx, tx, state, b.slot);
  let b_root_h, b_child_h, cb_b = map_root_with_child(t, srv, rx, tx, state, b);
  t.assert_true(b_root_h.slot == child_h.slot || b_child_h.slot == child_h.slot);
  t.assert_true(state.surfaces.items[child_h.slot].gen != child_h.gen);

  var rt = reactor::Loop {};
  rt.repaint.restricted = true;
  t.assert_eq(vk::SUCCESS, vk::wait_fence(device.handle, out.rendered, vk::WAIT_FOREVER));
  t.assert_true(device.retire_frame(out, -1, state, rt));
  t.assert_false(state.shm_images.is_live(child_img));
  t.assert_eq(0, state.surfaces.items[b_root_h.slot].painted);
  t.assert_eq(0, state.surfaces.items[b_child_h.slot].painted);
  t.assert_eq(0, wayland::deliver_repaint_batches(srv, tx, state, 10, rt.repaint));

  // positive check: rendering B's surviving subsurface grants painted credit and delivers its callback
  var frame2 = render::Frame { idx: 1, .. };
  t.assert_true(srv.latch_ready(out, state, frame2));
  t.assert_true(device.prepare_frame(out, state, frame2));
  t.assert_true(device.submit_frame(out, state, frame2, -1));
  t.assert_eq(vk::SUCCESS, vk::wait_fence(device.handle, out.rendered, vk::WAIT_FOREVER));
  t.assert_true(device.retire_frame(out, -1, state, rt));
  t.assert_eq(1, state.surfaces.items[b_child_h.slot].painted);
  t.assert_eq(1, wayland::deliver_repaint_batches(srv, tx, state, 20, rt.repaint));
  t.assert_true(harness::drain_outbound(srv, tx, b));
  t.assert_true(b.has_done_callback(cb_b));
}
