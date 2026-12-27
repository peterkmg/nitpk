// Exercise the committed frame with a delayed client-side resize and a style reload.
namespace decoration_render_test;

import slice_pool;

import goosetest;
import src.backend.offscreen;
import src.proto.decoration;
import src.proto.wayland;
import src.render.renderer;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.harness.decoration;
import tests.common.harness.harness;
import tests.common.proto.decoration_client;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;
import tests.vulkan.stack_test;

fn test_frame_damage_and_delayed_resize(t: goosetest::Test&) {
  for scale in [120, 150, 180] { check_frame(t, scale as i32); }
}

fn check_frame(t: goosetest::Test&, scale: i32) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  state.frame_style = wayland::FrameStyle { title: 32, border: 4, rgb: 0x203040 };
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  let ids, decoration = map_framed(t, srv, rx, tx, state, s);

  var device = render::Device {};
  t.assert_true(device.open_render_device(false));
  defer device.close_device();
  var out = render::Renderer {};
  t.assert_true(backend::open_offscreen(device, out, state, 1280, 960));
  defer device.close_renderer(out, -1, state);
  wayland::set_output_scale(srv, tx, state, scale as u32);
  var display = stack_test::Display {};
  display.device .= device;
  display.out .= out;
  display.srv .= srv;
  display.tx .= tx;
  display.state .= state;

  var actual: u8[>..] = [];
  actual.resize(1280 * 960 * 4, 0);
  stack_test::compare_redraw(t, display, actual, 640 * 480 * 4);
  t.assert_eq(648 * scale / 120, out.last.frame.outer.width);
  t.assert_eq(516 * scale / 120, out.last.frame.outer.height);
  t.assert_eq(1, state.frame_rebuilds);

  let title = verify_frame(t, display, actual, scale);
  let top = state.surfaces.items[0].window.toplevel;
  check_caption(t, display, actual, title, scale);
  t.assert_true(wayland::configure_toplevel_size(srv, tx, state, top, 750, 550));
  decor_req::req_toplevel_decoration_v1_set_mode(s.req, decoration, 1);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(1, s.decoration_modes[1]);
  let xdg_id = s.xdg_configures[0].xdg_id;
  let serial, ok = s.latest_configure_serial(xdg_id);
  t.assert_true(ok);
  xdg_req::req_surface_ack_configure(s.req, xdg_id, serial);
  t.assert_true(harness::sync(srv, rx, tx, state, s));

  change_border(t, display, actual, title);

  let resized = harness::sized_buffer(t, srv, s, 750, 550);
  wl_req::req_surface_attach(s.req, ids.wl_id, resized, 0, 0);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  stack_test::compare_redraw(t, display, actual, 750 * 550 * 4);
  t.assert_eq(3, state.frame_rebuilds);
  t.assert_eq(0, state.caption_bytes);
  t.assert_eq(0, out.layers.len);
  t.assert_eq(0, actual[title]);
  t.assert_eq(0, out.last.frame.outer.width);
  t.assert_eq((750 * scale + 119) / 120, out.last.bounds.width);
  t.assert_eq((550 * scale + 119) / 120, out.last.bounds.height);
  t.assert_false(wayland::hit_test(srv, state, 60, 20).target.is_set());
  t.assert_false(wayland::hit_test(srv, state, 35, 60).target.is_set());
}

fn map_framed(
  t: goosetest::Test&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  s: harness::Session&,
) -> harness::SurfaceIds, u32 {
  let ids = s.create_toplevel();
  let decoration = s.decorate(ids.role_id, 1);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(2, s.decoration_modes[0]);
  xdg_req::req_surface_ack_configure(s.req, ids.xdg_id, s.xdg_configures[0].serial);
  let buffer = harness::sized_buffer(t, srv, s, 640, 480);
  wl_req::req_surface_attach(s.req, ids.wl_id, buffer, 0, 0);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  let top = state.surfaces.items[0].window.toplevel;
  t.assert_true(wayland::move_window(srv, tx, state, top, 40, 40));

  return ids, decoration;
}

fn verify_frame(t: goosetest::Test&, display: stack_test::Display&, actual: const u8[:], scale: i32) -> i32 {
  let srv = display.srv;
  let state = display.state;
  guard srv && state else {
    t.assert_true(false);
    return 0;
  }
  let title = 4 * (1280 * (20 * scale / 120) + 60 * scale / 120);
  t.assert_ne(0, actual[title]);
  t.assert_true(wayland::hit_test(srv, state, 60, 20).frame);
  t.assert_false(wayland::hit_test(srv, state, 35, 60).frame);

  return title;
}

fn change_border(t: goosetest::Test&, display: stack_test::Display&, actual: u8[>..]&, title: i32) {
  let srv = display.srv;
  let tx = display.tx;
  let state = display.state;
  guard srv && tx && state else {
    t.assert_true(false);
    return;
  }

  let rev = state.desktop.revision;
  let updated = wayland::FrameStyle { title: 32, border: 8, rgb: 0x203040 };
  wayland::set_frame_style(srv, tx, state, updated);
  wayland::set_frame_style(srv, tx, state, updated);
  t.assert_eq(rev + 1, state.desktop.revision);
  t.assert_eq(2, state.frame_rebuilds);
  t.assert_true(wayland::hit_test(srv, state, 35, 60).frame);
  stack_test::compare_redraw(t, display, actual, 0);
  t.assert_eq(255, actual[title + 1]);
}

// Replacing a strip leaves the client texture intact. Every second draw forces a full redraw.
fn check_caption(t: goosetest::Test&, display: stack_test::Display&, actual: u8[>..]&, title: i32, scale: i32) {
  let state = display.state;
  let out = display.out;
  guard state && out else {
    t.assert_true(false);
    return;
  }

  let top = state.surfaces.items[0].window.toplevel;
  let width = 64 * scale / 120;
  let height = 24 * scale / 120;
  var bytes: u8[>..] = [];
  bytes.resize((width as i64) * height * 4, 255);
  t.assert_true(state.set_caption(top, width, height, bytes));
  t.assert_eq(bytes.len, state.caption_bytes);
  stack_test::compare_redraw(t, display, actual, bytes.len);
  t.assert_eq(255, actual[title]);

  let view = out.layers[0].caption.texture.view;
  let revision = state.desktop.revision;
  t.assert_false(state.set_caption(top, width, height, bytes[1..]));
  t.assert_eq(revision, state.desktop.revision);

  for i in bytes.len / 4 { bytes[4 * i] = 0; }
  t.assert_true(state.set_caption(top, width, height, bytes));
  stack_test::compare_redraw(t, display, actual, bytes.len);
  t.assert_eq(view, out.layers[0].caption.texture.view);
  t.assert_eq(0, actual[title + 2]);
  t.assert_eq(255, actual[title + 1]);

  t.assert_true(state.set_caption(top, 0, 0, []));
  stack_test::compare_redraw(t, display, actual, 0);
  t.assert_eq(0, out.layers.len);
  t.assert_eq(0, state.caption_bytes);

  t.assert_true(state.set_caption(top, width, height, bytes));
  stack_test::compare_redraw(t, display, actual, bytes.len);
  t.assert_eq(bytes.len, state.caption_bytes);
}
