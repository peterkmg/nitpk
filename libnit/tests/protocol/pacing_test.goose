// Deterministic controllable-clock tests for output repaint pacing, visibility holding, and completions.
namespace pacing_test;

import slice_pool;

import goosetest;
import native.linux;
import src.proto.wayland;
import src.reactor.event_loop;
import src.reactor.scheduler;
import src.server.client;
import src.server.lifecycle;
import src.server.objects;
import src.wayland.dispatch;
import src.wayland.state;
import src.wayland.wl.frame;
import src.wayland.wl.surface;
import tests.common.harness.harness;
import tests.common.proto.wayland_client;

fn test_commit_alone_and_sync_independent(t: goosetest::Test&) {
  var srv = server::Server {};
  var state = wayland::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var rt = reactor::Loop { frame_interval_ns: 16_000_000, .. };
  var s = harness::Session {};

  srv.set_manual_clock(1_000_000_000);
  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  t.assert_eq(-1, reactor::poll_timeout_ms(srv, state, rt));

  let surf = s.create_surface();
  let cb1 = s.alloc_callback();
  let cb2 = s.alloc_callback();

  // commit 1 has two callbacks; commit 2 is a callback-only commit
  wl_req::req_surface_frame(s.req, surf, cb1);
  wl_req::req_surface_frame(s.req, surf, cb2);
  wl_req::req_surface_commit(s.req, surf);
  let cb3 = s.commit_frame(surf);
  t.assert_true(harness::sync(srv, rx, tx, state, s));

  // display.sync completed while none of the committed frame callbacks fired
  t.assert_eq(1, s.done_callbacks.len);
  t.assert_ne(cb1, s.done_callbacks[0]);
  t.assert_eq(2, state.frame_batches.live);
  s.clear_events();

  t.assert_eq(16, reactor::poll_timeout_ms(srv, state, rt));
  srv.advance_clock(15_000_000);
  t.assert_eq(1, reactor::poll_timeout_ms(srv, state, rt));
  t.assert_false(reactor::tick(srv, rx, tx, state, rt));
  t.assert_eq(1, reactor::poll_timeout_ms(srv, state, rt, true));

  srv.advance_clock(1_000_000);
  t.assert_eq(0, reactor::poll_timeout_ms(srv, state, rt, true));
  t.assert_true(reactor::tick(srv, rx, tx, state, rt));
  t.assert_eq(-1, reactor::poll_timeout_ms(srv, state, rt, true));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(3, s.done_callbacks.len);
  t.assert_eq(cb1, s.done_callbacks[0]);
  t.assert_eq(cb2, s.done_callbacks[1]);
  t.assert_eq(cb3, s.done_callbacks[2]);
  t.assert_eq(1016, s.done_timestamps[0]);
  t.assert_eq(1016, s.done_timestamps[2]);
  t.assert_eq(3, s.deleted_ids.len);
  t.assert_eq(2, rt.stats.max_queued_batches);
  t.assert_eq(-1, reactor::poll_timeout_ms(srv, state, rt));
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_committed_batches_separate_from_pending(t: goosetest::Test&) {
  var srv = server::Server {};
  var state = wayland::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var rt = reactor::Loop { frame_interval_ns: 10_000_000, .. };
  var s = harness::Session {};

  srv.set_manual_clock(500_000_000);
  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  // commit cb1, then request cb2 without committing it yet
  let surf = s.create_surface();
  let cb1 = s.commit_frame(surf);
  let cb2 = s.alloc_callback();
  wl_req::req_surface_frame(s.req, surf, cb2);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  t.assert_eq(10, reactor::poll_timeout_ms(srv, state, rt));
  srv.advance_clock(10_000_000);
  t.assert_true(reactor::tick(srv, rx, tx, state, rt));
  t.assert_true(harness::drain_outbound(srv, tx, s));

  // only cb1 delivered; uncommitted cb2 remains pending
  t.assert_eq(1, s.done_callbacks.len);
  t.assert_eq(cb1, s.done_callbacks[0]);
  t.assert_eq(510, s.done_timestamps[0]);
  t.assert_eq(-1, reactor::poll_timeout_ms(srv, state, rt));
  s.clear_events();

  // commit cb2 3ms later -> cadence aligns to last_repaint + 10ms (7ms remaining)
  srv.advance_clock(3_000_000);
  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(7, reactor::poll_timeout_ms(srv, state, rt));

  srv.advance_clock(7_000_000);
  t.assert_true(reactor::tick(srv, rx, tx, state, rt));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(1, s.done_callbacks.len);
  t.assert_eq(cb2, s.done_callbacks[0]);
  t.assert_eq(520, s.done_timestamps[0]);
  t.assert_eq(-1, reactor::poll_timeout_ms(srv, state, rt));
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_invisible_surface_hold_and_resume(t: goosetest::Test&) {
  var srv = server::Server {};
  var state = wayland::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var rt = reactor::Loop { frame_interval_ns: 16_000_000, .. };
  var s = harness::Session {};

  srv.set_manual_clock(2_000_000_000);
  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  let surf = s.create_surface();
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  let surf_h = harness::resolve_surface(t, srv, state, s.slot, surf);
  t.assert_true(state.set_surface_visible(surf_h, false));
  t.assert_false(state.is_surface_visible(surf_h));

  let cb1 = s.commit_frame(surf);
  let cb2 = s.commit_frame(surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  // hidden surface stays idle (-1) and holds batches across elapsed intervals
  t.assert_eq(-1, reactor::poll_timeout_ms(srv, state, rt));
  srv.advance_clock(64_000_000);
  t.assert_false(reactor::tick(srv, rx, tx, state, rt));
  t.assert_eq(2, state.frame_batches.live);

  // resume surface -> next repaint delivers held batches once in FIFO order
  t.assert_true(state.set_surface_visible(surf_h, true));
  t.assert_eq(16, reactor::poll_timeout_ms(srv, state, rt));
  srv.advance_clock(16_000_000);
  t.assert_true(reactor::tick(srv, rx, tx, state, rt));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(2, s.done_callbacks.len);
  t.assert_eq(cb1, s.done_callbacks[0]);
  t.assert_eq(cb2, s.done_callbacks[1]);
  t.assert_eq(2080, s.done_timestamps[0]);
  t.assert_eq(0, state.frame_batches.live);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_invisible_surface_destroy_and_reuse(t: goosetest::Test&) {
  var srv = server::Server {};
  var state = wayland::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var rt = reactor::Loop { frame_interval_ns: 16_000_000, .. };
  var s = harness::Session {};

  srv.set_manual_clock(2_000_000_000);
  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  let surf = s.create_surface();
  let cb = s.alloc_callback();
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  let surf_h = harness::resolve_surface(t, srv, state, s.slot, surf);
  t.assert_true(state.set_surface_visible(surf_h, false));

  // commit cb while hidden, then destroy surface -> delete_id without done
  wl_req::req_surface_frame(s.req, surf, cb);
  wl_req::req_surface_commit(s.req, surf);
  wl_req::req_surface_destroy(s.req, surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(0, s.done_callbacks.len);
  t.assert_eq(2, s.deleted_ids.len);
  t.assert_eq(cb, s.deleted_ids[0]);
  t.assert_eq(surf, s.deleted_ids[1]);
  t.assert_eq(0, state.frame_batches.live);
  t.assert_false(state.set_surface_visible(surf_h, true));
  s.clear_events();

  // reuse same surface slot and wire IDs (surf and cb)
  wl_req::req_compositor_create_surface(s.req, s.compositor, surf);
  wl_req::req_surface_frame(s.req, surf, cb);
  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  let reused_h = harness::resolve_surface(t, srv, state, s.slot, surf);
  t.assert_eq(surf_h.slot, reused_h.slot);
  t.assert_ne(surf_h.gen, reused_h.gen);

  t.assert_eq(16, reactor::poll_timeout_ms(srv, state, rt));
  srv.advance_clock(16_000_000);
  t.assert_true(reactor::tick(srv, rx, tx, state, rt));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(1, s.done_callbacks.len);
  t.assert_eq(cb, s.done_callbacks[0]);
  t.assert_eq(2016, s.done_timestamps[0]);
  t.assert_eq(-1, reactor::poll_timeout_ms(srv, state, rt));
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_committed_frame_batch_limit_enforced(t: goosetest::Test&) {
  var srv = server::Server {};
  var state = wayland::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var s = harness::Session {};

  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  let surf = s.create_surface();
  for _ in wayland::MAX_SURFACE_FRAME_BATCHES {
    let _ = s.commit_frame(surf);
  }
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_false(s.has_error);
  t.assert_eq(wayland::MAX_SURFACE_FRAME_BATCHES, state.frame_batches.live);
  t.assert_eq(wayland::MAX_SURFACE_FRAME_BATCHES, state.max_frame_batches);

  // transferring completion ownership cannot create extra callback capacity
  var rt = reactor::Loop {};
  let _, scheduled = rt.schedule_frame_completion(state, state.frame_queue[0], 1_000_000);
  t.assert_true(scheduled);
  let _ = s.commit_frame(surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  harness::assert_error(t, srv, s, surf, wl::DISPLAY_ERROR_NO_MEMORY);
  reactor::retire_all_completions(state, rt);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_zero_clients_completions_and_shutdown(t: goosetest::Test&) {
  var srv = server::Server {};
  var state = wayland::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var rt = reactor::Loop {};
  var s = harness::Session {};

  srv.set_manual_clock(5_000_000_000);
  harness::open_session(t, srv, rx, tx, state, s);

  let surf = s.create_surface();
  let _ = s.commit_frame(surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  let _, bh = harness::latest_surface_batch(t, srv, state, s.slot, surf);
  let _, ok1 = rt.schedule_frame_completion(state, bh, 5_025_000_000);
  let _, ok2 = rt.schedule_completion(reactor::CompletionKind.RetireOnly, 5_040_000_000);
  t.assert_true(ok1);
  t.assert_true(ok2);

  // disconnect the only client while completions stay outstanding
  wayland::disconnect_client(srv, rx, tx, state, s.slot);
  t.assert_eq(0, srv.live_clients);
  t.assert_eq(25, reactor::poll_timeout_ms(srv, state, rt));

  srv.advance_clock(25_000_000);
  t.assert_true(reactor::tick(srv, rx, tx, state, rt));
  t.assert_eq(1, rt.stats.completions_stale);
  t.assert_eq(0, state.frame_batches.live);
  t.assert_eq(15, reactor::poll_timeout_ms(srv, state, rt));

  srv.advance_clock(15_000_000);
  t.assert_true(reactor::tick(srv, rx, tx, state, rt));
  t.assert_eq(2, rt.stats.completions_retired);
  t.assert_eq(0, state.object_count());
  t.assert_eq(-1, reactor::poll_timeout_ms(srv, state, rt));

  // verify shutdown retires active detached batches and completions cleanly
  harness::open_session(t, srv, rx, tx, state, s);
  let surf2 = s.create_surface();
  let _ = s.commit_frame(surf2);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  let _, bh2 = harness::latest_surface_batch(t, srv, state, s.slot, surf2);
  let _, ok3 = rt.schedule_frame_completion(state, bh2, 6_000_000_000);
  t.assert_true(ok3);

  reactor::retire_all_completions(state, rt);
  t.assert_eq(0, rt.completions.len);
  t.assert_eq(0, state.frame_batches.live);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_completions_preserve_commit_order(t: goosetest::Test&) {
  var srv = server::Server {};
  var state = wayland::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var rt = reactor::Loop {};
  var s = harness::Session {};

  srv.set_manual_clock(10_000_000_000);
  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  let surf = s.create_surface();
  let cb_late = s.commit_frame(surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  let surf_h, bh_late = harness::latest_surface_batch(t, srv, state, s.slot, surf);

  let cb_first = s.commit_frame(surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  let bh_first, ok_f = state.latest_frame_batch(surf_h);
  t.assert_true(ok_f);

  let cb_second = s.commit_frame(surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  let bh_second, ok_2 = state.latest_frame_batch(surf_h);
  t.assert_true(ok_2);

  let _, s1 = rt.schedule_frame_completion(state, bh_late, 10_020_000_000);
  let _, s2 = rt.schedule_frame_completion(state, bh_first, 10_010_000_000);
  let _, s3 = rt.schedule_frame_completion(state, bh_second, 10_010_000_000);
  t.assert_true(s1);
  t.assert_true(s2);
  t.assert_true(s3);

  srv.advance_clock(10_000_000);
  t.assert_true(reactor::tick(srv, rx, tx, state, rt));
  t.assert_eq(2, rt.stats.completions_retired);
  t.assert_eq(0, srv.clients[s.slot].send.pending_bytes());
  t.assert_eq(10, reactor::poll_timeout_ms(srv, state, rt));
  srv.advance_clock(10_000_000);
  t.assert_true(reactor::tick(srv, rx, tx, state, rt));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(3, s.done_callbacks.len);
  t.assert_eq(cb_late, s.done_callbacks[0]);
  t.assert_eq(cb_first, s.done_callbacks[1]);
  t.assert_eq(cb_second, s.done_callbacks[2]);
  t.assert_eq(3, rt.stats.completions_delivered);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_completion_queue_bound(t: goosetest::Test&) {
  var srv = server::Server {};
  var state = wayland::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var rt = reactor::Loop {};
  var s = harness::Session {};

  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  let surf = s.create_surface();
  let _ = s.commit_frame(surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  let _, bh_extra = harness::latest_surface_batch(t, srv, state, s.slot, surf);

  for i in reactor::MAX_COMPLETIONS {
    let _, queued = rt.schedule_completion(reactor::CompletionKind.RetireOnly, 20_000_000_000 + i);
    t.assert_true(queued);
  }
  t.assert_eq(reactor::MAX_COMPLETIONS, rt.stats.max_queued_completions);

  // reject overflow without detaching the batch or growing past MAX_COMPLETIONS
  let _, rej_r = rt.schedule_completion(reactor::CompletionKind.RetireOnly, 20_000_000_999);
  let _, rej_b = rt.schedule_frame_completion(state, bh_extra, 20_000_000_999);
  t.assert_false(rej_r);
  t.assert_false(rej_b);
  t.assert_false(state.frame_batches.items[bh_extra.slot].detached);

  reactor::retire_all_completions(state, rt);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_deliver_compacts_trailing_stale_entries(t: goosetest::Test&) {
  var srv = server::Server {};
  var state = wayland::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var s = harness::Session {};

  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  let surf = s.create_surface();
  let cb_live = s.commit_frame(surf);
  let _ = s.commit_frame(surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  // detach and release the trailing batch so a stale entry sits after the last live batch
  let _, tail_bh = harness::latest_surface_batch(t, srv, state, s.slot, surf);
  t.assert_true(state.detach_frame_batch(tail_bh));
  state.release_frame_batch(tail_bh);

  t.assert_eq(1, wayland::deliver_repaint_batches(srv, tx, state, 1032));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(1, s.done_callbacks.len);
  t.assert_eq(cb_live, s.done_callbacks[0]);
  t.assert_eq(0, state.frame_batches.live);
  t.assert_eq(0, state.frame_queue.len);
  harness::close_session(t, srv, rx, tx, state, s);
}
