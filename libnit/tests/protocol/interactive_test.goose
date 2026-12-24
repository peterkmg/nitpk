// Exercise shell requests with serials decoded from actual pointer button events.
namespace interactive_test;

import slice_pool;

import goosetest;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.harness.harness;
import tests.common.harness.interactive;
import tests.common.live.peer;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

fn press_editor(
  t: goosetest::Test&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  a: harness::Session&,
) -> harness::SurfaceIds, u32, u32 {
  let ids, initial = harness::create_configured_toplevel(t, srv, rx, tx, state, a);
  xdg_req::req_surface_ack_configure(a.req, ids.xdg_id, initial);
  xdg_req::req_toplevel_set_title(a.req, ids.role_id, "Editor");
  xdg_req::req_toplevel_set_app_id(a.req, ids.role_id, "org.example.Editor");
  let small = harness::sized_buffer(t, srv, a, 640, 480);
  let large = harness::sized_buffer(t, srv, a, 960, 720);
  wl_req::req_surface_attach(a.req, ids.wl_id, small, 3, 4);
  wl_req::req_surface_commit(a.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, a));

  harness::motion(srv, tx, state, 12, 12);
  wayland::pointer_button(srv, tx, state, 2, 272, 1);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  let serial = a.press_serial;
  t.assert_true(serial != 0);

  return ids, initial, large;
}

fn check_resize(
  t: goosetest::Test&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  a: harness::Session&,
  waiting: u32,
) {
  let handle = state.desktop.stack.last;
  let shell = state.surfaces.items[handle.slot].xdg_surface;
  let win = state.surfaces.items[handle.slot].window;
  t.assert_eq(a.xdg_configures[2].serial, state.xdg_surfaces.items[shell.slot].current_configure.serial);
  t.assert_eq(8, win.visual.x);
  t.assert_eq(2, win.visual.y);
  t.assert_eq(960, win.visual.width);
  t.assert_eq(720, win.visual.height);
  t.assert_false(wayland::hit_test(srv, state, 3, 4).surface.is_set());
  t.assert_true(handle.same_handle(wayland::hit_test(srv, state, 700, 500).surface));
  t.assert_false(a.has_done_callback(waiting));
  t.assert_eq(1, wayland::deliver_repaint_batches(srv, tx, state, 103));
  wayland::pointer_button(srv, tx, state, 4, 272, 0);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_true(a.has_done_callback(waiting));
  t.assert_false(a.toplevel_configures[3].resizing);
  t.assert_eq(960, a.toplevel_configures[3].width);
  t.assert_true(handle.same_handle(state.seat.pointer.surface));
}

fn test_delayed_resize_and_peer_callbacks(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  defer live::teardown_server(srv, rx, tx, state);
  var a = harness::Session {};
  var b = harness::Session {};
  let seat = harness::bind_pointer(t, srv, rx, tx, state, a);
  let other = harness::bind_pointer(t, srv, rx, tx, state, b);
  wayland::report_output(srv, tx, state, wayland::FIRST_OUTPUT, 1024, 768);
  let peer = harness::map_toplevel(t, srv, rx, tx, state, b);
  let ids, initial, large = press_editor(t, srv, rx, tx, state, a);
  let handle = state.desktop.stack.last;
  let old = state.surfaces.items[handle.slot].image;
  let serial = a.press_serial;
  // a different connection owns the same seat object number, but never this press
  xdg_req::req_toplevel_resize(b.req, peer.role_id, other, serial, xdg::TOPLEVEL_RESIZE_EDGE_RIGHT);
  xdg_req::req_toplevel_move(b.req, peer.role_id, other, serial);
  t.assert_true(harness::flush(srv, rx, tx, state, b));
  t.assert_false(state.seat.drag.surface.is_set());
  a.clear_events();
  xdg_req::req_toplevel_resize(a.req, ids.role_id, seat, serial, xdg::TOPLEVEL_RESIZE_EDGE_BOTTOM_RIGHT);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  t.assert_false(state.seat.pointer.surface.is_set());
  t.assert_true(a.toplevel_configures[0].resizing);

  harness::motion(srv, tx, state, 172, 132);
  harness::motion(srv, tx, state, 332, 252);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  t.assert_eq(3, a.xdg_configures.len);
  let s1 = a.xdg_configures[1].serial;
  let s2 = a.xdg_configures[2].serial;
  t.assert_eq(800, a.toplevel_configures[1].width);
  t.assert_eq(600, a.toplevel_configures[1].height);
  t.assert_eq(960, a.toplevel_configures[2].width);
  t.assert_eq(720, a.toplevel_configures[2].height);

  xdg_req::req_surface_ack_configure(a.req, ids.xdg_id, s2);
  wl_req::req_surface_attach(a.req, ids.wl_id, large, 5, -2);
  let waiting = a.alloc_callback();
  wl_req::req_surface_frame(a.req, ids.wl_id, waiting);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  wayland::report_output(srv, tx, state, wayland::FIRST_OUTPUT, 900, 700);
  let shell = state.surfaces.items[handle.slot].xdg_surface;
  for i in 3 {
    wl_req::req_surface_damage(b.req, peer.wl_id, 0, 0, 1, 1);
    let frame = b.commit_frame(peer.wl_id);
    t.assert_true(harness::flush(srv, rx, tx, state, b));
    t.assert_eq(1, wayland::deliver_repaint_batches(srv, tx, state, (100 + i) as u32));
    t.assert_true(harness::drain_outbound(srv, tx, b));
    t.assert_true(b.has_done_callback(frame));
    t.assert_eq(initial, state.xdg_surfaces.items[shell.slot].current_configure.serial);
    t.assert_true(old.same_handle(state.surfaces.items[handle.slot].image));
    t.assert_true(handle.same_handle(wayland::hit_test(srv, state, 3, 4).surface));
    t.assert_false(wayland::hit_test(srv, state, 700, 500).surface.is_set());
  }

  wl_req::req_surface_commit(a.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  t.assert_false(old.same_handle(state.surfaces.items[handle.slot].image));
  check_resize(t, srv, tx, state, a, waiting);

  xdg_req::req_surface_ack_configure(a.req, ids.xdg_id, s1);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  harness::assert_error(t, srv, a, ids.xdg_id, xdg::SURFACE_ERROR_INVALID_SERIAL);
  t.assert_true(harness::sync(srv, rx, tx, state, b));
}

fn check_placement(t: goosetest::Test&, srv: server::Server&, state: wayland::State&, a: harness::Session&) {
  let first_handle = state.desktop.stack.last;
  t.assert_eq(-2, a.popup_configures[0].x);
  t.assert_eq(0, a.popup_configures[0].y);
  t.assert_true(first_handle.same_handle(wayland::hit_test(srv, state, 6, 8).surface));
  t.assert_true(first_handle.same_handle(state.seat.keyboard.surface));
}

fn check_dismissal(
  t: goosetest::Test&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  a: harness::Session&,
  b: harness::Session&,
) {
  wayland::pointer_button(srv, tx, state, 3, 272, 0);
  harness::motion(srv, tx, state, 0, 0);
  t.assert_false(state.seat.pointer.surface.is_set());
  wayland::pointer_button(srv, tx, state, 4, 272, 1);
  wayland::pointer_button(srv, tx, state, 5, 272, 0);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_eq(2, a.popup_dones.len);
  t.assert_eq(a.popup_configures[1].role_id, a.popup_dones[0]);
  t.assert_eq(a.popup_configures[0].role_id, a.popup_dones[1]);
  t.assert_true(state.desktop.stack.last.same_handle(state.seat.keyboard.surface));
  t.assert_true(state.desktop.stack.first.same_handle(state.seat.pointer.surface));
  t.assert_false(wayland::hit_test(srv, state, 6, 8).surface.is_set());
  t.assert_eq(1, wayland::deliver_repaint_batches(srv, tx, state, 105));
  t.assert_true(harness::drain_outbound(srv, tx, b));
  t.assert_eq(0, b.press_serial);
}

fn test_nested_grabs_and_parent_loss(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  defer live::teardown_server(srv, rx, tx, state);
  var a = harness::Session {};
  var b = harness::Session {};
  let seat = harness::bind_pointer(t, srv, rx, tx, state, a);
  let other = harness::bind_pointer(t, srv, rx, tx, state, b);
  state.seat.active = true;
  wayland::report_output(srv, tx, state, wayland::FIRST_OUTPUT, 10, 10);
  let peer = harness::map_toplevel(t, srv, rx, tx, state, b);
  let fallback = state.desktop.stack.last;
  let root = harness::map_toplevel(t, srv, rx, tx, state, a);
  t.assert_true(wayland::move_window(srv, tx, state, state.desktop.focus, 8, 8));
  harness::motion(srv, tx, state, 8, 8);
  wayland::pointer_button(srv, tx, state, 2, 272, 1);
  t.assert_true(harness::flush(srv, rx, tx, state, a));

  var invalid = b.create_xdg_surface();
  b.attach_popup(invalid, peer.xdg_id, harness::PopupSpec { anchor_w: 1, anchor_h: 1, .. });
  xdg_req::req_popup_grab(b.req, invalid.role_id, other, a.press_serial);
  t.assert_true(harness::flush(srv, rx, tx, state, b));
  t.assert_eq(1, b.popup_dones.len);
  t.assert_eq(invalid.role_id, b.popup_dones[0]);
  t.assert_false(state.seat.popup.is_set());

  let first = harness::menu(t, srv, a, root.xdg_id, seat);
  t.assert_true(harness::map_menu(srv, rx, tx, state, a, first));
  check_placement(t, srv, state, a);
  let child = harness::menu(t, srv, a, first.ids.xdg_id, seat);
  t.assert_true(harness::map_menu(srv, rx, tx, state, a, child));
  t.assert_eq(2, a.popup_configures[1].x);
  t.assert_true(state.desktop.stack.last.same_handle(state.seat.keyboard.surface));
  t.assert_true(state.desktop.stack.last.same_handle(wayland::hit_test(srv, state, 8, 8).surface));

  // let the peer repaint under the grab, then dismiss outside the owning client
  let frame = b.commit_frame(peer.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, b));
  check_dismissal(t, srv, tx, state, a, b);
  t.assert_true(b.has_done_callback(frame));

  harness::motion(srv, tx, state, 8, 8);
  wayland::pointer_button(srv, tx, state, 6, 272, 1);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  let next = harness::menu(t, srv, a, root.xdg_id, seat);
  t.assert_true(harness::map_menu(srv, rx, tx, state, a, next));
  xdg_req::req_toplevel_destroy(a.req, root.role_id);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  t.assert_eq(3, a.popup_dones.len);
  t.assert_eq(next.ids.role_id, a.popup_dones[2]);
  t.assert_true(fallback.same_handle(state.seat.keyboard.surface));
  t.assert_true(fallback.same_handle(state.desktop.stack.last));
  t.assert_false(state.seat.popup.is_set());
  t.assert_eq(0, state.seat.buttons.len);
  t.assert_eq(0, state.seat.grab_serial);
}
