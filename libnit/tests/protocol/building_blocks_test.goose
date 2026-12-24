// Tests for orthogonal desktop building blocks, protocol notifications, per-surface configure_seq,
// hidden-window operations, and surface-targeted pointer delivery.
namespace building_blocks_test;

import slice_pool;

import goosetest;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.server.lifecycle;
import src.wayland.desktop;
import src.wayland.dispatch;
import src.wayland.seat.pointer;
import src.wayland.state;
import src.wayland.subsurface.scene;
import src.wayland.xdg.toplevel;
import tests.common.harness.harness;
import tests.common.harness.interactive;
import tests.common.live.peer;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

// Verifies lower_window, place_window_above, place_window_below, and clear_focus preserve popup groups.
fn test_stack_splices_and_clear_focus(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  t.assert_true(wayland::enable_shm(srv, state, pixels));
  defer live::teardown_server(srv, rx, tx, state);

  var a = harness::Session {};
  var b = harness::Session {};
  var c = harness::Session {};
  let seat_a = harness::bind_pointer(t, srv, rx, tx, state, a);
  let _ = harness::bind_pointer(t, srv, rx, tx, state, b);
  let _ = harness::bind_pointer(t, srv, rx, tx, state, c);
  state.seat.active = true;

  let root_a = harness::map_toplevel(t, srv, rx, tx, state, a);
  let surf_a = state.desktop.stack.last;
  let top_a = state.surfaces.items[surf_a.slot].window.toplevel;
  harness::motion(srv, tx, state, 0, 0);
  wayland::pointer_button(srv, tx, state, 2, 272, 1);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  let pop = harness::menu(t, srv, a, root_a.xdg_id, seat_a);
  t.assert_true(harness::map_menu(srv, rx, tx, state, a, pop));
  let surf_pop = state.desktop.stack.last;

  let _ = harness::map_toplevel(t, srv, rx, tx, state, b);
  let surf_b = state.desktop.stack.last;
  let top_b = state.surfaces.items[surf_b.slot].window.toplevel;

  let _ = harness::map_toplevel(t, srv, rx, tx, state, c);
  let surf_c = state.desktop.stack.last;
  let top_c = state.surfaces.items[surf_c.slot].window.toplevel;

  // initial bottom-to-top: [A, pop, B, C]
  // place A(+pop) above B -> [B, A, pop, C]
  t.assert_true(wayland::place_window_above(srv, tx, state, top_a, top_b));
  var order: ds::Handle[>..] = [];
  wayland::collect_paint_order(srv, state, order);
  t.assert_eq(4, order.len);
  t.assert_true(surf_b.same_handle(order[0]));
  t.assert_true(surf_a.same_handle(order[1]));
  t.assert_true(surf_pop.same_handle(order[2]));
  t.assert_true(surf_c.same_handle(order[3]));

  // lower C to bottom -> [C, B, A, pop]
  t.assert_true(wayland::lower_window(srv, tx, state, top_c));
  wayland::collect_paint_order(srv, state, order);
  t.assert_true(surf_c.same_handle(order[0]));
  t.assert_true(surf_b.same_handle(order[1]));
  t.assert_true(surf_a.same_handle(order[2]));
  t.assert_true(surf_pop.same_handle(order[3]));

  // place A(+pop) below B -> [C, A, pop, B]
  t.assert_true(wayland::place_window_below(srv, tx, state, top_a, top_b));
  wayland::collect_paint_order(srv, state, order);
  t.assert_true(surf_c.same_handle(order[0]));
  t.assert_true(surf_a.same_handle(order[1]));
  t.assert_true(surf_pop.same_handle(order[2]));
  t.assert_true(surf_b.same_handle(order[3]));

  // clear_focus clears desktop focus; dismissing the popup grab then clears keyboard surface too
  wayland::clear_focus(srv, tx, state);
  t.assert_false(state.desktop.focus.is_set());
  wayland::seat_dismiss_popup_grab(srv, tx, state);
  t.assert_false(state.seat.keyboard.surface.is_set());
}

// Verifies WindowMenuRequest, MinimizeRequest, TitleChanged, and AppIdChanged reach OnWindow.
fn test_toplevel_request_notifications(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  t.assert_true(wayland::enable_shm(srv, state, pixels));
  defer live::teardown_server(srv, rx, tx, state);

  var a = harness::Session {};
  let seat = harness::bind_pointer(t, srv, rx, tx, state, a);
  let ids = harness::map_toplevel(t, srv, rx, tx, state, a);
  harness::motion(srv, tx, state, 0, 0);
  wayland::pointer_button(srv, tx, state, 2, 272, 1);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  let serial = a.press_serial;
  t.assert_true(serial != 0);

  var menus: i32 = 0;
  var menu_x: i32 = -1;
  var menu_y: i32 = -1;
  var mins: i32 = 0;
  var titles: i32 = 0;
  var apps: i32 = 0;

  fn on_window(s: server::Server&, out_tx: slice_pool<u8>&, st: wayland::State&, ev: wayland::WindowEvent) {
    match ev {
      WindowMenuRequest m => {
        menus += 1;
        menu_x = m.x;
        menu_y = m.y;
      },
      MinimizeRequest _ => { mins += 1; },
      TitleChanged _ => { titles += 1; },
      AppIdChanged _ => { apps += 1; },
      _ => {},
    }
  }

  xdg_req::req_toplevel_set_title(a.req, ids.role_id, "demo");
  xdg_req::req_toplevel_set_app_id(a.req, ids.role_id, "org.nitpk.Demo");
  xdg_req::req_toplevel_show_window_menu(a.req, ids.role_id, seat, serial, 12, 34);
  xdg_req::req_toplevel_show_window_menu(a.req, ids.role_id, seat, serial + 99, 55, 66);
  xdg_req::req_toplevel_set_minimized(a.req, ids.role_id);

  t.assert_true(io::append_bytes(rx, srv.clients[a.slot].recv, a.req, server::RECV_BUF_CAP, server::RECV_BUF_CAP));
  a.req.clear();
  t.assert_false(wayland::drain_requests(srv, rx, tx, state, a.slot, 0, on_window));

  t.assert_eq(1, menus);
  t.assert_eq(12, menu_x);
  t.assert_eq(34, menu_y);
  t.assert_eq(1, mins);
  t.assert_eq(1, titles);
  t.assert_eq(1, apps);
}

// Verifies per-surface configure_seq prevents an unrelated window configure from suppressing this window's configure.
fn test_per_surface_configure_seq_isolation(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  t.assert_true(wayland::enable_shm(srv, state, pixels));
  defer live::teardown_server(srv, rx, tx, state);

  var a = harness::Session {};
  var b = harness::Session {};
  let _ = harness::bind_pointer(t, srv, rx, tx, state, a);
  let _ = harness::bind_pointer(t, srv, rx, tx, state, b);
  let ids_a = harness::map_toplevel(t, srv, rx, tx, state, a);
  let _ = harness::map_toplevel(t, srv, rx, tx, state, b);
  let top_b = state.surfaces.items[state.desktop.stack.last.slot].window.toplevel;
  a.clear_events();
  b.clear_events();

  // inside A's MaximizeRequest, decline A while configuring unrelated window B (bumping global next_serial)
  fn configure_other(s: server::Server&, out_tx: slice_pool<u8>&, st: wayland::State&, ev: wayland::WindowEvent) {
    match ev {
      MaximizeRequest _ => {
        let _ = wayland::configure_toplevel_size(s, out_tx, st, top_b, 320, 240);
      },
      _ => {},
    }
  }

  xdg_req::req_toplevel_set_maximized(a.req, ids_a.role_id);
  t.assert_true(io::append_bytes(rx, srv.clients[a.slot].recv, a.req, server::RECV_BUF_CAP, server::RECV_BUF_CAP));
  a.req.clear();
  t.assert_false(wayland::drain_requests(srv, rx, tx, state, a.slot, 0, configure_other));
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_true(harness::drain_outbound(srv, tx, b));

  // A must still receive its protocol-required configure reply despite B consuming a serial
  t.assert_eq(1, a.toplevel_configures.len);
  t.assert_false(a.toplevel_configures[0].maximized);
  t.assert_eq(1, b.toplevel_configures.len);
}

// Verifies explicit surface targeting survives press, motion under grab, release, reconciliation,
// and hiding without desktop hit-test hijacking.
fn test_surface_motion_button_grab_targeting(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  t.assert_true(wayland::enable_shm(srv, state, pixels));
  defer live::teardown_server(srv, rx, tx, state);

  var a = harness::Session {};
  var b = harness::Session {};
  let _ = harness::bind_pointer(t, srv, rx, tx, state, a);
  let _ = harness::bind_pointer(t, srv, rx, tx, state, b);
  let _ = harness::map_toplevel(t, srv, rx, tx, state, a);
  let surf_a = state.desktop.stack.last;
  let top_a = state.surfaces.items[surf_a.slot].window.toplevel;
  let _ = harness::map_toplevel(t, srv, rx, tx, state, b);
  let surf_b = state.desktop.stack.last;

  // surface-targeted motion enters surf_a even though surf_b covers (0, 0) in desktop space
  wayland::seat_deliver_surface_motion(srv, tx, state, wayland::SurfaceMotion {
    target: surf_a,
    sx256: 256,
    sy256: 512,
    time: 10,
  });
  t.assert_true(surf_a.same_handle(state.seat.pointer.surface));

  // button press must preserve explicit target surf_a instead of snapping to covering surf_b
  let press = wayland::seat_begin_button(srv, tx, state, 11, 272, 1);
  t.assert_true(press.deliver && press.first_press);
  t.assert_true(top_a.same_handle(press.toplevel));
  wayland::seat_deliver_button(srv, tx, state, 11, 272, 1);
  t.assert_true(state.seat.grab_serial != 0);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_true(harness::drain_outbound(srv, tx, b));
  t.assert_true(a.press_serial != 0);
  t.assert_eq(0, b.press_serial);

  // while button is held, motion targeting surf_b keeps implicit grab on surf_a
  wayland::seat_deliver_surface_motion(srv, tx, state, wayland::SurfaceMotion {
    target: surf_b,
    sx256: 512,
    sy256: 768,
    time: 12,
  });
  t.assert_true(surf_a.same_handle(state.seat.pointer.surface));

  // button release reconciles focus to explicit target surf_b and clears grab serial
  let rel = wayland::seat_begin_button(srv, tx, state, 13, 272, 0);
  t.assert_true(rel.deliver && !rel.first_press);
  wayland::seat_deliver_button(srv, tx, state, 13, 272, 0);
  t.assert_eq(0, state.seat.grab_serial);
  t.assert_true(surf_b.same_handle(state.seat.pointer.surface));

  // explicit target survives commit_desktop/sync_focus, and hiding it clears focus cleanly
  wayland::commit_desktop(srv, tx, state);
  t.assert_true(surf_b.same_handle(state.seat.pointer.surface));
  t.assert_true(state.set_surface_visible(surf_b, false));
  wayland::commit_desktop(srv, tx, state);
  t.assert_false(state.seat.pointer.surface.is_set());
}

// Verifies cancel_toplevel_resize preserves move drags, collect_root_paint_order stays scoped to one root,
// and hidden windows still allow move_window and request_close while rejecting set_focus.
fn test_hidden_ops_and_cancel_resize_move_drag(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  t.assert_true(wayland::enable_shm(srv, state, pixels));
  defer live::teardown_server(srv, rx, tx, state);

  var a = harness::Session {};
  var b = harness::Session {};
  let seat_a = harness::bind_pointer(t, srv, rx, tx, state, a);
  let _ = harness::bind_pointer(t, srv, rx, tx, state, b);
  let ids_a = harness::map_toplevel(t, srv, rx, tx, state, a);
  let surf_a = state.desktop.stack.last;
  let top_a = state.surfaces.items[surf_a.slot].window.toplevel;
  let _ = harness::map_toplevel(t, srv, rx, tx, state, b);
  let surf_b = state.desktop.stack.last;

  // cancel_toplevel_resize must not abort an active move drag (`edges == 0`)
  wayland::seat_deliver_surface_motion(srv, tx, state, wayland::SurfaceMotion {
    target: surf_a,
    sx256: 256,
    sy256: 256,
    time: 14,
  });
  let press = wayland::seat_begin_button(srv, tx, state, 15, 272, 1);
  t.assert_true(press.deliver);
  wayland::seat_deliver_button(srv, tx, state, 15, 272, 1);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  xdg_req::req_toplevel_move(a.req, ids_a.role_id, seat_a, a.press_serial);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  t.assert_true(surf_a.same_handle(state.seat.drag.surface) && state.seat.drag.edges == 0);
  state.cancel_toplevel_resize(top_a);
  t.assert_true(surf_a.same_handle(state.seat.drag.surface));
  wayland::pointer_leave(srv, tx, state);

  // collect_root_paint_order traverses only the chosen root
  var single: ds::Handle[>..] = [];
  wayland::collect_root_paint_order(srv, state, surf_b, single);
  t.assert_eq(1, single.len);
  t.assert_true(surf_b.same_handle(single[0]));

  // hiding surf_a still allows move_window and request_close, while set_focus rejects it
  t.assert_true(state.set_surface_visible(surf_a, false));
  t.assert_false(wayland::set_focus(srv, tx, state, top_a));
  t.assert_true(wayland::move_window(srv, tx, state, top_a, 100, 50));
  t.assert_eq(100, state.surfaces.items[surf_a.slot].window.visual.x);
  t.assert_eq(50, state.surfaces.items[surf_a.slot].window.visual.y);
  t.assert_true(wayland::request_close(srv, tx, state, top_a));
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_eq(1, a.toplevel_closes.len);
  t.assert_eq(ids_a.role_id, a.toplevel_closes[0]);
}

// Verifies hiding a focused root revokes keyboard focus, hides its mapped popup from paint/hit-test/
// popup_focus, and restores cleanly when visibility returns.
fn test_hidden_root_focus_and_popup_visibility(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  t.assert_true(wayland::enable_shm(srv, state, pixels));
  defer live::teardown_server(srv, rx, tx, state);

  var a = harness::Session {};
  let seat_a = harness::bind_pointer(t, srv, rx, tx, state, a);
  state.seat.active = true;

  let root_a = harness::map_toplevel(t, srv, rx, tx, state, a);
  let surf_a = state.desktop.stack.last;
  let top_a = state.surfaces.items[surf_a.slot].window.toplevel;

  harness::motion(srv, tx, state, 0, 0);
  wayland::pointer_button(srv, tx, state, 2, 272, 1);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  let item = harness::menu(t, srv, a, root_a.xdg_id, seat_a);
  t.assert_true(harness::map_menu(srv, rx, tx, state, a, item));
  let popup_surf = state.desktop.stack.last;
  t.assert_false(surf_a.same_handle(popup_surf));
  t.assert_true(popup_surf.same_handle(state.seat.keyboard.surface));

  // hiding the root toplevel must hide both root and popup from painting, hit-testing, and keyboard focus
  let rev_before = state.desktop.revision;
  t.assert_true(state.set_surface_visible(surf_a, false));
  t.assert_true(state.desktop.revision > rev_before);
  wayland::sync_focus(srv, tx, state);

  t.assert_false(state.seat.keyboard.surface.is_set());
  t.assert_false(state.popup_focus().is_set());
  t.assert_false(state.is_surface_visible(popup_surf));
  t.assert_false(wayland::set_focus(srv, tx, state, top_a));

  var paint: ds::Handle[>..] = [];
  wayland::collect_paint_order(srv, state, paint);
  t.assert_eq(0, paint.len);
  let px = state.surfaces.items[popup_surf.slot].window.visual.x;
  let py = state.surfaces.items[popup_surf.slot].window.visual.y;
  t.assert_false(wayland::hit_test(srv, state, px, py).surface.is_set());

  // restoring root visibility brings back paint order, hit-testing, and popup keyboard focus
  t.assert_true(state.set_surface_visible(surf_a, true));
  wayland::sync_focus(srv, tx, state);
  wayland::collect_paint_order(srv, state, paint);
  t.assert_eq(2, paint.len);
  t.assert_true(popup_surf.same_handle(state.seat.keyboard.surface));
  t.assert_true(wayland::hit_test(srv, state, px, py).surface.is_set());

  // hiding the popup itself must also bump desktop revision
  let rev_popup = state.desktop.revision;
  t.assert_true(state.set_surface_visible(popup_surf, false));
  t.assert_true(state.desktop.revision > rev_popup);
  wayland::sync_focus(srv, tx, state);
  t.assert_true(surf_a.same_handle(state.seat.keyboard.surface));
}
