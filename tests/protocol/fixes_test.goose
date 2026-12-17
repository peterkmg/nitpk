// In-process protocol tests for wl_fixes v1-v2, registry destruction, and global-removal tombstones.
namespace fixes_test;

import binary;
import slice_pool;

import goosetest;
import src.core.dispatch;
import src.core.state;
import src.proto.wayland;
import src.wire.codec;
import src.wire.objects;
import src.wire.server;
import tests.common.harness.harness;
import tests.common.proto.wayland_client;

// Binds `wl_fixes` at `version` on `s.registry` and returns the allocated client object ID and sync status.
fn bind_fixes(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  s: harness::Session&,
  version: u32,
) -> u32, bool {
  let fixes = harness::alloc_id(s);
  wl_req::req_registry_bind(s.req, s.registry, core::GLOBAL_FIXES, wl::FIXES_INTERFACE, version, fixes);
  let ok = harness::sync(srv, rx, tx, state, s);
  harness::clear_events(s);

  return fixes, ok;
}

fn test_fixes_bind_versions_and_destroy(t: goosetest::Test&) {
  t.assert_eq(2, wl::FIXES_VERSION);

  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};

  // reject v0, v3, and mismatched interface name on wl_fixes global
  for bad_ver in[0 as u32, 3] {
    var s = harness::Session {};
    harness::open_session(t, srv, rx, tx, state, s);
    let id = harness::alloc_id(s);
    wl_req::req_registry_bind(s.req, s.registry, core::GLOBAL_FIXES, wl::FIXES_INTERFACE, bad_ver, id);
    t.assert_true(harness::flush(srv, rx, tx, state, s));
    harness::assert_error(t, srv, s, s.registry, wl::DISPLAY_ERROR_INVALID_OBJECT);
    harness::close_session(t, srv, rx, tx, state, s);
  }

  var bad_iface = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, bad_iface);
  wl_req::req_registry_bind(
    bad_iface.req,
    bad_iface.registry,
    core::GLOBAL_FIXES,
    wl::COMPOSITOR_INTERFACE,
    1,
    harness::alloc_id(bad_iface),
  );
  t.assert_true(harness::flush(srv, rx, tx, state, bad_iface));
  harness::assert_error(t, srv, bad_iface, bad_iface.registry, wl::DISPLAY_ERROR_INVALID_OBJECT);
  harness::close_session(t, srv, rx, tx, state, bad_iface);

  // bind v1, destroy wl_fixes, reuse its ID for v2, and verify v1 rejects v2-only ack_global_remove
  var s1 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s1);
  let fixes, ok1 = bind_fixes(srv, rx, tx, state, s1, 1);
  t.assert_true(ok1);
  wl_req::req_fixes_destroy(s1.req, fixes);
  t.assert_true(harness::flush(srv, rx, tx, state, s1));
  t.assert_false(s1.has_error);
  t.assert_eq(1, s1.deleted_ids.len);
  t.assert_eq(fixes, s1.deleted_ids[0]);
  harness::clear_events(s1);

  // reuse destroyed fixes ID to bind v1 again and verify opcode 2 is rejected at v1
  wl_req::req_registry_bind(s1.req, s1.registry, core::GLOBAL_FIXES, wl::FIXES_INTERFACE, 1, fixes);
  wl_req::req_fixes_ack_global_remove(s1.req, fixes, s1.registry, core::FIRST_OUTPUT);
  t.assert_true(harness::flush(srv, rx, tx, state, s1));
  harness::assert_error(t, srv, s1, fixes, wl::DISPLAY_ERROR_INVALID_METHOD);
  harness::close_session(t, srv, rx, tx, state, s1);

  // verify v2 rejects unknown opcode and truncated payload
  var s2 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s2);
  let fixes2, ok2 = bind_fixes(srv, rx, tx, state, s2, 2);
  t.assert_true(ok2);
  let start = wire::begin_msg(s2.req, fixes2, 3);
  t.assert_true(wire::finish_msg(s2.req, start));
  t.assert_true(harness::flush(srv, rx, tx, state, s2));
  harness::assert_error(t, srv, s2, fixes2, wl::DISPLAY_ERROR_INVALID_METHOD);
  harness::close_session(t, srv, rx, tx, state, s2);
}

fn test_destroy_registry_and_id_reuse(t: goosetest::Test&) {
  for i in 2 {
    let version = (i + 1) as u32;
    var srv = wire::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var state = core::State {};

    var a = harness::Session {};
    var b = harness::Session {};
    harness::open_session(t, srv, rx, tx, state, a);
    defer core::disconnect_client(srv, rx, tx, state, a.slot);
    harness::open_session(t, srv, rx, tx, state, b);
    defer core::disconnect_client(srv, rx, tx, state, b.slot);

    let fixes_a, ok_a = bind_fixes(srv, rx, tx, state, a, version);
    t.assert_true(ok_a);
    let extra_reg = harness::alloc_id(a);
    harness::track(a, extra_reg, harness::TrackKind.Registry);
    wl_req::req_display_get_registry(a.req, wire::DISPLAY_ID, extra_reg);
    t.assert_true(harness::sync(srv, rx, tx, state, a));
    t.assert_eq(3, state.live_registries);
    harness::clear_events(a);

    // destroy client A's first registry and reuse its wire ID for a wl_surface
    let destroyed_reg = a.registry;
    wl_req::req_fixes_destroy_registry(a.req, fixes_a, destroyed_reg);
    t.assert_true(harness::flush(srv, rx, tx, state, a));
    t.assert_false(a.has_error);
    t.assert_eq(1, a.deleted_ids.len);
    t.assert_eq(destroyed_reg, a.deleted_ids[0]);
    t.assert_eq(2, state.live_registries);
    a.registry = 0;
    harness::clear_events(a);

    wl_req::req_compositor_create_surface(a.req, a.compositor, destroyed_reg);
    t.assert_true(harness::sync(srv, rx, tx, state, a));
    harness::clear_events(a);

    // subsequent dynamic output broadcasts reach extra_reg and client B only, never destroyed_reg
    let name = core::FIRST_OUTPUT;
    core::report_output(srv, tx, state, name, 800, 600);
    core::report_output(srv, tx, state, name, 0, 0);

    t.assert_true(harness::drain_outbound(srv, tx, a));
    t.assert_eq(1, a.globals.len);
    t.assert_eq(name, a.globals[0].name);
    t.assert_eq(1, a.removed_globals.len);
    t.assert_eq(name, a.removed_globals[0]);

    t.assert_true(harness::drain_outbound(srv, tx, b));
    t.assert_eq(1, b.globals.len);
    t.assert_eq(name, b.globals[0].name);
    t.assert_eq(1, b.removed_globals.len);
    t.assert_eq(name, b.removed_globals[0]);

    core::disconnect_client(srv, rx, tx, state, b.slot);
    harness::close_session(t, srv, rx, tx, state, a);
  }
}

fn test_destroy_registry_rejects_bad_targets(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};

  for case_idx in 4 {
    var s = harness::Session {};
    harness::open_session(t, srv, rx, tx, state, s);
    let fixes, ok_f = bind_fixes(srv, rx, tx, state, s, 2);
    t.assert_true(ok_f);

    let bad_target = match case_idx {
      0 => 0 as u32,
      1 => 9999 as u32,
      2 => s.compositor,
      _ => fixes,
    };

    wl_req::req_fixes_destroy_registry(s.req, fixes, bad_target);
    t.assert_true(harness::flush(srv, rx, tx, state, s));
    harness::assert_error(t, srv, s, fixes, wl::DISPLAY_ERROR_INVALID_OBJECT);
    harness::close_session(t, srv, rx, tx, state, s);
  }
}

fn test_ack_global_remove_late_bind_and_retirement(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};

  var a = harness::Session {};
  var b = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, a);
  defer core::disconnect_client(srv, rx, tx, state, a.slot);
  harness::open_session(t, srv, rx, tx, state, b);
  defer core::disconnect_client(srv, rx, tx, state, b.slot);

  let fixes_a, ok_a = bind_fixes(srv, rx, tx, state, a, 2);
  t.assert_true(ok_a);
  let fixes_b, ok_b = bind_fixes(srv, rx, tx, state, b, 2);
  t.assert_true(ok_b);

  let name = core::FIRST_OUTPUT;
  core::report_output(srv, tx, state, name, 1280, 720);
  core::report_output(srv, tx, state, name, 0, 0);
  t.assert_eq(1, state.live_removed_globals);
  t.assert_eq(2, state.live_registry_tombstones);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_true(harness::drain_outbound(srv, tx, b));
  harness::clear_events(a);
  harness::clear_events(b);

  // late bind before ack succeeds cleanly as an inert output without sending events
  let late_a = harness::alloc_id(a);
  wl_req::req_registry_bind(a.req, a.registry, name, wl::OUTPUT_INTERFACE, 2, late_a);
  t.assert_true(harness::sync(srv, rx, tx, state, a));
  t.assert_true(wire::lookup_object(srv, a.slot, late_a) != null);
  harness::clear_events(a);

  // client A acknowledges removal; global remains tombstoned until client B also acknowledges
  wl_req::req_fixes_ack_global_remove(a.req, fixes_a, a.registry, name);
  t.assert_true(harness::sync(srv, rx, tx, state, a));
  t.assert_eq(1, state.live_removed_globals);
  t.assert_eq(1, state.live_registry_tombstones);

  // client B can still late-bind before its own ack, then retire the tombstone on ack
  let late_b = harness::alloc_id(b);
  wl_req::req_registry_bind(b.req, b.registry, name, wl::OUTPUT_INTERFACE, 1, late_b);
  wl_req::req_fixes_ack_global_remove(b.req, fixes_b, b.registry, name);
  t.assert_true(harness::sync(srv, rx, tx, state, b));
  t.assert_eq(0, state.live_removed_globals);
  t.assert_eq(0, state.live_registry_tombstones);

  // binding the retired global after ack fails with invalid_object
  wl_req::req_registry_bind(a.req, a.registry, name, wl::OUTPUT_INTERFACE, 1, harness::alloc_id(a));
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  harness::assert_error(t, srv, a, a.registry, wl::DISPLAY_ERROR_INVALID_OBJECT);

  core::disconnect_client(srv, rx, tx, state, b.slot);
  harness::close_session(t, srv, rx, tx, state, a);
}

fn test_ack_global_remove_rejects_invalid(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};

  // unknown, live static, and live dynamic globals all fail with invalid_ack_remove
  let name = core::FIRST_OUTPUT;
  core::report_output(srv, tx, state, name, 640, 480);
  for bad_name in[0 as u32, 9999, core::GLOBAL_COMPOSITOR, core::GLOBAL_FIXES, name] {
    var s = harness::Session {};
    harness::open_session(t, srv, rx, tx, state, s);
    let fixes, ok_f = bind_fixes(srv, rx, tx, state, s, 2);
    t.assert_true(ok_f);
    wl_req::req_fixes_ack_global_remove(s.req, fixes, s.registry, bad_name);
    t.assert_true(harness::flush(srv, rx, tx, state, s));
    harness::assert_error(t, srv, s, fixes, wl::FIXES_ERROR_INVALID_ACK_REMOVE);
    harness::close_session(t, srv, rx, tx, state, s);
  }

  // duplicate ack on the same registry fails even while another client keeps the global tombstoned
  var a = harness::Session {};
  var b = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, a);
  harness::open_session(t, srv, rx, tx, state, b);
  let fixes_a, ok_a = bind_fixes(srv, rx, tx, state, a, 2);
  t.assert_true(ok_a);
  core::report_output(srv, tx, state, name, 0, 0);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_true(harness::drain_outbound(srv, tx, b));
  harness::clear_events(a);

  // a new registry created after removal cannot ack or late-bind the tombstoned global
  let late_reg = harness::alloc_id(a);
  harness::track(a, late_reg, harness::TrackKind.Registry);
  wl_req::req_display_get_registry(a.req, wire::DISPLAY_ID, late_reg);
  t.assert_true(harness::sync(srv, rx, tx, state, a));
  harness::clear_events(a);

  wl_req::req_fixes_ack_global_remove(a.req, fixes_a, late_reg, name);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  harness::assert_error(t, srv, a, fixes_a, wl::FIXES_ERROR_INVALID_ACK_REMOVE);
  core::disconnect_client(srv, rx, tx, state, a.slot);

  // duplicate ack on client B fails with invalid_ack_remove, and non-registry ID fails with invalid_object
  let fixes_b, ok_b = bind_fixes(srv, rx, tx, state, b, 2);
  t.assert_true(ok_b);
  wl_req::req_fixes_ack_global_remove(b.req, fixes_b, b.registry, name);
  t.assert_true(harness::sync(srv, rx, tx, state, b));
  t.assert_eq(0, state.live_removed_globals);
  wl_req::req_fixes_ack_global_remove(b.req, fixes_b, b.registry, name);
  t.assert_true(harness::flush(srv, rx, tx, state, b));
  harness::assert_error(t, srv, b, fixes_b, wl::FIXES_ERROR_INVALID_ACK_REMOVE);
  harness::close_session(t, srv, rx, tx, state, b);

  // non-registry object passed as registry argument fails with invalid_object
  var s_obj = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s_obj);
  let fixes_obj, ok_obj = bind_fixes(srv, rx, tx, state, s_obj, 2);
  t.assert_true(ok_obj);
  wl_req::req_fixes_ack_global_remove(s_obj.req, fixes_obj, s_obj.compositor, name);
  t.assert_true(harness::flush(srv, rx, tx, state, s_obj));
  harness::assert_error(t, srv, s_obj, fixes_obj, wl::DISPLAY_ERROR_INVALID_OBJECT);
  harness::close_session(t, srv, rx, tx, state, s_obj);
}

fn test_out_of_order_ack_and_disconnect_cleanup(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};

  // removing a dynamic global with zero live registries allocates no tombstone
  let n0 = core::FIRST_OUTPUT;
  core::report_output(srv, tx, state, n0, 640, 480);
  core::report_output(srv, tx, state, n0, 0, 0);
  t.assert_eq(0, state.live_removed_globals);
  t.assert_eq(0, state.live_registry_tombstones);

  // out-of-order acknowledgement of multiple removed globals retires both cleanly
  var a = harness::Session {};
  var b = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, a);
  harness::open_session(t, srv, rx, tx, state, b);
  let fixes_a, ok_a = bind_fixes(srv, rx, tx, state, a, 2);
  t.assert_true(ok_a);

  let n1 = n0 + 1;
  let n2 = n0 + 2;
  core::report_output(srv, tx, state, n1, 800, 600);
  core::report_output(srv, tx, state, n1, 0, 0);
  core::report_output(srv, tx, state, n2, 1024, 768);
  core::report_output(srv, tx, state, n2, 0, 0);
  t.assert_eq(2, state.live_removed_globals);
  t.assert_eq(4, state.live_registry_tombstones);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_true(harness::drain_outbound(srv, tx, b));

  // client A acknowledges out of order; client B disconnects without acknowledging either
  wl_req::req_fixes_ack_global_remove(a.req, fixes_a, a.registry, n2);
  wl_req::req_fixes_ack_global_remove(a.req, fixes_a, a.registry, n1);
  t.assert_true(harness::sync(srv, rx, tx, state, a));
  t.assert_eq(2, state.live_removed_globals);
  t.assert_eq(2, state.live_registry_tombstones);

  core::disconnect_client(srv, rx, tx, state, b.slot);
  t.assert_eq(0, state.live_removed_globals);
  t.assert_eq(0, state.live_registry_tombstones);

  // destroying a registry directly also retires tombstones waiting only on it
  let n3 = n0 + 3;
  core::report_output(srv, tx, state, n3, 1280, 720);
  core::report_output(srv, tx, state, n3, 0, 0);
  t.assert_eq(1, state.live_removed_globals);
  t.assert_eq(1, state.live_registry_tombstones);
  t.assert_true(harness::drain_outbound(srv, tx, a));

  wl_req::req_fixes_destroy_registry(a.req, fixes_a, a.registry);
  t.assert_true(harness::sync(srv, rx, tx, state, a));
  t.assert_eq(0, state.live_registries);
  t.assert_eq(0, state.live_removed_globals);
  t.assert_eq(0, state.live_registry_tombstones);
  harness::close_session(t, srv, rx, tx, state, a);
}
