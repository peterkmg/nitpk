// Desktop transactions through two independent xdg clients.
namespace desktop_test;

import slice_pool;

import goosetest;
import src.core.dispatch;
import src.core.state;
import src.wire.server;
import tests.common.harness.harness;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

fn check_commands<C>(
  t: C&, srv: wire::Server&, tx: slice_pool<u8>&, state: core::State&, a: harness::Session&, role_id: u32,
) {
  let back = state.surfaces[state.desktop.bottom.slot].window.toplevel;
  let front = state.surfaces[state.desktop.top.slot].window.toplevel;
  let hit = core::hit_test(srv, state, 0, 0);
  t.assert_true(core::same_handle(hit.target, front));
  t.assert_true(core::same_handle(front, state.desktop.focus));
  let raise = core::Command {
    revision: hit.revision,
    target: back,
    action: core::Action.Raise,
    ..
  };
  t.assert_true(core::apply_command(srv, tx, state, raise));
  t.assert_false(core::apply_command(srv, tx, state, raise));
  t.assert_eq(hit.revision + 1, state.desktop.revision);
  t.assert_true(core::same_handle(back, state.desktop.focus));
  t.assert_true(core::same_handle(back, core::hit_test(srv, state, 0, 0).target));

  // focus alone does not restack
  t.assert_true(core::apply_command(srv, tx, state, core::Command {
    revision: state.desktop.revision,
    target: front,
    action: core::Action.Focus,
    ..
  }));
  t.assert_true(core::same_handle(front, state.desktop.focus));
  t.assert_true(core::same_handle(back, core::hit_test(srv, state, 0, 0).target));
  t.assert_true(core::apply_command(srv, tx, state, core::Command {
    revision: state.desktop.revision,
    target: back,
    action: core::Action.Close,
    ..
  }));
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_eq(1, a.toplevel_closes.len);
  t.assert_eq(role_id, a.toplevel_closes[0]);
  t.assert_false(core::same_handle(state.desktop.bottom, state.desktop.top));
}

fn test_commands_and_owned_metadata(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  var a = harness::Session {};
  var b = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, a);
  defer core::disconnect_client(srv, rx, tx, state, a.slot);
  harness::open_session(t, srv, rx, tx, state, b);
  defer core::disconnect_client(srv, rx, tx, state, b.slot);

  let first = harness::map_toplevel(t, srv, rx, tx, state, a);
  let second = harness::map_toplevel(t, srv, rx, tx, state, b);
  let back = state.surfaces[state.desktop.bottom.slot].window.toplevel;
  let front = state.surfaces[state.desktop.top.slot].window.toplevel;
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
  t.assert_true(state.toplevels[front.slot].title[..] == title[..255]);
  t.assert_true(state.toplevels[front.slot].app_id[..] == "org.example.Marker");
  wl_req::req_surface_attach(b.req, second.wl_id, 0, 0, 0);
  wl_req::req_surface_commit(b.req, second.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, b));
  t.assert_eq(0, state.toplevels[front.slot].title.len);
  t.assert_eq(0, state.toplevels[front.slot].app_id.len);
  t.assert_true(core::same_handle(state.desktop.bottom, state.desktop.top));
  t.assert_true(core::same_handle(back, state.desktop.focus));
  t.assert_false(core::apply_command(srv, tx, state, core::Command {
    revision: state.desktop.revision,
    target: front,
    action: core::Action.Raise,
    ..
  }));
}
