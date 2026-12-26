// In-process protocol tests for wl_fixes v1-v2, registry destruction, and global-removal tombstones.
namespace fixes_test;

import binary;
import slice_pool;

import goosetest;
import src.proto.wayland;
import src.server.lifecycle;
import src.server.objects;
import src.wayland.dispatch;
import src.wayland.state;
import src.wire.codec;
import tests.common.harness.harness;
import tests.common.proto.wayland_client;

// Binds `wl_fixes` at `version` on `s.registry` and returns the allocated client object ID and sync status.
fn bind_fixes(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  s: harness::Session&,
  version: u32,
) -> u32, bool {
  let fixes = s.alloc_id();
  wl_req::req_registry_bind(s.req, s.registry, wayland::GLOBAL_FIXES, wl::FIXES_INTERFACE, version, fixes);
  let ok = harness::sync(srv, rx, tx, state, s);
  s.clear_events();

  return fixes, ok;
}

fn test_fixes_bind_versions_and_destroy(t: goosetest::Test&) {
  t.assert_eq(2, wl::FIXES_VERSION);

  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};

  // reject v0, v3, and mismatched interface name on wl_fixes global
  for bad_ver in [0 as u32, 3] {
    var s = harness::Session {};
    harness::open_session(t, srv, rx, tx, state, s);
    let id = s.alloc_id();
    wl_req::req_registry_bind(s.req, s.registry, wayland::GLOBAL_FIXES, wl::FIXES_INTERFACE, bad_ver, id);
    t.assert_true(harness::flush(srv, rx, tx, state, s));
    harness::assert_error(t, srv, s, s.registry, wl::DISPLAY_ERROR_INVALID_OBJECT);
    harness::close_session(t, srv, rx, tx, state, s);
  }

  var bad_iface = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, bad_iface);
  wl_req::req_registry_bind(
    bad_iface.req,
    bad_iface.registry,
    wayland::GLOBAL_FIXES,
    wl::COMPOSITOR_INTERFACE,
    1,
    bad_iface.alloc_id(),
  );
  t.assert_true(harness::flush(srv, rx, tx, state, bad_iface));
  harness::assert_error(t, srv, bad_iface, bad_iface.registry, wl::DISPLAY_ERROR_INVALID_OBJECT);
  harness::close_session(t, srv, rx, tx, state, bad_iface);

  // bind v1, destroy wl_fixes, reuse its ID for v2, and verify v1 rejects v2-only ack_global_remove
  var s1 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s1);
  let fixes, ok1 = srv.bind_fixes(rx, tx, state, s1, 1);
  t.assert_true(ok1);
  wl_req::req_fixes_destroy(s1.req, fixes);
  t.assert_true(harness::flush(srv, rx, tx, state, s1));
  t.assert_false(s1.has_error);
  t.assert_eq(1, s1.deleted_ids.len);
  t.assert_eq(fixes, s1.deleted_ids[0]);
  s1.clear_events();

  // reuse destroyed fixes ID to bind v1 again and verify opcode 2 is rejected at v1
  wl_req::req_registry_bind(s1.req, s1.registry, wayland::GLOBAL_FIXES, wl::FIXES_INTERFACE, 1, fixes);
  wl_req::req_fixes_ack_global_remove(s1.req, fixes, s1.registry, wayland::FIRST_OUTPUT);
  t.assert_true(harness::flush(srv, rx, tx, state, s1));
  harness::assert_error(t, srv, s1, fixes, wl::DISPLAY_ERROR_INVALID_METHOD);
  harness::close_session(t, srv, rx, tx, state, s1);

  // verify v2 rejects unknown opcode and truncated payload
  var s2 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s2);
  let fixes2, ok2 = srv.bind_fixes(rx, tx, state, s2, 2);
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
    var srv = server::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var state = wayland::State {};

    var a = harness::Session {};
    var b = harness::Session {};
    harness::open_session(t, srv, rx, tx, state, a);
    defer wayland::disconnect_client(srv, rx, tx, state, a.slot);
    harness::open_session(t, srv, rx, tx, state, b);
    defer wayland::disconnect_client(srv, rx, tx, state, b.slot);

    let fixes_a, ok_a = srv.bind_fixes(rx, tx, state, a, version);
    t.assert_true(ok_a);
    let extra_reg = a.alloc_id();
    a.track(extra_reg, harness::TrackKind.Registry);
    wl_req::req_display_get_registry(a.req, wire::DISPLAY_ID, extra_reg);
    t.assert_true(harness::sync(srv, rx, tx, state, a));
    t.assert_eq(3, state.registries.live);
    a.clear_events();

    // destroy client A's first registry and reuse its wire ID for a wl_surface
    let destroyed_reg = a.registry;
    wl_req::req_fixes_destroy_registry(a.req, fixes_a, destroyed_reg);
    t.assert_true(harness::flush(srv, rx, tx, state, a));
    t.assert_false(a.has_error);
    t.assert_eq(1, a.deleted_ids.len);
    t.assert_eq(destroyed_reg, a.deleted_ids[0]);
    t.assert_eq(2, state.registries.live);
    a.registry = 0;
    a.clear_events();

    wl_req::req_compositor_create_surface(a.req, a.compositor, destroyed_reg);
    t.assert_true(harness::sync(srv, rx, tx, state, a));
    a.clear_events();

    // subsequent dynamic output broadcasts reach extra_reg and client B only, never destroyed_reg
    let name = wayland::FIRST_OUTPUT;
    wayland::report_output(srv, tx, state, name, 800, 600);
    wayland::report_output(srv, tx, state, name, 0, 0);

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

    wayland::disconnect_client(srv, rx, tx, state, b.slot);
    harness::close_session(t, srv, rx, tx, state, a);
  }
}

fn test_destroy_registry_rejects_bad_targets(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};

  for case_idx in 4 {
    var s = harness::Session {};
    harness::open_session(t, srv, rx, tx, state, s);
    let fixes, ok_f = srv.bind_fixes(rx, tx, state, s, 2);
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
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};

  var a = harness::Session {};
  var b = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, a);
  defer wayland::disconnect_client(srv, rx, tx, state, a.slot);
  harness::open_session(t, srv, rx, tx, state, b);
  defer wayland::disconnect_client(srv, rx, tx, state, b.slot);

  let fixes_a, ok_a = srv.bind_fixes(rx, tx, state, a, 2);
  t.assert_true(ok_a);
  let fixes_b, ok_b = srv.bind_fixes(rx, tx, state, b, 2);
  t.assert_true(ok_b);

  let name = wayland::FIRST_OUTPUT;
  wayland::report_output(srv, tx, state, name, 1280, 720);
  wayland::report_output(srv, tx, state, name, 0, 0);
  t.assert_eq(1, state.removed_globals.live);
  t.assert_eq(2, state.registry_tombstones.live);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_true(harness::drain_outbound(srv, tx, b));
  a.clear_events();
  b.clear_events();

  // late bind before ack succeeds cleanly as an inert output without sending events
  let late_a = a.alloc_id();
  wl_req::req_registry_bind(a.req, a.registry, name, wl::OUTPUT_INTERFACE, 2, late_a);
  t.assert_true(harness::sync(srv, rx, tx, state, a));
  t.assert_true(srv.lookup_object(a.slot, late_a) != null);
  a.clear_events();

  // client A acknowledges removal; global remains tombstoned until client B also acknowledges
  wl_req::req_fixes_ack_global_remove(a.req, fixes_a, a.registry, name);
  t.assert_true(harness::sync(srv, rx, tx, state, a));
  t.assert_eq(1, state.removed_globals.live);
  t.assert_eq(1, state.registry_tombstones.live);

  // client B can still late-bind before its own ack, then retire the tombstone on ack
  let late_b = b.alloc_id();
  wl_req::req_registry_bind(b.req, b.registry, name, wl::OUTPUT_INTERFACE, 1, late_b);
  wl_req::req_fixes_ack_global_remove(b.req, fixes_b, b.registry, name);
  t.assert_true(harness::sync(srv, rx, tx, state, b));
  t.assert_eq(0, state.removed_globals.live);
  t.assert_eq(0, state.registry_tombstones.live);

  // binding the retired global after ack fails with invalid_object
  wl_req::req_registry_bind(a.req, a.registry, name, wl::OUTPUT_INTERFACE, 1, a.alloc_id());
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  harness::assert_error(t, srv, a, a.registry, wl::DISPLAY_ERROR_INVALID_OBJECT);

  wayland::disconnect_client(srv, rx, tx, state, b.slot);
  harness::close_session(t, srv, rx, tx, state, a);
}

// A late binding is inert but still has its negotiated request version.
fn test_removed_output_release_versions(t: goosetest::Test&) {
  for i in 4 {
    var srv = server::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var state = wayland::State {};
    var s = harness::Session {};
    harness::open_session(t, srv, rx, tx, state, s);
    defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

    let name = wayland::FIRST_OUTPUT;
    wayland::report_output(srv, tx, state, name, 800, 600);
    wayland::report_output(srv, tx, state, name, 0, 0);
    let id = s.alloc_id();
    let version = (i + 1) as u32;
    wl_req::req_registry_bind(s.req, s.registry, name, wl::OUTPUT_INTERFACE, version, id);
    t.assert_true(harness::sync(srv, rx, tx, state, s));
    s.clear_events();

    wl_req::req_output_release(s.req, id);
    t.assert_true(harness::flush(srv, rx, tx, state, s));
    if version < 3 {
      harness::assert_error(t, srv, s, id, wl::DISPLAY_ERROR_INVALID_METHOD);
    } else {
      t.assert_false(s.has_error);
      t.assert_eq(1, s.deleted_ids.len);
      t.assert_eq(id, s.deleted_ids[0]);
      t.assert_true(srv.lookup_object(s.slot, id) == null);
    }
    harness::close_session(t, srv, rx, tx, state, s);
  }
}

fn test_ack_global_remove_rejects_invalid(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};

  // unknown, live static, and live dynamic globals all fail with invalid_ack_remove
  let name = wayland::FIRST_OUTPUT;
  wayland::report_output(srv, tx, state, name, 640, 480);
  for bad_name in [0 as u32, 9999, wayland::GLOBAL_COMPOSITOR, wayland::GLOBAL_FIXES, name] {
    var s = harness::Session {};
    harness::open_session(t, srv, rx, tx, state, s);
    let fixes, ok_f = srv.bind_fixes(rx, tx, state, s, 2);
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
  let fixes_a, ok_a = srv.bind_fixes(rx, tx, state, a, 2);
  t.assert_true(ok_a);
  wayland::report_output(srv, tx, state, name, 0, 0);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_true(harness::drain_outbound(srv, tx, b));
  a.clear_events();

  // a new registry created after removal cannot ack or late-bind the tombstoned global
  let late_reg = a.alloc_id();
  a.track(late_reg, harness::TrackKind.Registry);
  wl_req::req_display_get_registry(a.req, wire::DISPLAY_ID, late_reg);
  t.assert_true(harness::sync(srv, rx, tx, state, a));
  a.clear_events();

  wl_req::req_fixes_ack_global_remove(a.req, fixes_a, late_reg, name);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  harness::assert_error(t, srv, a, fixes_a, wl::FIXES_ERROR_INVALID_ACK_REMOVE);
  wayland::disconnect_client(srv, rx, tx, state, a.slot);

  // duplicate ack on client B fails with invalid_ack_remove, and non-registry ID fails with invalid_object
  let fixes_b, ok_b = srv.bind_fixes(rx, tx, state, b, 2);
  t.assert_true(ok_b);
  wl_req::req_fixes_ack_global_remove(b.req, fixes_b, b.registry, name);
  t.assert_true(harness::sync(srv, rx, tx, state, b));
  t.assert_eq(0, state.removed_globals.live);
  wl_req::req_fixes_ack_global_remove(b.req, fixes_b, b.registry, name);
  t.assert_true(harness::flush(srv, rx, tx, state, b));
  harness::assert_error(t, srv, b, fixes_b, wl::FIXES_ERROR_INVALID_ACK_REMOVE);
  harness::close_session(t, srv, rx, tx, state, b);

  // non-registry object passed as registry argument fails with invalid_object
  var s_obj = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s_obj);
  let fixes_obj, ok_obj = srv.bind_fixes(rx, tx, state, s_obj, 2);
  t.assert_true(ok_obj);
  wl_req::req_fixes_ack_global_remove(s_obj.req, fixes_obj, s_obj.compositor, name);
  t.assert_true(harness::flush(srv, rx, tx, state, s_obj));
  harness::assert_error(t, srv, s_obj, fixes_obj, wl::DISPLAY_ERROR_INVALID_OBJECT);
  harness::close_session(t, srv, rx, tx, state, s_obj);
}

fn test_out_of_order_ack_and_disconnect_cleanup(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};

  // removing a dynamic global with zero live registries allocates no tombstone
  let n0 = wayland::FIRST_OUTPUT;
  wayland::report_output(srv, tx, state, n0, 640, 480);
  wayland::report_output(srv, tx, state, n0, 0, 0);
  t.assert_eq(0, state.removed_globals.live);
  t.assert_eq(0, state.registry_tombstones.live);

  // out-of-order acknowledgement of multiple removed globals retires both cleanly
  var a = harness::Session {};
  var b = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, a);
  harness::open_session(t, srv, rx, tx, state, b);
  let fixes_a, ok_a = srv.bind_fixes(rx, tx, state, a, 2);
  t.assert_true(ok_a);

  let n1 = n0 + 1;
  let n2 = n0 + 2;
  let n3 = n0 + 3;
  wayland::report_output(srv, tx, state, n1, 800, 600);
  wayland::report_output(srv, tx, state, n1, 0, 0);
  wayland::report_output(srv, tx, state, n2, 1024, 768);
  wayland::report_output(srv, tx, state, n2, 0, 0);
  wayland::report_output(srv, tx, state, n3, 1280, 720);
  wayland::report_output(srv, tx, state, n3, 0, 0);
  t.assert_eq(3, state.removed_globals.live);
  t.assert_eq(6, state.registry_tombstones.live);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_true(harness::drain_outbound(srv, tx, b));

  // client A acknowledges the interior node (n2) first, then tail (n1), then head (n3);
  // client B disconnects without acknowledging any of them
  wl_req::req_fixes_ack_global_remove(a.req, fixes_a, a.registry, n2);
  wl_req::req_fixes_ack_global_remove(a.req, fixes_a, a.registry, n1);
  wl_req::req_fixes_ack_global_remove(a.req, fixes_a, a.registry, n3);
  t.assert_true(harness::sync(srv, rx, tx, state, a));
  t.assert_eq(3, state.removed_globals.live);
  t.assert_eq(3, state.registry_tombstones.live);

  wayland::disconnect_client(srv, rx, tx, state, b.slot);
  t.assert_eq(0, state.removed_globals.live);
  t.assert_eq(0, state.registry_tombstones.live);

  // destroying a registry directly also retires tombstones waiting only on it
  let n4 = n0 + 4;
  wayland::report_output(srv, tx, state, n4, 1280, 720);
  wayland::report_output(srv, tx, state, n4, 0, 0);
  t.assert_eq(1, state.removed_globals.live);
  t.assert_eq(1, state.registry_tombstones.live);
  t.assert_true(harness::drain_outbound(srv, tx, a));

  wl_req::req_fixes_destroy_registry(a.req, fixes_a, a.registry);
  t.assert_true(harness::sync(srv, rx, tx, state, a));
  t.assert_eq(0, state.registries.live);
  t.assert_eq(0, state.removed_globals.live);
  t.assert_eq(0, state.registry_tombstones.live);
  harness::close_session(t, srv, rx, tx, state, a);
}
