// Delay a captured frame across real protocol teardown and wire ID reuse.
namespace frame_test;

import slice_pool;

import goosetest;
import src.core.dispatch;
import src.core.state;
import src.core.wl.surface;
import src.proto.wayland;
import src.wire.client;
import src.wire.objects;
import src.wire.server;
import tests.common.events;
import tests.common.harness;
import tests.common.proto.wayland_client;

enum Reuse {
  Connection,
  Surface,
  Callback,
}

// Stand in for a retained use owned by a submission independently of its target.
struct HeldFrame {
  batch: core::FrameBatch,
  releases: i32 = 0,
}

// Consume the original use once even if delivery has lost authority.
//
// **Parameters**
//
// - `srv` — Wire server.
// - `tx` — Transmit byte pool.
// - `state` — Protocol state.
// - `held` — Original retained use and callback authority.
fn deliver(srv: wire::Server&, tx: slice_pool<u8>&, state: core::State&, held: HeldFrame&) {
  guard held.releases == 0;

  core::complete_frame(srv, tx, state, held.batch);
  held.releases += 1;
}

// Rebind the same client IDs after disconnect, delete_id or callback completion.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `reuse` — Lifetime to end before delivering the held frame.
fn exercise_reuse(t: goosetest::Test&, reuse: Reuse) {
  var srv = wire::Server {};
  var state = core::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::teardown_client(srv, rx, tx, state, s.slot);

  let id = harness::alloc_id(s);
  let cb = harness::alloc_id(s);
  harness::track(s, cb, harness::TrackKind.Callback);
  wl_req::req_compositor_create_surface(s.req, s.compositor, id);
  wl_req::req_surface_frame(s.req, id, cb);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  let original, found = core::resolve_object(srv, state, s.slot, id, core::ObjectKind.Surface);
  t.assert_true(found);

  var late = HeldFrame {
    batch: core::frame_batch(srv, state, original),
    ..
  };

  match reuse {
    Connection => {
      harness::close_session(t, srv, rx, tx, state, s);
      harness::open_session(t, srv, rx, tx, state, s);

      t.assert_ne(late.batch.client.gen, srv.clients[s.slot].gen);
    },
    Surface => {
      wl_req::req_surface_destroy(s.req, id);
      t.assert_true(harness::flush(srv, rx, tx, state, s));

      t.assert_eq(0, s.done_callbacks.len);
      t.assert_eq(2, s.deleted_ids.len);
      t.assert_eq(cb, s.deleted_ids[0]);
      t.assert_eq(id, s.deleted_ids[1]);
    },
    Callback => {
      wl_req::req_surface_commit(s.req, id);
      t.assert_true(harness::flush(srv, rx, tx, state, s));

      t.assert_eq(1, s.done_callbacks.len);
      t.assert_eq(cb, s.done_callbacks[0]);
      t.assert_eq(cb, s.deleted_ids[0]);
    },
  }

  harness::clear_events(s);
  harness::track(s, cb, harness::TrackKind.Callback);

  if reuse != Reuse.Callback {
    wl_req::req_compositor_create_surface(s.req, s.compositor, id);
  }

  wl_req::req_surface_frame(s.req, id, cb);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_false(s.has_error);

  let replacement, live = core::resolve_object(srv, state, s.slot, id, core::ObjectKind.Surface);
  t.assert_true(live);

  var current = HeldFrame {
    batch: core::frame_batch(srv, state, replacement),
    ..
  };

  t.assert_eq(late.batch.client.slot, s.slot);
  t.assert_eq(original.slot, replacement.slot);
  t.assert_eq(reuse == Reuse.Callback, core::same_handle(original, replacement));
  t.assert_eq(reuse != Reuse.Connection, core::same_handle(late.batch.client, current.batch.client));

  let objects = wire::live_wire_object_count(srv);

  // leave an unrelated reply queued so truncation and overwrites are visible.
  let other = cb + 1;
  harness::track(s, other, harness::TrackKind.Callback);

  var reply: u8[>..] = [];
  t.assert_true(wl::send_callback_done(reply, other, 123));
  t.assert_true(wire::queue_bytes(tx, srv.clients[s.slot], reply));

  deliver(srv, tx, state, late);
  deliver(srv, tx, state, late);

  if reuse == Reuse.Connection {
    // isolate the client check even though both generations changed together.
    var stale_client = current.batch;
    stale_client.client = late.batch.client;
    core::complete_frame(srv, tx, state, stale_client);
  }

  t.assert_eq(1, late.releases);
  t.assert_eq(0, current.releases);

  t.assert_eq(reply.len, wire::send_pending(srv.clients[s.slot]));
  let send = srv.clients[s.slot].send;
  for byte, i in reply {
    t.assert_eq(byte, tx.items[send.off + send.head + i]);
  }

  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(1, s.done_callbacks.len);
  t.assert_eq(other, s.done_callbacks[0]);
  harness::clear_events(s);

  t.assert_eq(0, srv.out_buf.len);
  t.assert_false(srv.clients[s.slot].closing);
  t.assert_eq(objects, wire::live_wire_object_count(srv));

  t.assert_true(core::has_slot(state.surfaces, replacement));
  t.assert_eq(1, state.surfaces[replacement.slot].pending_frame_cbs.len);
  t.assert_eq(cb, state.surfaces[replacement.slot].pending_frame_cbs[0]);

  deliver(srv, tx, state, current);
  deliver(srv, tx, state, current);
  core::complete_frame(srv, tx, state, current.batch);

  t.assert_eq(1, current.releases);
  t.assert_eq(0, state.surfaces[replacement.slot].pending_frame_cbs.len);
  t.assert_eq(objects - 1, wire::live_wire_object_count(srv));

  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_false(s.has_error);
  t.assert_eq(1, s.done_callbacks.len);
  t.assert_eq(cb, s.done_callbacks[0]);
  t.assert_eq(1, s.deleted_ids.len);
  t.assert_eq(cb, s.deleted_ids[0]);

  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_frame_after_client_reuse(t: goosetest::Test&) {
  exercise_reuse(t, Reuse.Connection);
}

fn test_frame_after_surface_reuse(t: goosetest::Test&) {
  exercise_reuse(t, Reuse.Surface);
}

fn test_frame_after_callback_reuse(t: goosetest::Test&) {
  exercise_reuse(t, Reuse.Callback);
}
