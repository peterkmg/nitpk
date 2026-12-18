// Exercise interaction cancellation, late content and opposite-edge anchoring.
namespace interactive_lifetime_test;

import slice_pool;

import goosetest;
import src.core.dispatch;
import src.core.state;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.wire.server;
import tests.common.harness.harness;
import tests.common.harness.interactive;
import tests.common.live.peer;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

fn test_move_and_disconnect_during_resize(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  defer live::teardown_server(srv, rx, tx, state);
  var a = harness::Session {};
  var b = harness::Session {};
  let seat = harness::bind_pointer(t, srv, rx, tx, state, a);
  let _ = harness::bind_pointer(t, srv, rx, tx, state, b);
  state.seat.active = true;
  let _ = harness::map_toplevel(t, srv, rx, tx, state, b);
  let fallback = state.desktop.top;
  let root = harness::map_toplevel(t, srv, rx, tx, state, a);
  let handle = state.desktop.top;
  harness::motion(srv, tx, state, 0, 0);
  core::pointer_button(srv, tx, state, 2, 272, 1);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  xdg_req::req_toplevel_move(a.req, root.role_id, a.compositor, a.press_serial);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  t.assert_false(core::is_set(state.seat.drag.surface));
  xdg_req::req_toplevel_move(a.req, root.role_id, seat, a.press_serial);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  harness::motion(srv, tx, state, 5, 7);
  core::pointer_button(srv, tx, state, 3, 272, 0);
  t.assert_true(core::same_handle(handle, core::hit_test(srv, state, 5, 7).surface));
  xdg_req::req_toplevel_move(a.req, root.role_id, seat, a.press_serial);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  t.assert_false(core::is_set(state.seat.drag.surface));

  core::pointer_button(srv, tx, state, 4, 272, 1);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  xdg_req::req_toplevel_resize(a.req, root.role_id, seat, a.press_serial, xdg::TOPLEVEL_RESIZE_EDGE_TOP_LEFT);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  harness::motion(srv, tx, state, 0, 0);
  t.assert_true(core::same_handle(handle, state.seat.drag.surface));
  core::disconnect_client(srv, rx, tx, state, a.slot);
  t.assert_false(core::is_set(state.seat.drag.surface));
  t.assert_true(core::same_handle(fallback, state.seat.pointer.surface));
  t.assert_true(core::same_handle(fallback, state.seat.keyboard.surface));
  core::pointer_button(srv, tx, state, 5, 272, 0);
  t.assert_true(harness::sync(srv, rx, tx, state, b));
  t.assert_eq(0, b.press_serial);
}

fn test_opposite_edges_and_lost_device(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  defer live::teardown_server(srv, rx, tx, state);
  var a = harness::Session {};
  let seat = harness::bind_pointer(t, srv, rx, tx, state, a);
  let root = harness::map_toplevel(t, srv, rx, tx, state, a);
  let handle = state.desktop.top;
  xdg_req::req_toplevel_set_max_size(a.req, root.role_id, 8, 6);
  wl_req::req_surface_commit(a.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  harness::motion(srv, tx, state, 0, 0);
  core::pointer_button(srv, tx, state, 2, 272, 1);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  xdg_req::req_toplevel_resize(a.req, root.role_id, seat, a.press_serial, xdg::TOPLEVEL_RESIZE_EDGE_TOP_LEFT);
  t.assert_true(harness::flush(srv, rx, tx, state, a));

  harness::clear_events(a);
  harness::motion(srv, tx, state, -20, -20);
  core::set_capabilities(srv, tx, state, 0);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_eq(2, a.toplevel_configures.len);
  t.assert_eq(8, a.toplevel_configures[0].width);
  t.assert_eq(6, a.toplevel_configures[0].height);
  t.assert_true(a.toplevel_configures[0].resizing);
  t.assert_false(a.toplevel_configures[1].resizing);
  t.assert_false(core::is_set(state.seat.drag.surface));
  t.assert_eq(0, state.seat.buttons.len);
  t.assert_eq(0, state.surfaces[handle.slot].window.visual.x);

  // a smaller response preserves the opposite edges, even after the grab ended
  xdg_req::req_surface_ack_configure(a.req, root.xdg_id, a.xdg_configures[1].serial);
  let buf = harness::sized_buffer(t, srv, a, 7, 5);
  wl_req::req_surface_attach(a.req, root.wl_id, buf, 0, 0);
  wl_req::req_surface_commit(a.req, root.wl_id);
  wl_req::req_surface_commit(a.req, root.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  let bounds = state.surfaces[handle.slot].window.visual;
  t.assert_eq(-5, bounds.x);
  t.assert_eq(-3, bounds.y);
  t.assert_eq(2, bounds.x + bounds.width);
  t.assert_eq(2, bounds.y + bounds.height);
}

fn test_dismissed_popup_discards_resumed_copy(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  defer live::teardown_server(srv, rx, tx, state);
  var a = harness::Session {};
  let seat = harness::bind_pointer(t, srv, rx, tx, state, a);
  let root = harness::map_toplevel(t, srv, rx, tx, state, a);
  let parent = state.desktop.top;
  harness::motion(srv, tx, state, 0, 0);
  core::pointer_button(srv, tx, state, 2, 272, 1);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  let item = harness::menu(t, srv, a, root.xdg_id, seat);
  t.assert_true(harness::map_menu(srv, rx, tx, state, a, item));
  let surface = state.desktop.top;
  let image = state.surfaces[surface.slot].image;
  t.assert_true(core::retain_shm_image(state, image));
  wl_req::req_surface_attach(a.req, item.ids.wl_id, item.buf, 0, 0);
  t.assert_true(harness::flush(srv, rx, tx, state, a));

  // simulate the worker completing while the commit is waiting to resume
  core::pointer_leave(srv, tx, state);
  state.shm_workers.ready[a.slot] = core::ShmReadyCopy {
    done: true,
    gen: srv.clients[a.slot].gen,
    image: image,
    ..
  };
  harness::clear_events(a);
  let _ = harness::commit_frame(a, item.ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  t.assert_false(a.has_error);
  t.assert_eq(1, a.popup_dones.len);
  t.assert_eq(1, a.released_buffers.len);
  t.assert_eq(item.buf, a.released_buffers[0]);
  t.assert_false(state.shm_workers.ready[a.slot].done);
  t.assert_false(core::is_live(state.shm_images, image));
  t.assert_true(core::same_handle(parent, state.desktop.top));
  t.assert_false(core::is_set(state.surfaces[surface.slot].window.toplevel));
  t.assert_eq(0, core::deliver_repaint_batches(srv, tx, state, 110));
}

fn test_popup_owner_disconnect_restores_focus(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  defer live::teardown_server(srv, rx, tx, state);
  var a = harness::Session {};
  var b = harness::Session {};
  let seat = harness::bind_pointer(t, srv, rx, tx, state, a);
  let _ = harness::bind_pointer(t, srv, rx, tx, state, b);
  state.seat.active = true;
  let _ = harness::map_toplevel(t, srv, rx, tx, state, b);
  let fallback = state.desktop.top;
  let root = harness::map_toplevel(t, srv, rx, tx, state, a);
  harness::motion(srv, tx, state, 0, 0);
  core::pointer_button(srv, tx, state, 2, 272, 1);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  let item = harness::menu(t, srv, a, root.xdg_id, seat);
  t.assert_true(harness::map_menu(srv, rx, tx, state, a, item));
  let nested = harness::menu(t, srv, a, item.ids.xdg_id, seat);
  t.assert_true(harness::map_menu(srv, rx, tx, state, a, nested));
  t.assert_true(core::same_handle(state.desktop.top, state.seat.keyboard.surface));

  core::disconnect_client(srv, rx, tx, state, a.slot);
  t.assert_eq(0, state.live_popups);
  t.assert_false(core::is_set(state.seat.popup));
  t.assert_true(core::same_handle(fallback, state.desktop.top));
  t.assert_true(core::same_handle(fallback, state.seat.keyboard.surface));
  t.assert_true(core::same_handle(fallback, state.seat.pointer.surface));
  t.assert_eq(0, state.seat.grab_serial);
  t.assert_eq(0, state.seat.buttons.len);
  t.assert_true(harness::sync(srv, rx, tx, state, b));
}
