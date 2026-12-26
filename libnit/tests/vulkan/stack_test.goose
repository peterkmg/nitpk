// Two marked clients through the shared renderer and real SHM dispatch.
namespace stack_test;

import slice_pool;

import goosetest;
import native.linux;
import native.vulkan;
import src.backend.offscreen;
import src.geom.geom;
import src.log.level;
import src.platform.os;
import src.proto.viewport;
import src.proto.wayland;
import src.reactor.event_loop;
import src.render.renderer;
import src.scene.damage;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.harness.harness;
import tests.common.os_fd;
import tests.common.proto.viewport_client;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;
import tests.common.vulkan;

namespace vk = vulkan;

const WIDTH: i32 = 1500;
const HEIGHT: i32 = 1200;
const BYTES: i32 = 864 * 664 * 4;

struct Display {
  device: render::Device&? = null,
  out: render::Renderer&? = null,
  srv: server::Server&? = null,
  tx: slice_pool<u8>&? = null,
  state: wayland::State&? = null,
}

// The front client has a transparent margin and a hole inside its grip.
fn marked_client(
  t: goosetest::Test&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  s: harness::Session&,
) -> harness::SurfaceIds, i32 {
  let front = state.desktop.stack.first.is_set();
  harness::open_session(t, srv, rx, tx, state, s);
  let fd, _ = os_fd::make_backing_file(t, BYTES, false);
  var bytes: u8[>..] = [];
  bytes.resize(BYTES, 0);
  for y in 664 {
    for x in 864 {
      if front && (x < 24 || y < 24 || x >= 840 || y >= 640 || (x >= 64 && x < 80 && y >= 64 && y < 80)) {
        continue;
      }
      let pos = (y * 864 + x) * 4;
      bytes[pos + 2] = if front { 99 } else { 11 };
      bytes[pos + 3] = 255;
    }
  }
  t.assert_true(platform::pwrite_all(fd, bytes, 0));
  let pool = harness::stage_shm_pool(t, srv, s, fd, BYTES);
  let buffer = s.alloc_id();
  s.track(buffer, harness::TrackKind.Buffer);
  wl_req::req_shm_pool_create_buffer(s.req, pool, buffer, 0, 864, 664, 3456, wl::SHM_FORMAT_ARGB8888);
  let ids, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, s);
  xdg_req::req_surface_ack_configure(s.req, ids.xdg_id, serial);
  if front {
    // GTK and Qt also set an explicit destination at 1x. Preserve one-texel repairs.
    let manager = s.alloc_id();
    let vp = s.alloc_id();
    wl_req::req_registry_bind(s.req, s.registry, wayland::GLOBAL_VIEWPORTER, view::VIEWPORTER_INTERFACE, 1, manager);
    view_req::req_viewporter_get_viewport(s.req, manager, vp, ids.wl_id);
    view_req::req_viewport_set_destination(s.req, vp, 864, 664);
    xdg_req::req_surface_set_window_geometry(s.req, ids.xdg_id, 32, 32, 800, 600);
    let region = s.alloc_id();
    wl_req::req_compositor_create_region(s.req, s.compositor, region);
    wl_req::req_region_add(s.req, region, 24, 24, 816, 616);
    wl_req::req_region_subtract(s.req, region, 64, 64, 16, 16);
    wl_req::req_surface_set_input_region(s.req, ids.wl_id, region);
    wl_req::req_region_destroy(s.req, region);
  }
  wl_req::req_surface_attach(s.req, ids.wl_id, buffer, 0, 0);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_false(s.has_error);
  return ids, fd;
}

// Repair the same image incrementally, then force discard on a second target.
fn compare_redraw<C>(t: C&, display: Display&, actual: u8[>..]&, expected_upload: i64) {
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
    let previous = out.serial;
    let ok = device.service_frame(out, srv, tx, state, rt) {
      serial => render::Acquisition { index: i, .. }
    };
    t.assert_true(ok);
    t.assert_eq(previous + 1, out.serial);
    t.assert_eq(state.desktop.revision, out.revision);
    t.assert_eq(if i == 0 { expected_upload } else { 0 }, out.upload_bytes);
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

fn check_hits<C>(
  t: C&,
  srv: server::Server&,
  state: wayland::State&,
  out: render::Renderer&,
  actual: const u8[:],
) {
  let back = state.surfaces.items[state.desktop.stack.first.slot].window.toplevel;
  let front = state.surfaces.items[state.desktop.stack.last.slot].window.toplevel;
  let bounds = geom::Rect { x: 102, y: 102, width: 1296, height: 996 };
  t.assert_struct_eq(bounds, out.painted()[1].bounds);
  let points: i32[4] = [90, 94, 110, 140];
  for p, i in points {
    let hit = wayland::hit_test(srv, state, p, p);
    let upper = i == 1 || i == 2;
    t.assert_eq(out.revision, hit.revision);
    t.assert_true(ds::same_handle(if upper { front } else { back }, hit.target));
    t.assert_eq(i == 1, hit.grip);
    t.assert_eq(if upper { p - 68 } else { p }, hit.x);
    let physical = p * 3 / 2;
    t.assert_eq(if upper { 99 } else { 11 }, actual[4 * (physical * WIDTH + physical)]);
  }
}

fn exercise_stack<C>(t: C&, display: Display&, actual: u8[>..]&) {
  let device = display.device;
  let out = display.out;
  let srv = display.srv;
  let tx = display.tx;
  let state = display.state;
  guard device && out && srv && tx && state else {
    t.assert_true(false);
    return;
  }
  let back = state.surfaces.items[state.desktop.stack.first.slot].window.toplevel;
  let front = state.surfaces.items[state.desktop.stack.last.slot].window.toplevel;
  t.assert_true(wayland::move_window(srv, tx, state, front, 100, 100));
  compare_redraw(t, display, actual, 2 * BYTES);
  t.assert_eq(2, out.layers.len);
  check_hits(t, srv, state, out, actual);
  var rt = reactor::Loop {};
  let serial = out.serial;
  t.assert_true(backend::service_offscreen(device, out, srv, tx, state, rt));
  t.assert_eq(serial, out.serial);
  t.assert_true(wayland::move_window(srv, tx, state, front, 200, 100));
  compare_redraw(t, display, actual, 0);
  t.assert_eq(11, actual[4 * (165 * WIDTH + 165)]);
  t.assert_eq(99, actual[4 * (165 * WIDTH + 315)]);
  t.assert_true(front.same_handle(wayland::hit_test(srv, state, 210, 110).target));

  t.assert_true(wayland::raise_window(srv, tx, state, back));
  compare_redraw(t, display, actual, 0);
  t.assert_eq(11, actual[4 * (165 * WIDTH + 315)]);
  t.assert_true(back.same_handle(wayland::hit_test(srv, state, 210, 110).target));
}

fn test_scaled_hits_and_exposure(t: goosetest::Test&) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  var a = harness::Session {};
  var b = harness::Session {};
  let _, fd_a = marked_client(t, srv, rx, tx, state, a);
  defer platform::close_fd(fd_a);
  defer wayland::disconnect_client(srv, rx, tx, state, a.slot);
  let ids, fd_b = marked_client(t, srv, rx, tx, state, b);
  defer platform::close_fd(fd_b);
  defer wayland::disconnect_client(srv, rx, tx, state, b.slot);

  var device = render::Device {};
  t.assert_true(device.open_render_device(false));
  defer device.close_device();
  var out = render::Renderer {};
  t.assert_true(backend::open_offscreen(device, out, state, WIDTH as u32, HEIGHT as u32));
  defer device.close_renderer(out, -1, state);
  wayland::set_output_scale(srv, tx, state, 180);
  var display = Display {};
  display.device .= device;
  display.out .= out;
  display.srv .= srv;
  display.tx .= tx;
  display.state .= state;
  var actual: u8[>..] = [];
  actual.resize(WIDTH * HEIGHT * 4, 0);

  exercise_stack(t, display, actual);

  // rebuilding the pipeline after retirement must rebind both source views
  t.assert_true(device.reconfigure_target_format(out, out.format));
  t.assert_eq(0, out.layers.len);
  out.targets[0].history.reset_history(0);
  out.redraw = true;
  compare_redraw(t, display, actual, 2 * BYTES);
  t.assert_eq(11, actual[4 * (165 * WIDTH + 315)]);

  // B is now underneath A. Change one visible texel beyond A's right edge.
  let mark: u8[4] = [0, 0, 77, 255];
  t.assert_true(platform::pwrite_all(fd_b, mark, (42 * 864 + 732) * 4));
  wl_req::req_surface_attach(b.req, ids.wl_id, b.released_buffers[0], 0, 0);
  wl_req::req_surface_damage(b.req, ids.wl_id, 732, 42, 1, 1);
  wl_req::req_surface_commit(b.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, b));
  compare_redraw(t, display, actual, 4);
  t.assert_eq(77, actual[4 * (165 * WIDTH + 1350)]);
  t.assert_eq(99, actual[4 * (165 * WIDTH + 1353)]);

  xdg_req::req_toplevel_destroy(b.req, ids.role_id);
  t.assert_true(harness::flush(srv, rx, tx, state, b));
  compare_redraw(t, display, actual, 0);
  t.assert_eq(0, out.layers.len);
  t.assert_eq(BYTES as i64, state.shm.total_copy_bytes);
}

// Hold retirement explicitly so the test is independent of fence timing and sync FD support.
fn submit_stack<C>(
  t: C&,
  device: render::Device&,
  out: render::Renderer&,
  state: wayland::State&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
) {
  var frame = render::Frame { idx: (out.serial % 3) as i64, .. };
  let latched = match render::latch_frame(srv, out, state, frame) {
    Ready => true,
    _ => false,
  };
  t.assert_true(latched);
  t.assert_true(device.prepare_frame(out, state, frame));
  t.assert_true(device.submit_frame(out, state, frame, -1));

  t.assert_true(out.submitted);
  t.assert_eq(0, out.pending().len);
  t.assert_eq(2, out.painted().len);
  t.assert_struct_eq(frame.snapshot, out.painted()[1]);
}

fn check_commit_sample<C>(t: C&, out: const render::Renderer&, layer: i64, copied: i64) {
  t.assert_true(out.trace.handoff.active);
  t.assert_eq(out.painted()[layer].surface.slot, out.trace.slot);
  t.assert_eq(out.painted()[layer].surface.gen, out.trace.gen);
  t.assert_eq(out.painted()[layer].commit, out.trace.commit);
  t.assert_eq(copied, out.trace.handoff.commit.copied_bytes);
}

fn check_pending_generation<C>(
  t: C&,
  device: render::Device&,
  out: render::Renderer&,
  state: wayland::State&,
) {
  // a replacement generation must leave the submitted sampler and views intact
  let next_set = render::TargetSet { generation: out.out_gen + 1, count: 3, width: 8, height: 8, format: out.format };
  let sampler = out.pipeline.sampler;
  let view = out.layers[0].texture.view;
  t.assert_false(device.configure_targets(out, state, next_set));
  t.assert_eq(sampler, out.pipeline.sampler);
  t.assert_eq(view, out.layers[0].texture.view);
}

fn test_stalled_peer_and_skipped_commits(t: goosetest::Test&) {
  log::set_frame_trace(true);
  defer log::set_frame_trace(false);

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
  t.assert_true(backend::open_offscreen(device, out, state, 8, 8));
  defer device.close_renderer(out, -1, state);
  var a = harness::Session {};
  var b = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, a);
  harness::open_session(t, srv, rx, tx, state, b);
  defer wayland::disconnect_client(srv, rx, tx, state, b.slot);
  defer wayland::disconnect_client(srv, rx, tx, state, a.slot);
  let _ = harness::map_toplevel(t, srv, rx, tx, state, a);
  let second = harness::map_toplevel(t, srv, rx, tx, state, b);
  var rt = reactor::Loop {};
  rt.repaint.restricted = true;
  let first = b.commit_frame(second.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, b));
  submit_stack(t, device, out, state, srv, tx);
  t.assert_eq(32, out.upload_bytes);
  // the lower surface supplied pixels and the top surface's latest commit only requested a callback
  check_commit_sample(t, out, 0, 16);
  check_pending_generation(t, device, out, state);

  let texture = out.layers[0].texture.image;
  wl_req::req_surface_attach(b.req, second.wl_id, b.released_buffers[0], 0, 0);
  let middle = b.commit_frame(second.wl_id);
  let third = b.commit_frame(second.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, b));
  t.assert_eq(0, wayland::deliver_repaint_batches(srv, tx, state, 1, rt.repaint));
  t.assert_eq(3, state.shm_images.live);

  for i in 2 {
    if i == 1 {
      submit_stack(t, device, out, state, srv, tx);
      t.assert_eq(16, out.upload_bytes);
      check_commit_sample(t, out, 1, 0);
      t.assert_eq(1, out.trace.handoff.replaced);
    }
    t.assert_eq(vk::SUCCESS, vk::wait_fence(device.handle, out.rendered, vk::WAIT_FOREVER));
    t.assert_true(device.retire_frame(out, -1, state, rt));
    t.assert_eq(i + 1, wayland::deliver_repaint_batches(srv, tx, state, 2, rt.repaint));
    t.assert_eq(2, state.shm_images.live);
    t.assert_eq(texture, out.layers[0].texture.image);
  }
  t.assert_true(harness::drain_outbound(srv, tx, b));
  t.assert_eq(3, b.done_callbacks.len);
  t.assert_eq(first, b.done_callbacks[0]);
  t.assert_eq(middle, b.done_callbacks[1]);
  t.assert_eq(third, b.done_callbacks[2]);

  // a repaint with no new commits has no client latency sample
  submit_stack(t, device, out, state, srv, tx);
  t.assert_false(out.trace.handoff.active);
  t.assert_eq(-1, out.trace.slot);
  t.assert_eq(vk::SUCCESS, vk::wait_fence(device.handle, out.rendered, vk::WAIT_FOREVER));
  t.assert_true(device.retire_frame(out, -1, state, rt));
}

fn test_inflight_disconnect_and_reuse(t: goosetest::Test&) {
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
  t.assert_true(backend::open_offscreen(device, out, state, 8, 8));
  defer device.close_renderer(out, -1, state);
  var a = harness::Session {};
  var b = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, a);
  harness::open_session(t, srv, rx, tx, state, b);
  defer wayland::disconnect_client(srv, rx, tx, state, b.slot);
  let first = harness::map_toplevel(t, srv, rx, tx, state, a);
  let _ = harness::map_toplevel(t, srv, rx, tx, state, b);
  let old = state.desktop.stack.first;
  let old_role = state.surfaces.items[old.slot].window.toplevel;
  let _ = a.commit_frame(first.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, a));

  state.frame_style = wayland::FrameStyle { title: 2, border: 1, rgb: 0x203040 };
  state.refresh_frame(state.surfaces.items[old.slot].window, true);
  submit_stack(t, device, out, state, srv, tx);
  t.assert_eq(32, out.upload_bytes);
  let retained = out.painted()[0].image;
  wayland::disconnect_client(srv, rx, tx, state, a.slot);
  t.assert_eq(1, state.shm_images.items[retained.slot].ref_count);
  var c = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, c);
  defer wayland::disconnect_client(srv, rx, tx, state, c.slot);
  let next = harness::map_toplevel(t, srv, rx, tx, state, c);
  let _ = c.commit_frame(next.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, c));
  let replacement = wayland::hit_test(srv, state, 0, 0);
  t.assert_eq(old_role.slot, replacement.target.slot);
  t.assert_ne(old_role.gen, replacement.target.gen);
  t.assert_eq(old.slot, replacement.surface.slot);
  t.assert_ne(old.gen, replacement.surface.gen);
  t.assert_eq(4, out.painted()[0].frame.outer.width);
  t.assert_eq(0, state.surfaces.items[replacement.surface.slot].window.frame.outer.width);
  t.assert_false(wayland::request_close(srv, tx, state, old_role));
  var rt = reactor::Loop {};
  rt.repaint.restricted = true;
  t.assert_eq(vk::SUCCESS, vk::wait_fence(device.handle, out.rendered, vk::WAIT_FOREVER));
  t.assert_true(device.retire_frame(out, -1, state, rt));
  t.assert_false(state.shm_images.is_live(retained));
  t.assert_eq(0, wayland::deliver_repaint_batches(srv, tx, state, 3, rt.repaint));
  submit_stack(t, device, out, state, srv, tx);
  t.assert_eq(16, out.upload_bytes);
  t.assert_eq(vk::SUCCESS, vk::wait_fence(device.handle, out.rendered, vk::WAIT_FOREVER));
  t.assert_true(device.retire_frame(out, -1, state, rt));
  t.assert_eq(1, wayland::deliver_repaint_batches(srv, tx, state, 4, rt.repaint));
  t.assert_eq(32, state.shm.total_copy_bytes);
}
