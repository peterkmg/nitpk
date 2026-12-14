// In-process xdg-shell v1 protocol tests covering lifecycle, errors, popups, and configures.
namespace xdg_shell_test;

import slice_pool;

import goosetest;
import src.core.dispatch;
import src.core.state;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.wire.server;
import tests.common.harness;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;
import tests.common.shm;

fn test_toplevel_configure_ack_destroy_lifecycle(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let top, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, s);
  xdg_req::req_wm_base_pong(s.req, s.wm_base, 1);
  xdg_req::req_surface_ack_configure(s.req, top.xdg_id, serial);
  xdg_req::req_toplevel_set_title(s.req, top.role_id, "nitpk");
  xdg_req::req_toplevel_set_app_id(s.req, top.role_id, "org.nitpk.test");
  xdg_req::req_toplevel_show_window_menu(s.req, top.role_id, s.compositor, 0, 10, 10);
  xdg_req::req_toplevel_move(s.req, top.role_id, s.compositor, 0);
  xdg_req::req_toplevel_set_minimized(s.req, top.role_id);
  xdg_req::req_toplevel_destroy(s.req, top.role_id);
  xdg_req::req_surface_destroy(s.req, top.xdg_id);
  wl_req::req_surface_destroy(s.req, top.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_roleless_commit_and_geometry_before_role(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  // roleless commit must not suppress initial configure once a toplevel role is attached
  var surf = harness::create_xdg_surface(s);
  wl_req::req_surface_commit(s.req, surf.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(0, harness::count_configures(s, surf.xdg_id));

  harness::attach_toplevel(s, surf);
  wl_req::req_surface_commit(s.req, surf.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  let serial, ok = harness::latest_configure_serial(s, surf.xdg_id);
  t.assert_true(ok);
  t.assert_ne(0, serial);

  // window geometry on a roleless xdg_surface must fail with not_constructed
  let roleless = harness::create_xdg_surface(s);
  xdg_req::req_surface_set_window_geometry(s.req, roleless.xdg_id, 0, 0, 100, 100);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  harness::assert_error(t, srv, s, roleless.xdg_id, xdg::SURFACE_ERROR_NOT_CONSTRUCTED);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_ack_configure_serial_errors(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};

  // unknown serial
  var s0 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s0);
  let t0, ser0 = harness::create_configured_toplevel(t, srv, rx, tx, state, s0);
  xdg_req::req_surface_ack_configure(s0.req, t0.xdg_id, ser0 + 999);
  t.assert_true(harness::flush(srv, rx, tx, state, s0));
  harness::assert_error(t, srv, s0, t0.xdg_id, xdg::SURFACE_ERROR_INVALID_SERIAL);
  harness::close_session(t, srv, rx, tx, state, s0);

  // duplicate serial
  var s1 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s1);
  let t1, ser1 = harness::create_configured_toplevel(t, srv, rx, tx, state, s1);
  xdg_req::req_surface_ack_configure(s1.req, t1.xdg_id, ser1);
  xdg_req::req_surface_ack_configure(s1.req, t1.xdg_id, ser1);
  t.assert_true(harness::flush(srv, rx, tx, state, s1));
  harness::assert_error(t, srv, s1, t1.xdg_id, xdg::SURFACE_ERROR_INVALID_SERIAL);
  harness::close_session(t, srv, rx, tx, state, s1);

  // cross-surface serial isolation
  var s2 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s2);
  let a, ser_a = harness::create_configured_toplevel(t, srv, rx, tx, state, s2);
  let _, ser_b = harness::create_configured_toplevel(t, srv, rx, tx, state, s2);
  t.assert_ne(ser_a, ser_b);
  xdg_req::req_surface_ack_configure(s2.req, a.xdg_id, ser_b);
  t.assert_true(harness::flush(srv, rx, tx, state, s2));
  harness::assert_error(t, srv, s2, a.xdg_id, xdg::SURFACE_ERROR_INVALID_SERIAL);
  harness::close_session(t, srv, rx, tx, state, s2);
}

fn test_destruction_order_errors(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};

  // destroy xdg_surface before xdg_toplevel
  var s0 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s0);
  let top0 = harness::create_toplevel(s0);
  xdg_req::req_surface_destroy(s0.req, top0.xdg_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s0));
  harness::assert_error(t, srv, s0, top0.xdg_id, xdg::SURFACE_ERROR_DEFUNCT_ROLE_OBJECT);
  harness::close_session(t, srv, rx, tx, state, s0);

  // destroy wl_surface before xdg_surface
  var s1 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s1);
  let top1 = harness::create_toplevel(s1);
  wl_req::req_surface_destroy(s1.req, top1.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s1));
  harness::assert_error(t, srv, s1, top1.wl_id, wl::SURFACE_ERROR_DEFUNCT_ROLE_OBJECT);
  harness::close_session(t, srv, rx, tx, state, s1);

  // destroy xdg_wm_base while an xdg_surface is still live
  var s2 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s2);
  let _ = harness::create_toplevel(s2);
  xdg_req::req_wm_base_destroy(s2.req, s2.wm_base);
  t.assert_true(harness::flush(srv, rx, tx, state, s2));
  harness::assert_error(t, srv, s2, s2.wm_base, xdg::WM_BASE_ERROR_DEFUNCT_SURFACES);
  harness::close_session(t, srv, rx, tx, state, s2);
}

fn test_duplicate_xdg_surface_and_role_switch(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};

  // duplicate get_xdg_surface on the same wl_surface
  var s0 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s0);
  let top0 = harness::create_toplevel(s0);
  let dup = harness::alloc_id(s0);
  xdg_req::req_wm_base_get_xdg_surface(s0.req, s0.wm_base, dup, top0.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s0));
  harness::assert_error(t, srv, s0, s0.wm_base, xdg::WM_BASE_ERROR_ROLE);
  harness::close_session(t, srv, rx, tx, state, s0);

  // switching role from toplevel to popup on the same wl_surface after destroying role
  var s1 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s1);
  let parent = harness::create_toplevel(s1);
  var victim = harness::create_toplevel(s1);
  xdg_req::req_toplevel_destroy(s1.req, victim.role_id);
  harness::attach_popup(s1, victim, parent.xdg_id, harness::PopupSpec {});
  t.assert_true(harness::flush(srv, rx, tx, state, s1));
  harness::assert_error(t, srv, s1, s1.wm_base, xdg::WM_BASE_ERROR_ROLE);
  harness::close_session(t, srv, rx, tx, state, s1);
}

fn test_geometry_size_and_resize_edge_validation(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};

  // zero width window geometry
  var s0 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s0);
  let top0 = harness::create_toplevel(s0);
  xdg_req::req_surface_set_window_geometry(s0.req, top0.xdg_id, 0, 0, 0, 100);
  t.assert_true(harness::flush(srv, rx, tx, state, s0));
  harness::assert_error(t, srv, s0, top0.xdg_id, xdg::SURFACE_ERROR_INVALID_SIZE);
  harness::close_session(t, srv, rx, tx, state, s0);

  // negative min_size
  var s1 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s1);
  let top1 = harness::create_toplevel(s1);
  xdg_req::req_toplevel_set_min_size(s1.req, top1.role_id, -1, 0);
  t.assert_true(harness::flush(srv, rx, tx, state, s1));
  harness::assert_error(t, srv, s1, top1.role_id, xdg::TOPLEVEL_ERROR_INVALID_SIZE);
  harness::close_session(t, srv, rx, tx, state, s1);

  // negative max_size
  var s2 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s2);
  let top2 = harness::create_toplevel(s2);
  xdg_req::req_toplevel_set_max_size(s2.req, top2.role_id, 0, -5);
  t.assert_true(harness::flush(srv, rx, tx, state, s2));
  harness::assert_error(t, srv, s2, top2.role_id, xdg::TOPLEVEL_ERROR_INVALID_SIZE);
  harness::close_session(t, srv, rx, tx, state, s2);

  // invalid resize edge bitmask (TOP | BOTTOM == 3)
  var s3 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s3);
  let top3 = harness::create_toplevel(s3);
  xdg_req::req_toplevel_resize(s3.req, top3.role_id, s3.compositor, 0, 3);
  t.assert_true(harness::flush(srv, rx, tx, state, s3));
  harness::assert_error(t, srv, s3, top3.role_id, xdg::TOPLEVEL_ERROR_INVALID_RESIZE_EDGE);
  harness::close_session(t, srv, rx, tx, state, s3);
}

fn test_toplevel_parent_cycles_and_reparent(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};

  var pixels = slice_pool<u8> {};
  state.pixels .= pixels;
  srv.allow_client_fds = true;

  // valid chain A -> B -> C, destroying middle B reparents C to A, then A -> C must reject cycle
  var s0 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s0);
  let a = shm_util::map_toplevel(t, srv, rx, tx, state, s0);
  let b = shm_util::map_toplevel(t, srv, rx, tx, state, s0);
  let c = shm_util::map_toplevel(t, srv, rx, tx, state, s0);
  xdg_req::req_toplevel_set_parent(s0.req, b.role_id, a.role_id);
  xdg_req::req_toplevel_set_parent(s0.req, c.role_id, b.role_id);
  xdg_req::req_toplevel_destroy(s0.req, b.role_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s0));

  // since C is now parented to A, parenting A to C must detect a cycle
  xdg_req::req_toplevel_set_parent(s0.req, a.role_id, c.role_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s0));
  harness::assert_error(t, srv, s0, a.role_id, xdg::TOPLEVEL_ERROR_INVALID_PARENT);
  harness::close_session(t, srv, rx, tx, state, s0);

  // self-parenting fails with invalid_parent
  var s1 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s1);
  let self_top = harness::create_toplevel(s1);
  xdg_req::req_toplevel_set_parent(s1.req, self_top.role_id, self_top.role_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s1));
  harness::assert_error(t, srv, s1, self_top.role_id, xdg::TOPLEVEL_ERROR_INVALID_PARENT);
  harness::close_session(t, srv, rx, tx, state, s1);

  // non-toplevel parent fails with invalid_parent
  var s2 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s2);
  let top2 = harness::create_toplevel(s2);
  xdg_req::req_toplevel_set_parent(s2.req, top2.role_id, s2.compositor);
  t.assert_true(harness::flush(srv, rx, tx, state, s2));
  harness::assert_error(t, srv, s2, top2.role_id, xdg::TOPLEVEL_ERROR_INVALID_PARENT);
  harness::close_session(t, srv, rx, tx, state, s2);
}

fn test_toplevel_states_and_deferred_configure(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let top, initial_serial = harness::create_configured_toplevel(t, srv, rx, tx, state, s);
  xdg_req::req_surface_ack_configure(s.req, top.xdg_id, initial_serial);

  // fullscreen toggle emits fullscreen=true then fullscreen=false
  harness::clear_events(s);
  xdg_req::req_toplevel_set_fullscreen(s.req, top.role_id, 0);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(1, s.toplevel_configures.len);
  t.assert_true(s.toplevel_configures[0].fullscreen);
  let fs_serial, ok_fs = harness::latest_configure_serial(s, top.xdg_id);
  t.assert_true(ok_fs);
  xdg_req::req_surface_ack_configure(s.req, top.xdg_id, fs_serial);
  xdg_req::req_toplevel_unset_fullscreen(s.req, top.role_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  let unfs_serial, ok_unfs = harness::latest_configure_serial(s, top.xdg_id);
  t.assert_true(ok_unfs);
  xdg_req::req_surface_ack_configure(s.req, top.xdg_id, unfs_serial);

  // fill all 64 unacked configure slots and verify 65th toggle is deferred until ack
  harness::clear_events(s);
  for i in 65 {
    if (i & 1) == 0 {
      xdg_req::req_toplevel_set_maximized(s.req, top.role_id);
    } else {
      xdg_req::req_toplevel_unset_maximized(s.req, top.role_id);
    }
  }
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(64, harness::count_configures(s, top.xdg_id));
  t.assert_false(s.toplevel_configures[63].maximized);
  let serial64 = s.xdg_configures[63].serial;

  // acking serial64 frees queue space and immediately flushes the deferred maximized=true configure
  harness::clear_events(s);
  xdg_req::req_surface_ack_configure(s.req, top.xdg_id, serial64);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(1, harness::count_configures(s, top.xdg_id));
  t.assert_true(s.toplevel_configures[0].maximized);
  harness::close_session(t, srv, rx, tx, state, s);
}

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
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let parent = harness::create_toplevel(s);

  // default NONE/NONE: anchor center (10+25, 20+15)=(35,35), gravity (-100,-50), offset (+5,+6) => (-60, -9)
  var p0 = harness::create_xdg_surface(s);
  harness::attach_popup(s, p0, parent.xdg_id, harness::PopupSpec {
    width: 200,
    height: 100,
    anchor_x: 10,
    anchor_y: 20,
    offset_x: 5,
    offset_y: 6,
    ..
  });
  wl_req::req_surface_commit(s.req, p0.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(1, s.popup_configures.len);
  t.assert_eq(-60, s.popup_configures[0].x);
  t.assert_eq(-9, s.popup_configures[0].y);
  t.assert_eq(200, s.popup_configures[0].width);
  t.assert_eq(100, s.popup_configures[0].height);

  let serial, found = harness::latest_configure_serial(s, p0.xdg_id);
  t.assert_true(found);
  xdg_req::req_surface_ack_configure(s.req, p0.xdg_id, serial);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(0, state.xdg_surfaces[1].current_configure.serial);

  wl_req::req_surface_commit(s.req, p0.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(serial, state.xdg_surfaces[1].current_configure.serial);
  t.assert_eq(-60, state.xdg_surfaces[1].current_configure.rect.x);
  t.assert_eq(100, state.xdg_surfaces[1].current_configure.rect.height);

  // anchor TOP_LEFT + gravity BOTTOM_RIGHT => (10+5, 20+6) = (15, 26)
  harness::clear_events(s);
  var p1 = harness::create_xdg_surface(s);
  harness::attach_popup(s, p1, parent.xdg_id, harness::PopupSpec {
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
  xdg_req::req_popup_grab(s.req, p1.role_id, s.compositor, 0);
  wl_req::req_surface_commit(s.req, p1.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(15, s.popup_configures[0].x);
  t.assert_eq(26, s.popup_configures[0].y);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_popup_overflow_clamp(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  // extreme coordinates widen to i64 and clamp to i32 min/max without overflow
  let parent = harness::create_toplevel(s);
  var pop = harness::create_xdg_surface(s);
  harness::attach_popup(s, pop, parent.xdg_id, harness::PopupSpec {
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
  wl_req::req_surface_commit(s.req, pop.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(2147483647, s.popup_configures[0].x);
  t.assert_eq(-2147483648, s.popup_configures[0].y);
  harness::close_session(t, srv, rx, tx, state, s);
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
