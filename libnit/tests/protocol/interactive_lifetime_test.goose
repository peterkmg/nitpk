// Exercise interaction cancellation, late content and opposite-edge anchoring.
namespace interactive_lifetime_test;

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

fn test_move_and_disconnect_during_resize(t: goosetest::Test&) {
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
  let _ = harness::bind_pointer(t, srv, rx, tx, state, b);
  state.seat.active = true;
  let _ = harness::map_toplevel(t, srv, rx, tx, state, b);
  let fallback = state.desktop.stack.last;
  let root = harness::map_toplevel(t, srv, rx, tx, state, a);
  let handle = state.desktop.stack.last;
  harness::motion(srv, tx, state, 0, 0);
  wayland::pointer_button(srv, tx, state, 2, 272, 1);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  xdg_req::req_toplevel_move(a.req, root.role_id, a.compositor, a.press_serial);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  t.assert_false(state.seat.drag.surface.is_set());
  xdg_req::req_toplevel_move(a.req, root.role_id, seat, a.press_serial);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  harness::motion(srv, tx, state, 5, 7);
  wayland::pointer_button(srv, tx, state, 3, 272, 0);
  t.assert_true(handle.same_handle(wayland::hit_test(srv, state, 5, 7).surface));
  xdg_req::req_toplevel_move(a.req, root.role_id, seat, a.press_serial);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  t.assert_false(state.seat.drag.surface.is_set());

  wayland::pointer_button(srv, tx, state, 4, 272, 1);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  xdg_req::req_toplevel_resize(a.req, root.role_id, seat, a.press_serial, xdg::TOPLEVEL_RESIZE_EDGE_TOP_LEFT);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  harness::motion(srv, tx, state, 0, 0);
  t.assert_true(handle.same_handle(state.seat.drag.surface));
  wayland::disconnect_client(srv, rx, tx, state, a.slot);
  t.assert_false(state.seat.drag.surface.is_set());
  t.assert_true(fallback.same_handle(state.seat.pointer.surface));
  t.assert_true(fallback.same_handle(state.seat.keyboard.surface));
  wayland::pointer_button(srv, tx, state, 5, 272, 0);
  t.assert_true(harness::sync(srv, rx, tx, state, b));
  t.assert_eq(0, b.press_serial);
}

fn test_opposite_edges_and_lost_device(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  defer live::teardown_server(srv, rx, tx, state);
  var a = harness::Session {};
  let seat = harness::bind_pointer(t, srv, rx, tx, state, a);
  let root = harness::map_toplevel(t, srv, rx, tx, state, a);
  let handle = state.desktop.stack.last;
  xdg_req::req_toplevel_set_max_size(a.req, root.role_id, 8, 6);
  wl_req::req_surface_commit(a.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  harness::motion(srv, tx, state, 0, 0);
  wayland::pointer_button(srv, tx, state, 2, 272, 1);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  xdg_req::req_toplevel_resize(a.req, root.role_id, seat, a.press_serial, xdg::TOPLEVEL_RESIZE_EDGE_TOP_LEFT);
  t.assert_true(harness::flush(srv, rx, tx, state, a));

  a.clear_events();
  harness::motion(srv, tx, state, -20, -20);
  wayland::set_capabilities(srv, tx, state, 0);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_eq(2, a.toplevel_configures.len);
  t.assert_eq(8, a.toplevel_configures[0].width);
  t.assert_eq(6, a.toplevel_configures[0].height);
  t.assert_true(a.toplevel_configures[0].resizing);
  t.assert_false(a.toplevel_configures[1].resizing);
  t.assert_false(state.seat.drag.surface.is_set());
  t.assert_eq(0, state.seat.buttons.len);
  t.assert_eq(0, state.surfaces.items[handle.slot].window.visual.x);

  // a smaller response preserves the opposite edges, even after the grab ended
  xdg_req::req_surface_ack_configure(a.req, root.xdg_id, a.xdg_configures[1].serial);
  let buf = harness::sized_buffer(t, srv, a, 7, 5);
  wl_req::req_surface_attach(a.req, root.wl_id, buf, 0, 0);
  wl_req::req_surface_commit(a.req, root.wl_id);
  wl_req::req_surface_commit(a.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  let bounds = state.surfaces.items[handle.slot].window.visual;
  t.assert_eq(-5, bounds.x);
  t.assert_eq(-3, bounds.y);
  t.assert_eq(2, bounds.x + bounds.width);
  t.assert_eq(2, bounds.y + bounds.height);
}

fn test_dismissed_popup_discards_resumed_copy(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  defer live::teardown_server(srv, rx, tx, state);
  var a = harness::Session {};
  let seat = harness::bind_pointer(t, srv, rx, tx, state, a);
  let root = harness::map_toplevel(t, srv, rx, tx, state, a);
  let parent = state.desktop.stack.last;
  harness::motion(srv, tx, state, 0, 0);
  wayland::pointer_button(srv, tx, state, 2, 272, 1);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  let item = harness::menu(t, srv, a, root.xdg_id, seat);
  t.assert_true(harness::map_menu(srv, rx, tx, state, a, item));
  let surface = state.desktop.stack.last;
  let image = state.surfaces.items[surface.slot].image;
  t.assert_true(state.retain_shm_image(image));
  wl_req::req_surface_attach(a.req, item.ids.wl_id, item.buf, 0, 0);
  t.assert_true(harness::flush(srv, rx, tx, state, a));

  // simulate the worker completing while the commit is waiting to resume
  wayland::pointer_leave(srv, tx, state);
  state.shm_workers.ready[a.slot] = wayland::ShmReadyCopy {
    done: true,
    gen: srv.clients[a.slot].gen,
    image: image,
    ..
  };
  a.clear_events();
  let _ = a.commit_frame(item.ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  t.assert_false(a.has_error);
  t.assert_eq(1, a.popup_dones.len);
  t.assert_eq(1, a.released_buffers.len);
  t.assert_eq(item.buf, a.released_buffers[0]);
  t.assert_false(state.shm_workers.ready[a.slot].done);
  t.assert_false(state.shm_images.is_live(image));
  t.assert_true(parent.same_handle(state.desktop.stack.last));
  t.assert_false(state.surfaces.items[surface.slot].window.toplevel.is_set());
  t.assert_eq(0, wayland::deliver_repaint_batches(srv, tx, state, 110));
}

fn test_popup_owner_disconnect_restores_focus(t: goosetest::Test&) {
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
  let _ = harness::bind_pointer(t, srv, rx, tx, state, b);
  state.seat.active = true;
  let _ = harness::map_toplevel(t, srv, rx, tx, state, b);
  let fallback = state.desktop.stack.last;
  let root = harness::map_toplevel(t, srv, rx, tx, state, a);
  harness::motion(srv, tx, state, 0, 0);
  wayland::pointer_button(srv, tx, state, 2, 272, 1);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  let item = harness::menu(t, srv, a, root.xdg_id, seat);
  t.assert_true(harness::map_menu(srv, rx, tx, state, a, item));
  let nested = harness::menu(t, srv, a, item.ids.xdg_id, seat);
  t.assert_true(harness::map_menu(srv, rx, tx, state, a, nested));
  t.assert_true(state.desktop.stack.last.same_handle(state.seat.keyboard.surface));

  wayland::disconnect_client(srv, rx, tx, state, a.slot);
  t.assert_eq(0, state.popups.live);
  t.assert_false(state.seat.popup.is_set());
  t.assert_true(fallback.same_handle(state.desktop.stack.last));
  t.assert_true(fallback.same_handle(state.seat.keyboard.surface));
  t.assert_true(fallback.same_handle(state.seat.pointer.surface));
  t.assert_eq(0, state.seat.grab_serial);
  t.assert_eq(0, state.seat.buttons.len);
  t.assert_true(harness::sync(srv, rx, tx, state, b));
}
