// Frame-owned shader data through replacement, pipeline recreation and disable.
namespace effects_test;

import slice_pool;

import goosetest;
import native.vulkan;
import src.backend.offscreen;
import src.platform.os;
import src.proto.wayland;
import src.reactor.event_loop;
import src.render.renderer;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.harness.harness;
import tests.common.proto.wayland_client;
import tests.common.vulkan;
import tests.vulkan.stack_test;

namespace vk = vulkan;

fn test_effect_stack(t: goosetest::Test&) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  var a = harness::Session {};
  var b = harness::Session {};
  let _, fd_a = stack_test::marked_client(t, srv, rx, tx, state, a);
  defer platform::close_fd(fd_a);
  defer wayland::disconnect_client(srv, rx, tx, state, a.slot);
  let ids, fd_b = stack_test::marked_client(t, srv, rx, tx, state, b);
  defer platform::close_fd(fd_b);
  defer wayland::disconnect_client(srv, rx, tx, state, b.slot);

  var device = render::Device {};
  t.assert_true(device.open_device_with(0, 0, render::DeviceRequests { effects: true, .. }));
  defer device.close_device();
  var out = render::Renderer {};
  t.assert_true(backend::open_offscreen(device, out, state, stack_test::WIDTH as u32, stack_test::HEIGHT as u32));
  defer if out.active { device.close_renderer(out, -1, state); }
  wayland::set_output_scale(srv, tx, state, 180);
  var actual: u8[>..] = [];
  actual.resize(stack_test::WIDTH * stack_test::HEIGHT * 4, 0);

  let front = state.surfaces.items[state.desktop.stack.last.slot].window.toplevel;
  t.assert_true(wayland::move_window(srv, tx, state, front, 100, 100));

  let pool = harness::stage_shm_pool(t, srv, b, fd_b, stack_test::BYTES);
  var buffers: u32[2] = [0, 0];
  for i in 2 {
    buffers[i] = b.alloc_id();
    b.track(buffers[i], harness::TrackKind.Buffer);
    let w: i32 = if i == 0 { 864 } else { 800 };
    wl_req::req_shm_pool_create_buffer(b.req, pool, buffers[i], 0, w, 664, 3456, wl::SHM_FORMAT_XRGB8888);
  }

  for i in 12 {
    if i < 9 {
      wl_req::req_surface_attach(b.req, ids.wl_id, buffers[i % 2], 0, 0);
      wl_req::req_surface_damage(b.req, ids.wl_id, 0, 0, 864, 664);
      wl_req::req_surface_commit(b.req, ids.wl_id);
      t.assert_true(harness::flush(srv, rx, tx, state, b));
      t.assert_false(b.has_error);
    }

    if i == 5 {
      t.assert_true(device.reconfigure_target_format(out, out.format));
      t.assert_eq(0, out.effects.address);
    }

    let enabled = i > 0 && i != 10;
    submit_effect(t, device, out, srv, state, enabled);
    check_effect_pixels(t, device, out, actual, enabled);
  }

  t.assert_true(device.close_renderer_checked(out, -1, state));
  t.assert_eq(0, out.effects.address);
  t.assert_eq(0, out.effects.staging.buffer);
  t.assert_eq(0, out.effects.pipeline.handle);
}

fn submit_effect<C>(
  t: C&,
  device: render::Device&,
  out: render::Renderer&,
  srv: server::Server&,
  state: wayland::State&,
  enabled: bool,
) {
  // the top window has a black XRGB margin and an opaque red center over a darker red window
  // a subpixel radius must preserve full intensity inside the lower surface
  let styles = [render::Effect { radius: 0.25, .. }, render::Effect { opacity: 0.5, radius: 64.0 }];

  out.redraw = true;
  var frame = render::Frame { idx: 0, .. };
  let ready = match render::latch_frame(srv, out, state, frame) {
    Ready => true,
    _ => false,
  };
  t.assert_true(ready);
  t.assert_true(device.prepare_frame(out, state, frame));

  if enabled {
    t.assert_false(device.stage_effects(out, styles[..1]));
    let invalid = [render::Effect {}, render::Effect { opacity: 1.5, .. }];
    t.assert_false(device.stage_effects(out, invalid));
    t.assert_true(device.stage_effects(out, styles));
    t.assert_ne(0, out.effects.address);
    t.assert_eq(0, out.effects.address % 16);
    t.assert_eq(64, out.effects.staging.capacity);
  } else {
    t.assert_eq(0, out.effects.pipeline.parameters);
  }

  t.assert_true(device.submit_frame(out, state, frame, -1));
  t.assert_false(device.stage_effects(out, styles));

  if out.submitted {
    var rt = reactor::Loop {};
    t.assert_eq(vk::SUCCESS, vk::wait_fence(device.handle, out.rendered, vk::WAIT_FOREVER));
    t.assert_true(device.retire_frame(out, -1, state, rt));
  }
}

fn check_effect_pixels<C>(
  t: C&,
  device: render::Device&,
  out: render::Renderer&,
  actual: u8[>..]&,
  enabled: bool,
) {
  let existing = vk_harness::Control.Existing;
  vk_harness::draw_and_read(t, device, out.targets[0], existing, actual);
  t.assert_eq(11, actual[4 * (10 * stack_test::WIDTH + 10)]);

  let origin = out.painted()[1].bounds;
  let corner = 4 * ((origin.y + 1) * stack_test::WIDTH + origin.x + 1);
  let center = 4 * ((origin.y + 240) * stack_test::WIDTH + origin.x + 240);
  t.assert_eq(if enabled { 11 } else { 0 }, actual[corner]);

  // UNORM implementations can round the two half-intensity contributions independently
  let expected: i32 = if enabled { 55 } else { 99 };
  let red = actual[center] as i32;
  t.assert_true(red >= expected - 1 && red <= expected + 1);
  t.assert_eq(255, actual[center + 3]);
}
