// Negotiated frame state belongs to the acknowledged commit, never to the last request.
namespace decoration_test;

import slice_pool;

import goosetest;
import src.proto.decoration;
import src.proto.wayland;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.harness.decoration;
import tests.common.harness.harness;
import tests.common.harness.interactive;
import tests.common.proto.decoration_client;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

fn test_decoration_errors(t: goosetest::Test&) {
  for i in 5 {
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

    let ids = if i == 4 { harness::map_toplevel(t, srv, rx, tx, state, s) } else { s.create_toplevel() };
    let id = s.decorate(ids.role_id, 1);
    match i {
      0 => {
        let buffer = harness::sized_buffer(t, srv, s, 4, 4);
        wl_req::req_surface_attach(s.req, ids.wl_id, buffer, 0, 0);
      },
      1 => { let _ = s.decorate(ids.role_id, 1); },
      2 => { xdg_req::req_toplevel_destroy(s.req, ids.role_id); },
      3 => { decor_req::req_toplevel_decoration_v1_set_mode(s.req, id, 42); },
      _ => {},
    }
    t.assert_true(harness::flush(srv, rx, tx, state, s));
    harness::assert_error(t, srv, s, id, (i % 4) as u32);
    harness::close_session(t, srv, rx, tx, state, s);
  }
}

fn test_late_decoration_and_replacement(t: goosetest::Test&) {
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

  let ids = harness::map_toplevel(t, srv, rx, tx, state, s);
  let id = s.decorate(ids.role_id, 2);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(1, s.decoration_modes.len);
  t.assert_eq(2, s.decoration_modes[0]);
  let serial, ok = s.latest_configure_serial(ids.xdg_id);
  t.assert_true(ok);
  xdg_req::req_surface_ack_configure(s.req, ids.xdg_id, serial);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_false(wayland::hit_test(srv, state, 1, -8).frame);

  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_true(wayland::hit_test(srv, state, 1, -8).frame);
  t.assert_eq(1, state.frame_rebuilds);

  decor_req::req_toplevel_decoration_v1_destroy(s.req, id);
  let replacement = s.decorate(ids.role_id, 2);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(1, state.frame_rebuilds);

  decor_req::req_toplevel_decoration_v1_destroy(s.req, replacement);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(2, state.frame_rebuilds);
  t.assert_false(wayland::hit_test(srv, state, 1, -8).frame);
  t.assert_true(wayland::hit_test(srv, state, 1, 1).surface.is_set());
}
