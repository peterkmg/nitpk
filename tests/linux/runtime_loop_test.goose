// Live socketpair and epoll tests for frame pacing, delayed completions, half-close, and full HUP drain.
namespace runtime_loop_test;

import slice_pool;

import goosetest;
import native.linux;
import src.core.dispatch;
import src.core.state;
import src.core.wl.frame;
import src.runtime.scheduler;
import src.wire.server;
import tests.common.live.peer;

fn test_quiet_reader_busy_peer_and_idle_sleep(t: goosetest::Test&) {
  var srv = wire::Server {};
  live::init_server(t, srv);
  wire::set_manual_clock(srv, 10_000_000_000);

  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var rt = runtime::Loop {
    frame_interval_ns: 16_000_000,
    ..
  };

  var quiet = live::Peer {};
  var busy = live::Peer {};
  t.assert_true(live::attach(srv, quiet));
  t.assert_true(live::attach(srv, busy));
  defer {
    live::close_fd(quiet);
    live::close_fd(busy);
    runtime::retire_all_completions(state, rt);
    live::teardown_server(srv, rx, tx, state);
  }

  let surf, bind_sync, ok_bind = live::send_bind_surface(quiet);
  t.assert_true(ok_bind);
  t.assert_true(live::step(srv, rx, tx, state, rt));
  let _ = live::drain(quiet);
  live::assert_sync_done(t, quiet, bind_sync);

  let cb1, cb2, sync1 = live::send_two_frames_and_sync(quiet, surf);
  t.assert_ne(0, sync1);

  t.assert_true(live::step(srv, rx, tx, state, rt));
  let _ = live::drain(quiet);
  live::assert_sync_done(t, quiet, sync1);
  t.assert_eq(16, runtime::poll_timeout_ms(srv, state, rt));

  // busy peer completes 20 syncs while quiet peer sends nothing else
  for _ in 20 {
    let scb, ok_b = live::send_sync(busy);
    t.assert_true(ok_b);
    t.assert_true(live::step(srv, rx, tx, state, rt));
    let _ = live::drain(busy);
    live::assert_sync_done(t, busy, scb);
  }
  t.assert_eq(0, live::drain(quiet));

  wire::advance_clock(srv, 16_000_000);
  t.assert_true(live::step(srv, rx, tx, state, rt));
  t.assert_true(rt.stats.deferred_flushes >= 1);
  t.assert_eq(0, rt.stats.idle_wakeups);
  t.assert_true(live::drain(quiet) > 0);
  t.assert_eq(2, quiet.done_ids.len);
  t.assert_eq(cb1, quiet.done_ids[0]);
  t.assert_eq(cb2, quiet.done_ids[1]);
  t.assert_eq(10016, quiet.done_times[0]);
  t.assert_eq(-1, runtime::poll_timeout_ms(srv, state, rt));
}

fn test_delayed_completion_after_source_closes(t: goosetest::Test&) {
  var srv = wire::Server {};
  live::init_server(t, srv);
  wire::set_manual_clock(srv, 20_000_000_000);

  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var rt = runtime::Loop {};

  var src_peer = live::Peer {};
  var dst_peer = live::Peer {};
  t.assert_true(live::attach(srv, src_peer));
  t.assert_true(live::attach(srv, dst_peer));
  defer {
    live::close_fd(src_peer);
    live::close_fd(dst_peer);
    runtime::retire_all_completions(state, rt);
    live::teardown_server(srv, rx, tx, state);
  }

  let surf_a, _, ok_a = live::send_bind_surface(src_peer);
  let surf_b, _, ok_b = live::send_bind_surface(dst_peer);
  t.assert_true(ok_a);
  t.assert_true(ok_b);
  t.assert_true(live::step(srv, rx, tx, state, rt));
  let _ = live::drain(src_peer);
  let _ = live::drain(dst_peer);
  live::clear_events(src_peer);
  live::clear_events(dst_peer);

  let _, ok_fa = live::send_frame_commit(src_peer, surf_a);
  let cb_b, ok_fb = live::send_frame_commit(dst_peer, surf_b);
  t.assert_true(ok_fa);
  t.assert_true(ok_fb);
  t.assert_true(live::step(srv, rx, tx, state, rt));

  let ha, ok_ha = core::resolve_object(srv, state, src_peer.slot, surf_a, core::ObjectKind.Surface);
  let hb, ok_hb = core::resolve_object(srv, state, dst_peer.slot, surf_b, core::ObjectKind.Surface);
  t.assert_true(ok_ha);
  t.assert_true(ok_hb);
  let bha, ok_bha = core::latest_frame_batch(state, ha);
  let bhb, ok_bhb = core::latest_frame_batch(state, hb);
  t.assert_true(ok_bha);
  t.assert_true(ok_bhb);
  let _, s_a = runtime::schedule_frame_completion(rt, state, bha, 20_010_000_000);
  let _, s_b = runtime::schedule_frame_completion(rt, state, bhb, 20_020_000_000);
  t.assert_true(s_a);
  t.assert_true(s_b);

  live::close_fd(src_peer);
  core::disconnect_client(srv, rx, tx, state, src_peer.slot);

  wire::advance_clock(srv, 10_000_000);
  t.assert_true(live::step(srv, rx, tx, state, rt));
  t.assert_eq(1, rt.stats.completions_stale);
  t.assert_eq(0, live::drain(dst_peer));

  wire::advance_clock(srv, 10_000_000);
  t.assert_true(live::step(srv, rx, tx, state, rt));
  t.assert_eq(1, rt.stats.completions_delivered);
  t.assert_true(live::drain(dst_peer) > 0);
  t.assert_eq(cb_b, dst_peer.done_ids[0]);
  t.assert_eq(20020, dst_peer.done_times[0]);
  t.assert_eq(-1, runtime::poll_timeout_ms(srv, state, rt));
}

fn test_half_close_waits_for_paced_reply(t: goosetest::Test&) {
  var srv = wire::Server {};
  live::init_server(t, srv);
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var rt = runtime::Loop {
    frame_interval_ns: 2_000_000,
    ..
  };
  var peer = live::Peer {};
  defer {
    live::close_fd(peer);
    live::teardown_server(srv, rx, tx, state);
  }
  wire::set_manual_clock(srv, 4_294_967_295_000_000);
  t.assert_true(live::attach(srv, peer));
  let surf, sync_id, ok = live::send_bind_surface(peer);
  t.assert_true(ok);
  let frame_id, sent = live::send_frame_commit(peer, surf);
  t.assert_true(sent);
  t.assert_true(linux::shut_write(peer.peer_fd));
  t.assert_true(live::step(srv, rx, tx, state, rt));
  t.assert_true(srv.clients[peer.slot].read_eof);
  t.assert_false(srv.clients[peer.slot].want_in);
  t.assert_eq(2, runtime::poll_timeout_ms(srv, state, rt));
  wire::advance_clock(srv, 2_000_000);
  t.assert_true(live::step(srv, rx, tx, state, rt));
  t.assert_true(live::drain(peer) > 0);
  t.assert_eq(2, peer.done_ids.len);
  t.assert_eq(sync_id, peer.done_ids[0]);
  t.assert_eq(frame_id, peer.done_ids[1]);
  t.assert_eq(1, peer.done_times[1]);
  t.assert_eq(0, srv.live_clients);
  t.assert_eq(-1, runtime::poll_timeout_ms(srv, state, rt));
}

fn test_full_hup_drains_multiple_turns(t: goosetest::Test&) {
  var srv = wire::Server {};
  live::init_server(t, srv);
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var rt = runtime::Loop {};
  var peer = live::Peer {};
  defer {
    live::close_fd(peer);
    live::teardown_server(srv, rx, tx, state);
  }
  t.assert_true(live::attach(srv, peer));
  for _ in 5 { t.assert_true(live::send_sync_burst(peer)); }
  live::close_fd(peer);

  t.assert_true(live::step(srv, rx, tx, state, rt));
  t.assert_true(srv.clients[peer.slot].active);
  t.assert_true(srv.clients[peer.slot].peer_hup);
  t.assert_true(srv.buffered_mask != 0);
  t.assert_eq(2 + (core::MAX_REQUESTS_PER_DRAIN as u32), srv.clients[peer.slot].next_client_id);
  t.assert_eq(0, srv.flush_mask);
  t.assert_eq(0, io::pending_bytes(srv.clients[peer.slot].send));
  for _ in 8 {
    if srv.live_clients == 0 { break; }
    t.assert_true(live::step(srv, rx, tx, state, rt));
  }
  t.assert_eq(peer.next_id, srv.clients[peer.slot].next_client_id);
  t.assert_eq(0, srv.live_clients);
  t.assert_eq(0, srv.buffered_mask);
  t.assert_eq(0, srv.close_deadline_mask);
}
