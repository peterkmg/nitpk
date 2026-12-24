// Desktop transactions through two independent xdg clients.
namespace desktop_test;

import slice_pool;

import goosetest;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.harness.harness;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

fn check_commands<C>(
  t: C&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  a: harness::Session&,
  role_id: u32,
) {
  let back = state.surfaces.items[state.desktop.stack.first.slot].window.toplevel;
  let front = state.surfaces.items[state.desktop.stack.last.slot].window.toplevel;
  let hit = wayland::hit_test(srv, state, 0, 0);
  t.assert_true(hit.target.same_handle(front));
  t.assert_true(front.same_handle(state.desktop.focus));
  // compose raise + focus into one desktop commit
  t.assert_true(wayland::raise_window(srv, tx, state, back, false));
  t.assert_true(wayland::set_focus(srv, tx, state, back, false));
  wayland::commit_desktop(srv, tx, state);
  t.assert_eq(hit.revision + 1, state.desktop.revision);
  t.assert_true(back.same_handle(state.desktop.focus));
  t.assert_true(back.same_handle(wayland::hit_test(srv, state, 0, 0).target));

  // focus alone does not restack
  t.assert_true(wayland::set_focus(srv, tx, state, front));
  t.assert_true(front.same_handle(state.desktop.focus));
  t.assert_true(back.same_handle(wayland::hit_test(srv, state, 0, 0).target));
  t.assert_true(wayland::request_close(srv, tx, state, back));
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_eq(1, a.toplevel_closes.len);
  t.assert_eq(role_id, a.toplevel_closes[0]);
  t.assert_false(state.desktop.stack.first.same_handle(state.desktop.stack.last));
}

fn test_commands_and_owned_metadata(t: goosetest::Test&) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  var a = harness::Session {};
  var b = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, a);
  defer wayland::disconnect_client(srv, rx, tx, state, a.slot);
  harness::open_session(t, srv, rx, tx, state, b);
  defer wayland::disconnect_client(srv, rx, tx, state, b.slot);

  let first = harness::map_toplevel(t, srv, rx, tx, state, a);
  let second = harness::map_toplevel(t, srv, rx, tx, state, b);
  let back = state.surfaces.items[state.desktop.stack.first.slot].window.toplevel;
  let front = state.surfaces.items[state.desktop.stack.last.slot].window.toplevel;
  var title: u8[300] = [65; 300];
  title[255] = 0xC3;
  title[256] = 0xA9;
  xdg_req::req_toplevel_set_title(b.req, second.role_id, title);
  xdg_req::req_toplevel_set_app_id(b.req, second.role_id, "org.example.Marker");
  t.assert_true(harness::flush(srv, rx, tx, state, b));

  check_commands(t, srv, tx, state, a, first.role_id);

  // overwrite request storage and verify owned bytes survive
  wl_req::req_surface_commit(b.req, second.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, b));
  t.assert_true(state.toplevels.items[front.slot].title[..] == title[..255]);
  t.assert_true(state.toplevels.items[front.slot].app_id[..] == "org.example.Marker");
  wl_req::req_surface_attach(b.req, second.wl_id, 0, 0, 0);
  wl_req::req_surface_commit(b.req, second.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, b));
  t.assert_eq(0, state.toplevels.items[front.slot].title.len);
  t.assert_eq(0, state.toplevels.items[front.slot].app_id.len);
  t.assert_true(state.desktop.stack.first.same_handle(state.desktop.stack.last));
  t.assert_true(back.same_handle(state.desktop.focus));
  t.assert_false(wayland::raise_window(srv, tx, state, front));
}
