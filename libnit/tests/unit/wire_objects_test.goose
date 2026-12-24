// Unit tests for wire object table bounds, ID reuse, and O(1) swap-remove integrity.
namespace wire_objects_test;

import slice_pool;

import goosetest;
import src.proto.wayland;
import src.server.client;
import src.server.lifecycle;
import src.server.objects;
import src.wayland.dispatch;
import src.wayland.state;
import src.wire.codec;
import tests.common.harness.harness;

fn test_handle_presence_and_liveness(t: goosetest::Test&) {
  var state = wayland::State {};
  let unset = ds::Handle { slot: 0, gen: 0 };
  let live = ds::Handle { slot: 0, gen: 2 };
  let stale = ds::Handle { slot: 0, gen: 1 };
  let negative = ds::Handle { slot: -1, gen: 2 };
  let out_of_range = ds::Handle { slot: 1, gen: 2 };

  state.surfaces.items.push(wayland::Surface { active: true, gen: 2, .. });

  t.assert_false(unset.is_set());
  t.assert_false(unset.same_handle(unset));
  t.assert_true(stale.is_set());
  t.assert_false(state.surfaces.is_live(stale));
  t.assert_false(state.surfaces.is_live(negative));
  t.assert_false(state.surfaces.is_live(out_of_range));
  t.assert_true(state.surfaces.is_live(live));

  t.assert_true(state.surfaces.live_slot(unset) == null);
  t.assert_true(state.surfaces.live_slot(stale) == null);
  t.assert_true(state.surfaces.live_slot(negative) == null);
  t.assert_true(state.surfaces.live_slot(out_of_range) == null);

  let found = state.surfaces.live_slot(live);
  t.assert_true(found != null);
  if found {
    found.commit_seq = 7;
    found.active = false;
  }

  t.assert_eq(7, state.surfaces.items[0].commit_seq);
  t.assert_false(state.surfaces.is_live(live));
  t.assert_true(state.surfaces.live_slot(live) == null);
}

fn test_live_client_lookup(t: goosetest::Test&) {
  var srv = server::Server {};
  srv.clients.push(server::Client { active: true, gen: 3, fd: -1, .. });

  t.assert_true(srv.live_client(-1, 3) == null);
  t.assert_true(srv.live_client(1, 3) == null);
  t.assert_true(srv.live_client(0, 0) == null);
  t.assert_true(srv.live_client(0, 2) == null);

  let client = srv.live_client(0, 3);
  t.assert_true(client != null);
  if client {
    client.closing = true;
    client.active = false;
  }

  t.assert_true(srv.clients[0].closing);
  t.assert_true(srv.live_client(0, 3) == null);
}

fn test_bind_object_validation_and_reuse(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var s = harness::Session {};
  harness::attach_client(srv, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  // reject ID 0, ID 1 (wl_display) and server-range IDs
  t.assert_false(srv.bind_object(tx, s.slot, 0, server::Object.Callback, 1));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_true(s.has_error);
  t.assert_eq(wl::DISPLAY_ERROR_INVALID_OBJECT, s.error_code);

  // reset closing flag on fresh client to test skipped ID and duplicate ID independently
  wayland::disconnect_client(srv, rx, tx, state, s.slot);
  harness::attach_client(srv, s);

  // skipped ID 3 when next_client_id is 2 fails
  t.assert_false(srv.bind_object(tx, s.slot, 3, server::Object.Callback, 1));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(wl::DISPLAY_ERROR_INVALID_OBJECT, s.error_code);

  wayland::disconnect_client(srv, rx, tx, state, s.slot);
  harness::attach_client(srv, s);

  // server-allocated range (> MAX_CLIENT_ID) fails
  t.assert_false(srv.bind_object(tx, s.slot, 0xFF000000, server::Object.Callback, 1));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(wl::DISPLAY_ERROR_INVALID_OBJECT, s.error_code);

  wayland::disconnect_client(srv, rx, tx, state, s.slot);
  harness::attach_client(srv, s);

  // valid sequential bind, duplicate bind rejection, and reuse after destroy
  t.assert_true(srv.bind_object(tx, s.slot, 2, server::Object.Callback, 1));
  t.assert_true(srv.bind_object(tx, s.slot, 3, server::Object.Callback, 1));
  srv.destroy_object(tx, s.slot, 2, true);
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(1, s.deleted_ids.len);
  t.assert_eq(2, s.deleted_ids[0]);

  // reusing deleted ID 2 is valid while next_client_id is 4
  t.assert_true(srv.bind_object(tx, s.slot, 2, server::Object.Callback, 1));

  // duplicate live ID 2 fails
  t.assert_false(srv.bind_object(tx, s.slot, 2, server::Object.Callback, 1));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(wl::DISPLAY_ERROR_INVALID_OBJECT, s.error_code);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_destroy_object_swap_remove_integrity(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var s = harness::Session {};
  harness::attach_client(srv, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  for id in [2 as u32, 3, 4, 5] {
    t.assert_true(srv.bind_object(tx, s.slot, id, server::Object.Callback, 1));
  }
  t.assert_eq(5, srv.object_count());

  // destroy middle element (ID 3): last element (ID 5) swaps into its owned_idx slot
  srv.destroy_object(tx, s.slot, 3, false);
  t.assert_eq(4, srv.object_count());
  let entry5 = srv.lookup_object(s.slot, 5);
  t.assert_true(entry5 != null);
  if entry5 {
    t.assert_eq(5, srv.clients[s.slot].owned_ids[entry5.owned_idx]);
  }

  // destroy swapped element (ID 5), then remaining IDs 2 and 4
  srv.destroy_object(tx, s.slot, 5, false);
  srv.destroy_object(tx, s.slot, 2, false);
  srv.destroy_object(tx, s.slot, 4, false);
  t.assert_eq(1, srv.object_count());
  t.assert_eq(1, srv.clients[s.slot].owned_ids.len);
  t.assert_eq(wire::DISPLAY_ID, srv.clients[s.slot].owned_ids[0]);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_bind_object_enforces_max_client_objs(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var s = harness::Session {};
  harness::attach_client(srv, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  // the display already occupies one of the MAX_CLIENT_OBJS slots
  var id: u32 = 2;
  while srv.clients[s.slot].live_objects < server::MAX_CLIENT_OBJS {
    t.assert_true(srv.bind_object(tx, s.slot, id, server::Object.Callback, 1));
    id += 1;
  }

  t.assert_false(srv.bind_object(tx, s.slot, id, server::Object.Callback, 1));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_true(s.has_error);
  t.assert_eq(wl::DISPLAY_ERROR_NO_MEMORY, s.error_code);
  harness::close_session(t, srv, rx, tx, state, s);
}
