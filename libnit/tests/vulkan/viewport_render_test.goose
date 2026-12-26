// Verify viewport sampling and output scale against an independent numbered texture and full discard.
namespace viewport_render_test;

import slice_pool;

import goosetest;
import src.backend.offscreen;
import src.platform.os;
import src.proto.viewport;
import src.proto.wayland;
import src.render.renderer;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.harness.harness;
import tests.common.os_fd;
import tests.common.proto.viewport_client;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;
import tests.vulkan.stack_test;

fn numbered_buffer<C>(t: C&, srv: server::Server&, s: harness::Session&, fd: i32) -> u32 {
  var bytes = default<u8[96]>();
  for i in 24 {
    bytes[i * 4 + 2] = (i + 1) as u8;
    bytes[i * 4 + 3] = 255;
  }
  t.assert_true(platform::pwrite_all(fd, bytes, 0));
  let pool = harness::stage_shm_pool(t, srv, s, fd, 96);
  let buffer = s.alloc_id();
  s.track(buffer, harness::TrackKind.Buffer);
  wl_req::req_shm_pool_create_buffer(s.req, pool, buffer, 0, 6, 4, 24, wl::SHM_FORMAT_ARGB8888);
  return buffer;
}

fn crop(s: harness::Session&, id: u32) -> u32 {
  let manager = s.alloc_id();
  let vp = s.alloc_id();
  wl_req::req_registry_bind(s.req, s.registry, wayland::GLOBAL_VIEWPORTER, view::VIEWPORTER_INTERFACE, 1, manager);
  view_req::req_viewporter_get_viewport(s.req, manager, vp, id);
  view_req::req_viewport_set_source(s.req, vp, 256, 256, 512, 512);
  view_req::req_viewport_set_destination(s.req, vp, 10, 6);
  wl_req::req_surface_set_buffer_transform(s.req, id, 1);
  return vp;
}

fn test_rotated_crop_scale_and_move(t: goosetest::Test&) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  var s = harness::Session {};
  s.compositor_version = 4;
  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  let fd = os_fd::make_memfd(t, 96);
  defer platform::close_fd(fd);
  let buffer = numbered_buffer(t, srv, s, fd);
  let ids, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, s);
  xdg_req::req_surface_ack_configure(s.req, ids.xdg_id, serial);
  let vp = s.crop(ids.wl_id);
  wl_req::req_surface_attach(s.req, ids.wl_id, buffer, 0, 0);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));

  var device = render::Device {};
  t.assert_true(device.open_render_device(false));
  defer device.close_device();
  var out = render::Renderer {};
  t.assert_true(backend::open_offscreen(device, out, state, 32, 24));
  defer device.close_renderer(out, -1, state);
  var display = stack_test::Display {};
  display.device .= device;
  display.out .= out;
  display.srv .= srv;
  display.tx .= tx;
  display.state .= state;

  let top = state.surfaces.items[0].window.toplevel;
  t.assert_true(wayland::configure_toplevel_size(srv, tx, state, top, 12, 8));
  check_old_crop(t, display);
  t.assert_true(harness::drain_outbound(srv, tx, s));

  let ack, ok = s.latest_configure_serial(ids.xdg_id);
  t.assert_true(ok);
  xdg_req::req_surface_ack_configure(s.req, ids.xdg_id, ack);
  view_req::req_viewport_set_destination(s.req, vp, 12, 8);
  view_req::req_viewport_set_source(s.req, vp, 384, 256, 256, 512);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_true(wayland::move_window(srv, tx, state, top, -2, 2));
  check_moved(t, display);
}

fn check_old_crop<C>(t: C&, display: stack_test::Display&) {
  let srv = display.srv;
  let tx = display.tx;
  let state = display.state;
  let out = display.out;
  guard srv && tx && state && out else {
    t.assert_true(false);
    return;
  }

  var actual: u8[>..] = [];
  actual.resize(32 * 24 * 4, 0);
  for scale, i in [120, 150, 180] {
    wayland::set_output_scale(srv, tx, state, scale as u32);
    stack_test::compare_redraw(t, display, actual, if i == 0 { 96 } else { 0 });
    let w = (10 * scale + 119) / 120;
    let h = (6 * scale + 119) / 120;
    t.assert_eq(w, out.last.bounds.width);
    t.assert_eq(h, out.last.bounds.height);

    // rows after rotation and crop are [14, 8] and [15, 9]
    t.assert_eq(14, actual[0]);
    t.assert_eq(8, actual[4 * (w - 1)]);
    t.assert_eq(15, actual[4 * 32 * (h - 1)]);
    t.assert_eq(9, actual[4 * (32 * (h - 1) + w - 1)]);
    t.assert_eq(0, actual[4 * w]);
    t.assert_true(wayland::hit_test(srv, state, 9, 5).surface.is_set());
    t.assert_false(wayland::hit_test(srv, state, 10, 5).surface.is_set());
  }
}

fn check_moved<C>(t: C&, display: stack_test::Display&) {
  let srv = display.srv;
  let state = display.state;
  let out = display.out;
  guard srv && state && out else {
    t.assert_true(false);
    return;
  }

  var actual: u8[>..] = [];
  actual.resize(32 * 24 * 4, 0);
  stack_test::compare_redraw(t, display, actual, 0);
  t.assert_eq(-3, out.last.bounds.x);
  t.assert_eq(3, out.last.bounds.y);
  t.assert_eq(18, out.last.bounds.width);
  t.assert_eq(12, out.last.bounds.height);
  t.assert_eq(0, actual[0]);
  t.assert_eq(14, actual[4 * 32 * 3]);
  t.assert_eq(9, actual[4 * (32 * 14 + 14)]);
  t.assert_eq(0, actual[4 * (32 * 14 + 15)]);
  let hit = wayland::hit_test(srv, state, 0, 2);
  t.assert_true(hit.surface.is_set());
  t.assert_eq(2, hit.x);
  t.assert_eq(0, hit.y);
}
