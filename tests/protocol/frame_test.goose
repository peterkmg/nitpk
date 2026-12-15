// Delay an owned committed frame batch across real protocol teardown and wire ID reuse.
namespace frame_test;

import slice_pool;

import goosetest;
import src.core.dispatch;
import src.core.state;
import src.core.wl.frame;
import src.core.wl.surface;
import src.proto.wayland;
import src.runtime.event_loop;
import src.runtime.scheduler;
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
  batch: core::Handle,
  releases: i32 = 0,
}

// Consume the original use once even if delivery has lost authority.
//
// **Parameters**
//
// - `srv` — Wire server.
// - `tx` — Transmit byte pool.
// - `state` — Protocol state.
// - `held` — Original retained use and owned committed batch handle.
// - `time_ms` — Monotonic millisecond timestamp for callback completion.
fn deliver(srv: wire::Server&, tx: slice_pool<u8>&, state: core::State&, held: HeldFrame&, time_ms: u32) {
  guard held.releases == 0;

  let _ = core::complete_frame_batch(srv, tx, state, held.batch, time_ms);
  held.releases += 1;
}

// Pure-value metadata passed to reuse lifecycle helpers.
struct ReuseMeta {
  kind: Reuse,
  surf_id: u32,
  cb_id: u32,
}

// Ends the chosen lifetime (`Connection`, `Surface`, or `Callback`) before rebinding the same IDs.
//
// **Parameters**
//
// - `srv` — Wire server.
// - `rx` — Receive byte pool.
// - `tx` — Transmit byte pool.
// - `state` — Core protocol state.
// - `s` — Active synthetic session.
// - `meta` — Reuse variant and original object IDs.
//
// **Returns**
//
// `true` if the target lifetime ended with the expected protocol effects.
fn end_lifetime(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  s: harness::Session&,
  meta: ReuseMeta,
) -> bool {
  match meta.kind {
    Connection => {
      core::disconnect_client(srv, rx, tx, state, s.slot);
      return srv.live_clients == 0 && state.live_frame_batches == 1;
    },
    Surface => {
      wl_req::req_surface_destroy(s.req, meta.surf_id);
      if !harness::flush(srv, rx, tx, state, s) { return false; }
      return s.done_callbacks.len == 0
        && s.deleted_ids.len == 2
        && s.deleted_ids[0] == meta.cb_id
        && s.deleted_ids[1] == meta.surf_id
        && state.live_frame_batches == 1;
    },
    Callback => {
      if core::deliver_repaint_batches(srv, tx, state, 100) != 1 { return false; }
      if !harness::drain_outbound(srv, tx, s) { return false; }
      return s.done_callbacks.len == 1
        && s.done_callbacks[0] == meta.cb_id
        && s.done_timestamps[0] == 100
        && s.deleted_ids[0] == meta.cb_id
        && state.live_frame_batches == 0;
    },
  }
}

// Paired stale and current held batches verified together against an unrelated queued reply.
struct HeldPair {
  late: HeldFrame,
  current: HeldFrame,
  cb: u32,
}

// Verifies that delivering `pair.late` writes nothing, preserves `reply`, and leaves `pair.current` intact.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Wire server.
// - `tx` — Transmit byte pool.
// - `state` — Core protocol state.
// - `s` — Active synthetic session.
// - `pair` — Stale and current held frame batches plus reused callback ID.
fn verify_stale_and_current(
  t: goosetest::Test&,
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: core::State&,
  s: harness::Session&,
  pair: HeldPair&,
) {
  let objects = wire::object_count(srv);
  let other = pair.cb + 1;
  harness::track(s, other, harness::TrackKind.Callback);

  var reply: u8[>..] = [];
  t.assert_true(wl::send_callback_done(reply, other, 123));
  t.assert_true(wire::queue_bytes(tx, srv.clients[s.slot], reply));

  deliver(srv, tx, state, pair.late, 117);
  deliver(srv, tx, state, pair.late, 117);
  t.assert_eq(1, pair.late.releases);
  t.assert_eq(0, pair.current.releases);

  t.assert_eq(reply.len, io::pending_bytes(srv.clients[s.slot].send));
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
  t.assert_eq(objects, wire::object_count(srv));
  t.assert_eq(1, state.live_frame_batches);

  deliver(srv, tx, state, pair.current, 134);
  deliver(srv, tx, state, pair.current, 134);
  let again = core::complete_frame_batch(srv, tx, state, pair.current.batch, 134);
  t.assert_true(again == core::FrameDelivery.AlreadyRetired);

  t.assert_eq(1, pair.current.releases);
  t.assert_eq(0, state.live_frame_batches);
  t.assert_eq(objects - 1, wire::object_count(srv));

  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_false(s.has_error);
  t.assert_eq(1, s.done_callbacks.len);
  t.assert_eq(pair.cb, s.done_callbacks[0]);
  t.assert_eq(134, s.done_timestamps[0]);
  t.assert_eq(1, s.deleted_ids.len);
  t.assert_eq(pair.cb, s.deleted_ids[0]);
}

// Re-binds `surf` (when needed) and commits a fresh frame callback `cb`, returning its handle and batch.
//
// **Parameters**
//
// - `srv` — Wire server.
// - `rx` — Receive byte pool.
// - `tx` — Transmit byte pool.
// - `state` — Core protocol state.
// - `s` — Active synthetic session.
// - `meta` — Reuse variant and reused object IDs.
//
// **Returns**
//
// Replacement surface handle, new committed batch handle, and success flag.
fn rebind_and_commit(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  s: harness::Session&,
  meta: ReuseMeta,
) -> core::Handle, core::Handle, bool {
  harness::clear_events(s);
  harness::track(s, meta.cb_id, harness::TrackKind.Callback);
  if meta.kind != Reuse.Callback {
    wl_req::req_compositor_create_surface(s.req, s.compositor, meta.surf_id);
  }
  wl_req::req_surface_frame(s.req, meta.surf_id, meta.cb_id);
  wl_req::req_surface_commit(s.req, meta.surf_id);
  guard harness::flush(srv, rx, tx, state, s) && !s.has_error && s.done_callbacks.len == 0 else {
    return core::Handle {}, core::Handle {}, false;
  }

  let replacement, live = core::resolve_object(srv, state, s.slot, meta.surf_id, core::ObjectKind.Surface);
  guard live else { return core::Handle {}, core::Handle {}, false; }

  let next_batch, has_next = core::latest_frame_batch(state, replacement);
  return replacement, next_batch, has_next;
}

// Rebind the same client IDs after disconnect, surface destroy or callback completion.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `reuse` — Lifetime to end before delivering the held committed batch.
fn exercise_reuse(t: goosetest::Test&, reuse: Reuse) {
  var srv = wire::Server {};
  var state = core::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var s = harness::Session {};
  wire::set_manual_clock(srv, 100_000_000);
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let id = harness::alloc_id(s);
  let cb = harness::alloc_id(s);
  harness::track(s, cb, harness::TrackKind.Callback);
  wl_req::req_compositor_create_surface(s.req, s.compositor, id);
  wl_req::req_surface_frame(s.req, id, cb);
  wl_req::req_surface_commit(s.req, id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(0, s.done_callbacks.len);

  let original, found = core::resolve_object(srv, state, s.slot, id, core::ObjectKind.Surface);
  t.assert_true(found);
  let first_batch, has_first = core::latest_frame_batch(state, original);
  t.assert_true(has_first);
  let first_client_gen = srv.clients[s.slot].gen;
  if reuse != Reuse.Callback {
    t.assert_true(core::detach_frame_batch(state, first_batch));
  }

  let meta = ReuseMeta {
    kind: reuse,
    surf_id: id,
    cb_id: cb,
  };
  t.assert_true(end_lifetime(srv, rx, tx, state, s, meta));
  if reuse == Reuse.Connection {
    harness::open_session(t, srv, rx, tx, state, s);
    t.assert_ne(first_client_gen, srv.clients[s.slot].gen);
  }

  let replacement, next_batch, ok_rebind = rebind_and_commit(srv, rx, tx, state, s, meta);
  t.assert_true(ok_rebind);
  t.assert_eq(original.slot, replacement.slot);
  t.assert_eq(reuse == Reuse.Callback, core::same_handle(original, replacement));

  var pair = HeldPair {
    late: HeldFrame {
      batch: first_batch,
      ..
    },
    current: HeldFrame {
      batch: next_batch,
      ..
    },
    cb: cb,
  };
  verify_stale_and_current(t, srv, tx, state, s, pair);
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

fn test_hidden_completion_holds_later_repaint(t: goosetest::Test&) {
  var srv = wire::Server {};
  var state = core::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var rt = runtime::Loop {
    frame_interval_ns: 5_000_000,
    ..
  };
  var s = harness::Session {};
  wire::set_manual_clock(srv, 0);
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);
  defer runtime::retire_all_completions(state, rt);

  let surf = harness::alloc_id(s);
  let first = harness::alloc_id(s);
  let second = harness::alloc_id(s);
  harness::track(s, first, harness::TrackKind.Callback);
  harness::track(s, second, harness::TrackKind.Callback);
  wl_req::req_compositor_create_surface(s.req, s.compositor, surf);
  wl_req::req_surface_frame(s.req, surf, first);
  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  let h, found = core::resolve_object(srv, state, s.slot, surf, core::ObjectKind.Surface);
  t.assert_true(found);
  let batch, valid = core::latest_frame_batch(state, h);
  t.assert_true(valid);
  let _, scheduled = runtime::schedule_frame_completion(rt, state, batch, 10_000_000);
  t.assert_true(scheduled);
  let _, duplicate = runtime::schedule_frame_completion(rt, state, batch, 1);
  t.assert_false(duplicate);
  wl_req::req_surface_frame(s.req, surf, second);
  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  // a repaint on another surface cannot let the second callback overtake the first
  t.assert_eq(10, runtime::poll_timeout_ms(srv, state, rt));
  t.assert_eq(0, core::deliver_repaint_batches(srv, tx, state, 5));
  t.assert_true(core::set_surface_visible(state, h, false));
  wire::advance_clock(srv, 10_000_000);
  t.assert_true(runtime::tick(srv, rx, tx, state, rt));
  t.assert_eq(0, io::pending_bytes(srv.clients[s.slot].send));
  t.assert_eq(1, rt.stats.completions_retired);
  t.assert_false(core::detach_frame_batch(state, batch));
  t.assert_eq(-1, runtime::poll_timeout_ms(srv, state, rt));

  t.assert_true(core::set_surface_visible(state, h, true));
  t.assert_eq(5, runtime::poll_timeout_ms(srv, state, rt));
  wire::advance_clock(srv, 5_000_000);
  t.assert_true(runtime::tick(srv, rx, tx, state, rt));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(2, s.done_callbacks.len);
  t.assert_eq(first, s.done_callbacks[0]);
  t.assert_eq(second, s.done_callbacks[1]);
  t.assert_eq(0, state.live_frame_batches);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_heap_ties_rollover_and_clock_limits(t: goosetest::Test&) {
  var srv = wire::Server {};
  var state = core::State {};
  var rt = runtime::Loop {};
  wire::set_manual_clock(srv, 0);

  for i in runtime::MAX_COMPLETIONS {
    let due = (i * 13) % 17;
    let _, ok = runtime::schedule_completion(rt, runtime::CompletionKind.RetireOnly, due);
    t.assert_true(ok);
  }
  var prev = runtime::pop_next_completion(rt.completions);
  while rt.completions.len > 0 {
    let current = runtime::pop_next_completion(rt.completions);
    t.assert_true(prev.due_ns < current.due_ns || (prev.due_ns == current.due_ns && prev.id < current.id));
    prev = current;
  }

  const limit: i64 = 9_223_372_036_854_775_807;
  rt.next_completion_id = 0xFFFFFFFFFFFFFFFF;
  let last, accepted = runtime::schedule_completion(rt, runtime::CompletionKind.RetireOnly, limit);
  t.assert_true(accepted);
  t.assert_eq(0xFFFFFFFFFFFFFFFF, last);
  let _, wrapped = runtime::schedule_completion(rt, runtime::CompletionKind.RetireOnly, limit);
  t.assert_false(wrapped);
  t.assert_eq(runtime::MAX_EPOLL_TIMEOUT_MS, runtime::poll_timeout_ms(srv, state, rt));
  wire::advance_clock(srv, limit - 1);
  t.assert_eq(1, runtime::poll_timeout_ms(srv, state, rt));
  var client = wire::Client {};
  wire::arm_close_deadline(client, wire::now_ns(srv));
  t.assert_eq(limit, client.close_deadline_ns);
  wire::advance_clock(srv, 2);
  t.assert_eq(limit, wire::now_ns(srv));
  t.assert_eq(0, runtime::poll_timeout_ms(srv, state, rt));
  runtime::retire_all_completions(state, rt);
  let restarted, ok = runtime::schedule_completion(rt, runtime::CompletionKind.RetireOnly, limit);
  t.assert_true(ok);
  t.assert_eq(1, restarted);
  runtime::retire_all_completions(state, rt);
}

fn test_destroy_retires_mixed_batches_once(t: goosetest::Test&) {
  var srv = wire::Server {};
  var state = core::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var rt = runtime::Loop {};
  var s = harness::Session {};
  wire::set_manual_clock(srv, 0);
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);
  defer runtime::retire_all_completions(state, rt);

  let surf = harness::alloc_id(s);
  wl_req::req_compositor_create_surface(s.req, s.compositor, surf);
  for i in 5 {
    wl_req::req_surface_frame(s.req, surf, harness::alloc_id(s));
    if i < 4 { wl_req::req_surface_commit(s.req, surf); }
  }
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  let first_batch = state.frame_queue[0];
  let third_batch = state.frame_queue[2];
  let _, first = runtime::schedule_frame_completion(rt, state, first_batch, 10);
  let _, third = runtime::schedule_frame_completion(rt, state, third_batch, 20);
  t.assert_true(first);
  t.assert_true(third);
  wl_req::req_surface_destroy(s.req, surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(0, s.done_callbacks.len);
  t.assert_eq(6, s.deleted_ids.len);
  for i in 5 { t.assert_eq(surf + 1 + (i as u32), s.deleted_ids[i]); }
  t.assert_eq(surf, s.deleted_ids[5]);
  t.assert_eq(2, state.live_frame_batches);
  t.assert_false(core::is_set(state.frame_batches[first_batch.slot].prev));
  t.assert_false(core::is_set(state.frame_batches[first_batch.slot].next));
  t.assert_false(core::is_set(state.frame_batches[third_batch.slot].prev));
  t.assert_false(core::is_set(state.frame_batches[third_batch.slot].next));

  wire::advance_clock(srv, 20);
  t.assert_true(runtime::tick(srv, rx, tx, state, rt));
  t.assert_eq(2, rt.stats.completions_stale);
  t.assert_eq(0, io::pending_bytes(srv.clients[s.slot].send));
  harness::close_session(t, srv, rx, tx, state, s);
}
