// In-process xdg-shell v1 toplevel tests covering lifecycle, configures, geometry, states, and parent rules.
namespace xdg_toplevel_test;

import slice_pool;

import goosetest;
import src.core.dispatch;
import src.core.state;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.wire.server;
import tests.common.harness.harness;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

fn test_toplevel_configure_ack_destroy_lifecycle(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var session = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, session);
  defer core::disconnect_client(srv, rx, tx, state, session.slot);

  let top, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, session);
  xdg_req::req_wm_base_pong(session.req, session.wm_base, 1);
  xdg_req::req_surface_ack_configure(session.req, top.xdg_id, serial);
  xdg_req::req_toplevel_set_title(session.req, top.role_id, "nitpk");
  xdg_req::req_toplevel_set_app_id(session.req, top.role_id, "org.nitpk.test");
  xdg_req::req_toplevel_show_window_menu(session.req, top.role_id, session.compositor, 0, 10, 10);
  xdg_req::req_toplevel_move(session.req, top.role_id, session.compositor, 0);
  xdg_req::req_toplevel_set_minimized(session.req, top.role_id);
  xdg_req::req_toplevel_destroy(session.req, top.role_id);
  xdg_req::req_surface_destroy(session.req, top.xdg_id);
  wl_req::req_surface_destroy(session.req, top.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, session));
  harness::close_session(t, srv, rx, tx, state, session);
}

fn test_roleless_commit_and_geometry_before_role(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var session = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, session);
  defer core::disconnect_client(srv, rx, tx, state, session.slot);

  // roleless commit must not suppress initial configure once a toplevel role is attached
  var surf = harness::create_xdg_surface(session);
  wl_req::req_surface_commit(session.req, surf.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, session));
  t.assert_eq(0, harness::count_configures(session, surf.xdg_id));

  harness::attach_toplevel(session, surf);
  wl_req::req_surface_commit(session.req, surf.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, session));
  let serial, ok = harness::latest_configure_serial(session, surf.xdg_id);
  t.assert_true(ok);
  t.assert_ne(0, serial);

  // window geometry on a roleless xdg_surface must fail with not_constructed
  let roleless = harness::create_xdg_surface(session);
  xdg_req::req_surface_set_window_geometry(session.req, roleless.xdg_id, 0, 0, 100, 100);
  t.assert_true(harness::flush(srv, rx, tx, state, session));
  harness::assert_error(t, srv, session, roleless.xdg_id, xdg::SURFACE_ERROR_NOT_CONSTRUCTED);
  harness::close_session(t, srv, rx, tx, state, session);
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
  let a = harness::map_toplevel(t, srv, rx, tx, state, s0);
  let b = harness::map_toplevel(t, srv, rx, tx, state, s0);
  let c = harness::map_toplevel(t, srv, rx, tx, state, s0);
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
  var session = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, session);
  defer core::disconnect_client(srv, rx, tx, state, session.slot);

  let top, initial_serial = harness::create_configured_toplevel(t, srv, rx, tx, state, session);
  xdg_req::req_surface_ack_configure(session.req, top.xdg_id, initial_serial);

  // fullscreen toggle emits fullscreen=true then fullscreen=false
  harness::clear_events(session);
  xdg_req::req_toplevel_set_fullscreen(session.req, top.role_id, 0);
  t.assert_true(harness::flush(srv, rx, tx, state, session));
  t.assert_eq(1, session.toplevel_configures.len);
  t.assert_true(session.toplevel_configures[0].fullscreen);
  let fs_serial, ok_fs = harness::latest_configure_serial(session, top.xdg_id);
  t.assert_true(ok_fs);
  xdg_req::req_surface_ack_configure(session.req, top.xdg_id, fs_serial);
  xdg_req::req_toplevel_unset_fullscreen(session.req, top.role_id);
  t.assert_true(harness::flush(srv, rx, tx, state, session));
  let unfs_serial, ok_unfs = harness::latest_configure_serial(session, top.xdg_id);
  t.assert_true(ok_unfs);
  xdg_req::req_surface_ack_configure(session.req, top.xdg_id, unfs_serial);

  // fill all 64 unacked configure slots and verify 65th toggle is deferred until ack
  harness::clear_events(session);
  for i in 65 {
    if (i & 1) == 0 {
      xdg_req::req_toplevel_set_maximized(session.req, top.role_id);
    } else {
      xdg_req::req_toplevel_unset_maximized(session.req, top.role_id);
    }
  }
  t.assert_true(harness::flush(srv, rx, tx, state, session));
  t.assert_eq(64, harness::count_configures(session, top.xdg_id));
  t.assert_false(session.toplevel_configures[63].maximized);
  let serial64 = session.xdg_configures[63].serial;

  // acking serial64 frees queue space and immediately flushes the deferred maximized=true configure
  harness::clear_events(session);
  xdg_req::req_surface_ack_configure(session.req, top.xdg_id, serial64);
  t.assert_true(harness::flush(srv, rx, tx, state, session));
  t.assert_eq(1, harness::count_configures(session, top.xdg_id));
  t.assert_true(session.toplevel_configures[0].maximized);
  harness::close_session(t, srv, rx, tx, state, session);
}
