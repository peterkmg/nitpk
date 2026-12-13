// Deterministic controllable-clock tests for output repaint pacing, visibility holding, and completions.
namespace pacing_test;

import slice_pool;

import goosetest;
import native.linux;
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

fn test_commit_alone_and_sync_independent(t: goosetest::Test&) {
  var srv = wire::Server {};
  var state = core::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var rt = runtime::Loop {
    frame_interval_ns: 16_000_000,
    ..
  };
  var s = harness::Session {};

  wire::set_manual_clock(srv, 1_000_000_000);
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::teardown_client(srv, rx, tx, state, s.slot);

  t.assert_eq(-1, runtime::compute_timeout_ms(srv, state, rt));

  let surf = harness::alloc_id(s);
  let cb1 = harness::alloc_id(s);
  let cb2 = harness::alloc_id(s);
  let cb3 = harness::alloc_id(s);
  harness::track(s, cb1, harness::TrackKind.Callback);
  harness::track(s, cb2, harness::TrackKind.Callback);
  harness::track(s, cb3, harness::TrackKind.Callback);

  // commit 1 has two callbacks; commit 2 is a callback-only commit
  wl_req::req_compositor_create_surface(s.req, s.compositor, surf);
  wl_req::req_surface_frame(s.req, surf, cb1);
  wl_req::req_surface_frame(s.req, surf, cb2);
  wl_req::req_surface_commit(s.req, surf);
  wl_req::req_surface_frame(s.req, surf, cb3);
  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::sync(srv, rx, tx, state, s));

  // display.sync completed while none of the committed frame callbacks fired
  t.assert_eq(1, s.done_callbacks.len);
  t.assert_ne(cb1, s.done_callbacks[0]);
  t.assert_eq(2, state.live_frame_batches);
  harness::clear_events(s);

  t.assert_eq(16, runtime::compute_timeout_ms(srv, state, rt));
  wire::advance_clock(srv, 15_000_000);
  t.assert_eq(1, runtime::compute_timeout_ms(srv, state, rt));
  t.assert_false(runtime::tick_manual(srv, rx, tx, state, rt));

  wire::advance_clock(srv, 1_000_000);
  t.assert_true(runtime::tick_manual(srv, rx, tx, state, rt));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(3, s.done_callbacks.len);
  t.assert_eq(cb1, s.done_callbacks[0]);
  t.assert_eq(cb2, s.done_callbacks[1]);
  t.assert_eq(cb3, s.done_callbacks[2]);
  t.assert_eq(1016, s.done_timestamps[0]);
  t.assert_eq(1016, s.done_timestamps[2]);
  t.assert_eq(3, s.deleted_ids.len);
  t.assert_eq(2, rt.stats.max_queued_batches);
  t.assert_eq(-1, runtime::compute_timeout_ms(srv, state, rt));
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_committed_batches_separate_from_pending(t: goosetest::Test&) {
  var srv = wire::Server {};
  var state = core::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var rt = runtime::Loop {
    frame_interval_ns: 10_000_000,
    ..
  };
  var s = harness::Session {};

  wire::set_manual_clock(srv, 500_000_000);
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::teardown_client(srv, rx, tx, state, s.slot);

  let surf = harness::alloc_id(s);
  let cb1 = harness::alloc_id(s);
  let cb2 = harness::alloc_id(s);
  harness::track(s, cb1, harness::TrackKind.Callback);
  harness::track(s, cb2, harness::TrackKind.Callback);

  // commit cb1, then request cb2 without committing it yet
  wl_req::req_compositor_create_surface(s.req, s.compositor, surf);
  wl_req::req_surface_frame(s.req, surf, cb1);
  wl_req::req_surface_commit(s.req, surf);
  wl_req::req_surface_frame(s.req, surf, cb2);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  t.assert_eq(10, runtime::compute_timeout_ms(srv, state, rt));
  wire::advance_clock(srv, 10_000_000);
  t.assert_true(runtime::tick_manual(srv, rx, tx, state, rt));
  t.assert_true(harness::drain_outbound(srv, tx, s));

  // only cb1 delivered; uncommitted cb2 remains pending
  t.assert_eq(1, s.done_callbacks.len);
  t.assert_eq(cb1, s.done_callbacks[0]);
  t.assert_eq(510, s.done_timestamps[0]);
  t.assert_eq(-1, runtime::compute_timeout_ms(srv, state, rt));
  harness::clear_events(s);

  // commit cb2 3ms later -> cadence aligns to last_repaint + 10ms (7ms remaining)
  wire::advance_clock(srv, 3_000_000);
  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(7, runtime::compute_timeout_ms(srv, state, rt));

  wire::advance_clock(srv, 7_000_000);
  t.assert_true(runtime::tick_manual(srv, rx, tx, state, rt));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(1, s.done_callbacks.len);
  t.assert_eq(cb2, s.done_callbacks[0]);
  t.assert_eq(520, s.done_timestamps[0]);
  t.assert_eq(-1, runtime::compute_timeout_ms(srv, state, rt));
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_invisible_surface_hold_and_resume(t: goosetest::Test&) {
  var srv = wire::Server {};
  var state = core::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var rt = runtime::Loop {
    frame_interval_ns: 16_000_000,
    ..
  };
  var s = harness::Session {};

  wire::set_manual_clock(srv, 2_000_000_000);
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::teardown_client(srv, rx, tx, state, s.slot);

  let surf = harness::alloc_id(s);
  wl_req::req_compositor_create_surface(s.req, s.compositor, surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  let surf_h, found = core::resolve_object(srv, state, s.slot, surf, core::ObjectKind.Surface);
  t.assert_true(found);
  t.assert_true(core::set_surface_visible(state, surf_h, false));
  t.assert_false(core::is_surface_visible(state, surf_h));

  let cb1 = harness::alloc_id(s);
  let cb2 = harness::alloc_id(s);
  harness::track(s, cb1, harness::TrackKind.Callback);
  harness::track(s, cb2, harness::TrackKind.Callback);
  wl_req::req_surface_frame(s.req, surf, cb1);
  wl_req::req_surface_commit(s.req, surf);
  wl_req::req_surface_frame(s.req, surf, cb2);
  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  // hidden surface stays idle (-1) and holds batches across elapsed intervals
  t.assert_eq(-1, runtime::compute_timeout_ms(srv, state, rt));
  wire::advance_clock(srv, 64_000_000);
  t.assert_false(runtime::tick_manual(srv, rx, tx, state, rt));
  t.assert_eq(2, state.live_frame_batches);

  // resume surface -> next repaint delivers held batches once in FIFO order
  t.assert_true(core::set_surface_visible(state, surf_h, true));
  t.assert_eq(16, runtime::compute_timeout_ms(srv, state, rt));
  wire::advance_clock(srv, 16_000_000);
  t.assert_true(runtime::tick_manual(srv, rx, tx, state, rt));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(2, s.done_callbacks.len);
  t.assert_eq(cb1, s.done_callbacks[0]);
  t.assert_eq(cb2, s.done_callbacks[1]);
  t.assert_eq(2080, s.done_timestamps[0]);
  t.assert_eq(0, state.live_frame_batches);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_invisible_surface_destroy_and_reuse(t: goosetest::Test&) {
  var srv = wire::Server {};
  var state = core::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var rt = runtime::Loop {
    frame_interval_ns: 16_000_000,
    ..
  };
  var s = harness::Session {};

  wire::set_manual_clock(srv, 2_000_000_000);
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::teardown_client(srv, rx, tx, state, s.slot);

  let surf = harness::alloc_id(s);
  let cb = harness::alloc_id(s);
  harness::track(s, cb, harness::TrackKind.Callback);
  wl_req::req_compositor_create_surface(s.req, s.compositor, surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  let surf_h, found = core::resolve_object(srv, state, s.slot, surf, core::ObjectKind.Surface);
  t.assert_true(found);
  t.assert_true(core::set_surface_visible(state, surf_h, false));

  // commit cb while hidden, then destroy surface -> delete_id without done
  wl_req::req_surface_frame(s.req, surf, cb);
  wl_req::req_surface_commit(s.req, surf);
  wl_req::req_surface_destroy(s.req, surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(0, s.done_callbacks.len);
  t.assert_eq(2, s.deleted_ids.len);
  t.assert_eq(cb, s.deleted_ids[0]);
  t.assert_eq(surf, s.deleted_ids[1]);
  t.assert_eq(0, state.live_frame_batches);
  t.assert_false(core::set_surface_visible(state, surf_h, true));
  harness::clear_events(s);

  // reuse same surface slot and wire IDs (surf and cb)
  wl_req::req_compositor_create_surface(s.req, s.compositor, surf);
  wl_req::req_surface_frame(s.req, surf, cb);
  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  let reused_h, reused_ok = core::resolve_object(srv, state, s.slot, surf, core::ObjectKind.Surface);
  t.assert_true(reused_ok);
  t.assert_eq(surf_h.slot, reused_h.slot);
  t.assert_ne(surf_h.gen, reused_h.gen);

  t.assert_eq(16, runtime::compute_timeout_ms(srv, state, rt));
  wire::advance_clock(srv, 16_000_000);
  t.assert_true(runtime::tick_manual(srv, rx, tx, state, rt));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(1, s.done_callbacks.len);
  t.assert_eq(cb, s.done_callbacks[0]);
  t.assert_eq(2016, s.done_timestamps[0]);
  t.assert_eq(-1, runtime::compute_timeout_ms(srv, state, rt));
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_committed_frame_batch_limit_enforced(t: goosetest::Test&) {
  var srv = wire::Server {};
  var state = core::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var s = harness::Session {};

  harness::open_session(t, srv, rx, tx, state, s);
  defer core::teardown_client(srv, rx, tx, state, s.slot);

  let surf = harness::alloc_id(s);
  wl_req::req_compositor_create_surface(s.req, s.compositor, surf);
  for _ in core::MAX_SURFACE_FRAME_BATCHES {
    let cb = harness::alloc_id(s);
    wl_req::req_surface_frame(s.req, surf, cb);
    wl_req::req_surface_commit(s.req, surf);
  }
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_false(s.has_error);
  t.assert_eq(core::MAX_SURFACE_FRAME_BATCHES, state.live_frame_batches);
  t.assert_eq(core::MAX_SURFACE_FRAME_BATCHES, state.max_frame_batches);

  // transferring completion ownership cannot create extra callback capacity
  var rt = runtime::Loop {};
  let _, scheduled = runtime::schedule_frame_completion(rt, state, state.frame_queue[0], 1_000_000);
  t.assert_true(scheduled);
  let overflow_cb = harness::alloc_id(s);
  wl_req::req_surface_frame(s.req, surf, overflow_cb);
  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  harness::assert_error(t, srv, s, surf, wl::DISPLAY_ERROR_NO_MEMORY);
  runtime::retire_all_completions(state, rt);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_zero_clients_completions_and_shutdown(t: goosetest::Test&) {
  var srv = wire::Server {};
  var state = core::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var rt = runtime::Loop {};
  var s = harness::Session {};

  wire::set_manual_clock(srv, 5_000_000_000);
  harness::open_session(t, srv, rx, tx, state, s);

  let surf = harness::alloc_id(s);
  let cb = harness::alloc_id(s);
  wl_req::req_compositor_create_surface(s.req, s.compositor, surf);
  wl_req::req_surface_frame(s.req, surf, cb);
  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  let surf_h, ok_surf = core::resolve_object(srv, state, s.slot, surf, core::ObjectKind.Surface);
  t.assert_true(ok_surf);
  let bh, ok_bh = core::latest_committed_batch(state, surf_h);
  t.assert_true(ok_bh);
  let _, ok1 = runtime::schedule_frame_completion(rt, state, bh, 5_025_000_000);
  let _, ok2 = runtime::schedule_completion(rt, runtime::CompletionKind.RetireOnly, 5_040_000_000);
  t.assert_true(ok1);
  t.assert_true(ok2);

  // disconnect the only client while completions stay outstanding
  core::teardown_client(srv, rx, tx, state, s.slot);
  t.assert_eq(0, srv.live_clients);
  t.assert_eq(25, runtime::compute_timeout_ms(srv, state, rt));

  wire::advance_clock(srv, 25_000_000);
  t.assert_true(runtime::tick_manual(srv, rx, tx, state, rt));
  t.assert_eq(1, rt.stats.completions_stale);
  t.assert_eq(0, state.live_frame_batches);
  t.assert_eq(15, runtime::compute_timeout_ms(srv, state, rt));

  wire::advance_clock(srv, 15_000_000);
  t.assert_true(runtime::tick_manual(srv, rx, tx, state, rt));
  t.assert_eq(2, rt.stats.completions_retired);
  t.assert_eq(0, core::live_core_object_count(state));
  t.assert_eq(-1, runtime::compute_timeout_ms(srv, state, rt));

  // verify shutdown retires active detached batches and completions cleanly
  harness::open_session(t, srv, rx, tx, state, s);
  let surf2 = harness::alloc_id(s);
  let cb2 = harness::alloc_id(s);
  wl_req::req_compositor_create_surface(s.req, s.compositor, surf2);
  wl_req::req_surface_frame(s.req, surf2, cb2);
  wl_req::req_surface_commit(s.req, surf2);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  let surf2_h, ok2s = core::resolve_object(srv, state, s.slot, surf2, core::ObjectKind.Surface);
  t.assert_true(ok2s);
  let bh2, ok2b = core::latest_committed_batch(state, surf2_h);
  t.assert_true(ok2b);
  let _, ok3 = runtime::schedule_frame_completion(rt, state, bh2, 6_000_000_000);
  t.assert_true(ok3);

  runtime::retire_all_completions(state, rt);
  t.assert_eq(0, rt.completions.len);
  t.assert_eq(0, state.live_frame_batches);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_completions_preserve_commit_order(t: goosetest::Test&) {
  var srv = wire::Server {};
  var state = core::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var rt = runtime::Loop {};
  var s = harness::Session {};

  wire::set_manual_clock(srv, 10_000_000_000);
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::teardown_client(srv, rx, tx, state, s.slot);

  let surf = harness::alloc_id(s);
  let cb_late = harness::alloc_id(s);
  let cb_first = harness::alloc_id(s);
  let cb_second = harness::alloc_id(s);
  harness::track(s, cb_late, harness::TrackKind.Callback);
  harness::track(s, cb_first, harness::TrackKind.Callback);
  harness::track(s, cb_second, harness::TrackKind.Callback);

  wl_req::req_compositor_create_surface(s.req, s.compositor, surf);
  wl_req::req_surface_frame(s.req, surf, cb_late);
  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  let surf_h, ok_s = core::resolve_object(srv, state, s.slot, surf, core::ObjectKind.Surface);
  t.assert_true(ok_s);
  let bh_late, ok_l = core::latest_committed_batch(state, surf_h);
  t.assert_true(ok_l);

  wl_req::req_surface_frame(s.req, surf, cb_first);
  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  let bh_first, ok_f = core::latest_committed_batch(state, surf_h);
  t.assert_true(ok_f);

  wl_req::req_surface_frame(s.req, surf, cb_second);
  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  let bh_second, ok_2 = core::latest_committed_batch(state, surf_h);
  t.assert_true(ok_2);

  let _, s1 = runtime::schedule_frame_completion(rt, state, bh_late, 10_020_000_000);
  let _, s2 = runtime::schedule_frame_completion(rt, state, bh_first, 10_010_000_000);
  let _, s3 = runtime::schedule_frame_completion(rt, state, bh_second, 10_010_000_000);
  t.assert_true(s1);
  t.assert_true(s2);
  t.assert_true(s3);

  wire::advance_clock(srv, 10_000_000);
  t.assert_true(runtime::tick_manual(srv, rx, tx, state, rt));
  t.assert_eq(2, rt.stats.completions_retired);
  t.assert_eq(0, wire::send_pending(srv.clients[s.slot]));
  t.assert_eq(10, runtime::compute_timeout_ms(srv, state, rt));
  wire::advance_clock(srv, 10_000_000);
  t.assert_true(runtime::tick_manual(srv, rx, tx, state, rt));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(3, s.done_callbacks.len);
  t.assert_eq(cb_late, s.done_callbacks[0]);
  t.assert_eq(cb_first, s.done_callbacks[1]);
  t.assert_eq(cb_second, s.done_callbacks[2]);
  t.assert_eq(3, rt.stats.completions_delivered);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_completion_queue_bound(t: goosetest::Test&) {
  var srv = wire::Server {};
  var state = core::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var rt = runtime::Loop {};
  var s = harness::Session {};

  harness::open_session(t, srv, rx, tx, state, s);
  defer core::teardown_client(srv, rx, tx, state, s.slot);

  let surf = harness::alloc_id(s);
  let cb_extra = harness::alloc_id(s);
  wl_req::req_compositor_create_surface(s.req, s.compositor, surf);
  wl_req::req_surface_frame(s.req, surf, cb_extra);
  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  let surf_h, ok_s = core::resolve_object(srv, state, s.slot, surf, core::ObjectKind.Surface);
  t.assert_true(ok_s);
  let bh_extra, ok_e = core::latest_committed_batch(state, surf_h);
  t.assert_true(ok_e);

  for i in runtime::MAX_COMPLETIONS {
    let _, queued = runtime::schedule_completion(rt, runtime::CompletionKind.RetireOnly, 20_000_000_000 + i);
    t.assert_true(queued);
  }
  t.assert_eq(runtime::MAX_COMPLETIONS, rt.stats.max_queued_completions);

  // reject overflow without detaching the batch or growing past MAX_COMPLETIONS
  let _, rej_r = runtime::schedule_completion(rt, runtime::CompletionKind.RetireOnly, 20_000_000_999);
  let _, rej_b = runtime::schedule_frame_completion(rt, state, bh_extra, 20_000_000_999);
  t.assert_false(rej_r);
  t.assert_false(rej_b);
  t.assert_false(state.frame_batches[bh_extra.slot].detached);

  runtime::retire_all_completions(state, rt);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_deliver_compacts_trailing_stale_entries(t: goosetest::Test&) {
  var srv = wire::Server {};
  var state = core::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var s = harness::Session {};

  harness::open_session(t, srv, rx, tx, state, s);
  defer core::teardown_client(srv, rx, tx, state, s.slot);

  let surf = harness::alloc_id(s);
  let cb_live = harness::alloc_id(s);
  let cb_tail = harness::alloc_id(s);
  harness::track(s, cb_live, harness::TrackKind.Callback);
  harness::track(s, cb_tail, harness::TrackKind.Callback);

  wl_req::req_compositor_create_surface(s.req, s.compositor, surf);
  wl_req::req_surface_frame(s.req, surf, cb_live);
  wl_req::req_surface_commit(s.req, surf);
  wl_req::req_surface_frame(s.req, surf, cb_tail);
  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  // detach and release the trailing batch so a stale entry sits after the last live batch
  let surf_h, ok_s = core::resolve_object(srv, state, s.slot, surf, core::ObjectKind.Surface);
  t.assert_true(ok_s);
  let tail_bh, ok_t = core::latest_committed_batch(state, surf_h);
  t.assert_true(ok_t);
  t.assert_true(core::detach_frame_batch(state, tail_bh));
  core::release_frame_batch_slot(state, tail_bh);

  t.assert_eq(1, core::deliver_visible_frame_batches(srv, tx, state, 1032));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(1, s.done_callbacks.len);
  t.assert_eq(cb_live, s.done_callbacks[0]);
  t.assert_eq(0, state.live_frame_batches);
  t.assert_eq(0, state.frame_queue.len);
  harness::close_session(t, srv, rx, tx, state, s);
}
