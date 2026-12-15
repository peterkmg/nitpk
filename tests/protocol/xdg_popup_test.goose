// In-process xdg-shell v1 positioner and popup protocol tests.
namespace xdg_popup_test;

import slice_pool;

import goosetest;
import src.core.dispatch;
import src.core.state;
import src.proto.xdg_shell;
import src.wire.server;
import tests.common.harness.harness;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

fn test_positioner_validation_errors(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};

  // non-positive size
  var s0 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s0);
  let pos0 = harness::alloc_id(s0);
  xdg_req::req_wm_base_create_positioner(s0.req, s0.wm_base, pos0);
  xdg_req::req_positioner_set_size(s0.req, pos0, 0, 50);
  t.assert_true(harness::flush(srv, rx, tx, state, s0));
  harness::assert_error(t, srv, s0, pos0, xdg::POSITIONER_ERROR_INVALID_INPUT);
  harness::close_session(t, srv, rx, tx, state, s0);

  // non-positive anchor_rect
  var s1 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s1);
  let pos1 = harness::alloc_id(s1);
  xdg_req::req_wm_base_create_positioner(s1.req, s1.wm_base, pos1);
  xdg_req::req_positioner_set_anchor_rect(s1.req, pos1, 0, 0, 10, -1);
  t.assert_true(harness::flush(srv, rx, tx, state, s1));
  harness::assert_error(t, srv, s1, pos1, xdg::POSITIONER_ERROR_INVALID_INPUT);
  harness::close_session(t, srv, rx, tx, state, s1);

  // out-of-range anchor enum
  var s2 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s2);
  let pos2 = harness::alloc_id(s2);
  xdg_req::req_wm_base_create_positioner(s2.req, s2.wm_base, pos2);
  xdg_req::req_positioner_set_anchor(s2.req, pos2, 99);
  t.assert_true(harness::flush(srv, rx, tx, state, s2));
  harness::assert_error(t, srv, s2, pos2, xdg::POSITIONER_ERROR_INVALID_INPUT);
  harness::close_session(t, srv, rx, tx, state, s2);

  // out-of-range gravity enum
  var s3 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s3);
  let pos3 = harness::alloc_id(s3);
  xdg_req::req_wm_base_create_positioner(s3.req, s3.wm_base, pos3);
  xdg_req::req_positioner_set_gravity(s3.req, pos3, 99);
  t.assert_true(harness::flush(srv, rx, tx, state, s3));
  harness::assert_error(t, srv, s3, pos3, xdg::POSITIONER_ERROR_INVALID_INPUT);
  harness::close_session(t, srv, rx, tx, state, s3);

  // incomplete positioner (missing anchor_rect) rejected by get_popup
  var s4 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s4);
  let parent = harness::create_toplevel(s4);
  var pop = harness::create_xdg_surface(s4);
  harness::attach_popup(s4, pop, parent.xdg_id, harness::PopupSpec {
    set_anchor_rect: false,
    ..
  });
  t.assert_true(harness::flush(srv, rx, tx, state, s4));
  harness::assert_error(t, srv, s4, s4.wm_base, xdg::WM_BASE_ERROR_INVALID_POSITIONER);
  harness::close_session(t, srv, rx, tx, state, s4);
}

fn test_popup_configure_and_overflow_clamp(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var session = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, session);
  defer core::disconnect_client(srv, rx, tx, state, session.slot);

  let parent = harness::create_toplevel(session);

  // default NONE/NONE: anchor center (10+25, 20+15)=(35,35), gravity (-100,-50), offset (+5,+6) => (-60, -9)
  var p0 = harness::create_xdg_surface(session);
  harness::attach_popup(session, p0, parent.xdg_id, harness::PopupSpec {
    width: 200,
    height: 100,
    anchor_x: 10,
    anchor_y: 20,
    offset_x: 5,
    offset_y: 6,
    ..
  });
  wl_req::req_surface_commit(session.req, p0.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, session));
  t.assert_eq(1, session.popup_configures.len);
  t.assert_eq(-60, session.popup_configures[0].x);
  t.assert_eq(-9, session.popup_configures[0].y);
  t.assert_eq(200, session.popup_configures[0].width);
  t.assert_eq(100, session.popup_configures[0].height);

  let serial, found = harness::latest_configure_serial(session, p0.xdg_id);
  t.assert_true(found);
  xdg_req::req_surface_ack_configure(session.req, p0.xdg_id, serial);
  t.assert_true(harness::sync(srv, rx, tx, state, session));
  t.assert_eq(0, state.xdg_surfaces[1].current_configure.serial);

  wl_req::req_surface_commit(session.req, p0.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, session));
  t.assert_eq(serial, state.xdg_surfaces[1].current_configure.serial);
  t.assert_eq(-60, state.xdg_surfaces[1].current_configure.rect.x);
  t.assert_eq(100, state.xdg_surfaces[1].current_configure.rect.height);

  // anchor TOP_LEFT + gravity BOTTOM_RIGHT => (10+5, 20+6) = (15, 26)
  harness::clear_events(session);
  var p1 = harness::create_xdg_surface(session);
  harness::attach_popup(session, p1, parent.xdg_id, harness::PopupSpec {
    width: 200,
    height: 100,
    anchor_x: 10,
    anchor_y: 20,
    offset_x: 5,
    offset_y: 6,
    anchor: xdg::POSITIONER_ANCHOR_TOP_LEFT,
    gravity: xdg::POSITIONER_GRAVITY_BOTTOM_RIGHT,
    constraint: xdg::POSITIONER_CONSTRAINT_ADJUSTMENT_SLIDE_X,
    ..
  });
  xdg_req::req_popup_grab(session.req, p1.role_id, session.compositor, 0);
  wl_req::req_surface_commit(session.req, p1.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, session));
  t.assert_eq(15, session.popup_configures[0].x);
  t.assert_eq(26, session.popup_configures[0].y);
  harness::close_session(t, srv, rx, tx, state, session);
}

fn test_popup_overflow_clamp(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var session = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, session);
  defer core::disconnect_client(srv, rx, tx, state, session.slot);

  // extreme coordinates widen to i64 and clamp to i32 min/max without overflow
  let parent = harness::create_toplevel(session);
  var pop = harness::create_xdg_surface(session);
  harness::attach_popup(session, pop, parent.xdg_id, harness::PopupSpec {
    width: 50,
    height: 40,
    anchor_x: 2000000000,
    anchor_y: -2000000000,
    offset_x: 2000000000,
    offset_y: -2000000000,
    anchor: xdg::POSITIONER_ANCHOR_TOP_LEFT,
    gravity: xdg::POSITIONER_GRAVITY_BOTTOM_RIGHT,
    ..
  });
  wl_req::req_surface_commit(session.req, pop.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, session));
  t.assert_eq(2147483647, session.popup_configures[0].x);
  t.assert_eq(-2147483648, session.popup_configures[0].y);
  harness::close_session(t, srv, rx, tx, state, session);
}

fn test_popup_parent_and_topmost_destroy_rules(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};

  // null popup parent is rejected in xdg-shell v1
  var s0 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s0);
  var p_null = harness::create_xdg_surface(s0);
  harness::attach_popup(s0, p_null, 0, harness::PopupSpec {});
  t.assert_true(harness::flush(srv, rx, tx, state, s0));
  harness::assert_error(t, srv, s0, s0.wm_base, xdg::WM_BASE_ERROR_INVALID_POPUP_PARENT);
  harness::close_session(t, srv, rx, tx, state, s0);

  // destroying a parent popup before its child fails with not_the_topmost_popup
  var s1 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s1);
  let parent = harness::create_toplevel(s1);
  var p1 = harness::create_xdg_surface(s1);
  var p2 = harness::create_xdg_surface(s1);
  harness::attach_popup(s1, p1, parent.xdg_id, harness::PopupSpec {});
  harness::attach_popup(s1, p2, p1.xdg_id, harness::PopupSpec {});
  xdg_req::req_popup_destroy(s1.req, p1.role_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s1));
  harness::assert_error(t, srv, s1, s1.wm_base, xdg::WM_BASE_ERROR_NOT_THE_TOPMOST_POPUP);
  harness::close_session(t, srv, rx, tx, state, s1);
}
