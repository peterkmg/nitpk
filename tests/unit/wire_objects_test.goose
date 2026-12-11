// Unit tests for wire object table bounds, ID reuse, and O(1) swap-remove integrity.
namespace wire_objects_test;

import slice_pool;

import goosetest;
import src.core.dispatch;
import src.core.state;
import src.proto.wayland;
import src.wire.client;
import src.wire.codec;
import src.wire.objects;
import src.wire.server;
import tests.common.harness;

fn test_bind_object_validation_and_reuse(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var s = harness::Session {};
  harness::attach_client(srv, s);
  defer core::teardown_client(srv, rx, tx, state, s.slot);

  // ID 0, ID 1 (wl_display), and server-range IDs are rejected
  t.assert_false(wire::bind_object(srv, tx, s.slot, 0, wire::Object.Callback, 1));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_true(s.has_error);
  t.assert_eq(wl::DISPLAY_ERROR_INVALID_OBJECT, s.error_code);

  // reset closing flag on fresh client to test skipped ID and duplicate ID independently
  core::teardown_client(srv, rx, tx, state, s.slot);
  harness::attach_client(srv, s);

  // skipped ID 3 when next_client_id is 2 fails
  t.assert_false(wire::bind_object(srv, tx, s.slot, 3, wire::Object.Callback, 1));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(wl::DISPLAY_ERROR_INVALID_OBJECT, s.error_code);

  core::teardown_client(srv, rx, tx, state, s.slot);
  harness::attach_client(srv, s);

  // server-allocated range (> MAX_CLIENT_ID) fails
  t.assert_false(wire::bind_object(srv, tx, s.slot, 0xFF000000, wire::Object.Callback, 1));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(wl::DISPLAY_ERROR_INVALID_OBJECT, s.error_code);

  core::teardown_client(srv, rx, tx, state, s.slot);
  harness::attach_client(srv, s);

  // valid sequential bind, duplicate bind rejection, and reuse after destroy
  t.assert_true(wire::bind_object(srv, tx, s.slot, 2, wire::Object.Callback, 1));
  t.assert_true(wire::bind_object(srv, tx, s.slot, 3, wire::Object.Callback, 1));
  wire::destroy_object(srv, tx, s.slot, 2, true);
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(1, s.deleted_ids.len);
  t.assert_eq(2, s.deleted_ids[0]);

  // reusing deleted ID 2 is valid while next_client_id is 4
  t.assert_true(wire::bind_object(srv, tx, s.slot, 2, wire::Object.Callback, 1));

  // duplicate live ID 2 fails
  t.assert_false(wire::bind_object(srv, tx, s.slot, 2, wire::Object.Callback, 1));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(wl::DISPLAY_ERROR_INVALID_OBJECT, s.error_code);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_destroy_object_swap_remove_integrity(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var s = harness::Session {};
  harness::attach_client(srv, s);
  defer core::teardown_client(srv, rx, tx, state, s.slot);

  for id in[2 as u32, 3, 4, 5] {
    t.assert_true(wire::bind_object(srv, tx, s.slot, id, wire::Object.Callback, 1));
  }
  t.assert_eq(5, wire::live_wire_object_count(srv));

  // destroy middle element (ID 3): last element (ID 5) swaps into its owned_idx slot
  wire::destroy_object(srv, tx, s.slot, 3, false);
  t.assert_eq(4, wire::live_wire_object_count(srv));
  let entry5 = wire::lookup_object(srv, s.slot, 5);
  t.assert_true(entry5 != null);
  if entry5 {
    t.assert_eq(5, srv.clients[s.slot].owned_ids[entry5.owned_idx]);
  }

  // destroy swapped element (ID 5), then remaining IDs 2 and 4
  wire::destroy_object(srv, tx, s.slot, 5, false);
  wire::destroy_object(srv, tx, s.slot, 2, false);
  wire::destroy_object(srv, tx, s.slot, 4, false);
  t.assert_eq(1, wire::live_wire_object_count(srv));
  t.assert_eq(1, srv.clients[s.slot].owned_ids.len);
  t.assert_eq(wire::DISPLAY_ID, srv.clients[s.slot].owned_ids[0]);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_bind_object_enforces_max_client_objs(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var s = harness::Session {};
  harness::attach_client(srv, s);
  defer core::teardown_client(srv, rx, tx, state, s.slot);

  // ID 1 (wl_display) already occupies 1 of MAX_CLIENT_OBJS slots
  var id: u32 = 2;
  while srv.clients[s.slot].live_objects < wire::MAX_CLIENT_OBJS {
    t.assert_true(wire::bind_object(srv, tx, s.slot, id, wire::Object.Callback, 1));
    id += 1;
  }

  t.assert_false(wire::bind_object(srv, tx, s.slot, id, wire::Object.Callback, 1));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_true(s.has_error);
  t.assert_eq(wl::DISPLAY_ERROR_NO_MEMORY, s.error_code);
  harness::close_session(t, srv, rx, tx, state, s);
}
