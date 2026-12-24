// Live epoll tests for EAGAIN recovery, stalled-reader eviction, slot reuse, burst fairness, and ERROR_RESERVE.
namespace reactor_backpressure_test;

import slice_pool;

import goosetest;
import native.linux;
import src.proto.wayland;
import src.reactor.event_loop;
import src.reactor.scheduler;
import src.server.client;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.live.peer;

fn test_live_eagain_recovery(t: goosetest::Test&) {
  var srv = server::Server {};
  live::init_server(t, srv);
  srv.set_manual_clock(30_000_000_000);

  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var rt = reactor::Loop { frame_interval_ns: 10_000_000, .. };
  var slow = live::Peer {};
  var healthy = live::Peer {};
  t.assert_true(live::attach(srv, slow));
  t.assert_true(live::attach(srv, healthy));
  defer {
    slow.close_fd();
    healthy.close_fd();
    reactor::retire_all_completions(state, rt);
    live::teardown_server(srv, rx, tx, state);
  }

  let surf, _, ok_bind = slow.send_bind_surface();
  t.assert_true(ok_bind);
  t.assert_true(live::step(srv, rx, tx, state, rt));
  let _ = slow.drain();
  slow.clear_events();

  for _ in 600 {
    if srv.clients[slow.slot].send.pending_bytes() > 0 { break; }
    t.assert_true(slow.send_sync_burst());
    t.assert_true(live::step_drain(srv, rx, tx, state, rt));
  }
  t.assert_false(srv.clients[slow.slot].closing);
  t.assert_true(srv.clients[slow.slot].want_out);

  let paced_cb, ok_fc = slow.send_frame_commit(surf);
  t.assert_true(ok_fc);
  t.assert_true(live::step(srv, rx, tx, state, rt));
  let before = srv.clients[slow.slot].send.pending_bytes();
  srv.advance_clock(10_000_000);
  t.assert_true(live::step(srv, rx, tx, state, rt));
  t.assert_true(srv.clients[slow.slot].send.pending_bytes() > before);

  let h_cb, ok_h = healthy.send_sync();
  t.assert_true(ok_h);
  t.assert_true(live::step(srv, rx, tx, state, rt));
  let _ = healthy.drain();
  live::assert_sync_done(t, healthy, h_cb);

  var saw_paced = false;
  for _ in 64 {
    let _ = slow.drain();
    for id in slow.done_ids {
      if id == paced_cb { saw_paced = true; }
    }
    slow.clear_events();
    if srv.clients[slow.slot].send.pending_bytes() == 0 && saw_paced { break; }
    t.assert_true(live::step(srv, rx, tx, state, rt));
  }
  t.assert_true(saw_paced);
  t.assert_eq(0, srv.clients[slow.slot].send.pending_bytes());
  t.assert_false(srv.clients[slow.slot].want_out);
}

fn test_live_stalled_reader_eviction(t: goosetest::Test&) {
  var srv = server::Server {};
  live::init_server(t, srv);
  srv.set_manual_clock(40_000_000_000);

  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var rt = reactor::Loop {};

  var stalled = live::Peer {};
  var healthy = live::Peer {};
  t.assert_true(live::attach(srv, stalled));
  t.assert_true(live::attach(srv, healthy));
  defer {
    stalled.close_fd();
    healthy.close_fd();
    reactor::retire_all_completions(state, rt);
    live::teardown_server(srv, rx, tx, state);
  }

  for _ in 800 {
    if !srv.clients[stalled.slot].active || srv.clients[stalled.slot].closing { break; }
    t.assert_true(stalled.send_sync_burst());
    t.assert_true(live::step_drain(srv, rx, tx, state, rt));
  }

  t.assert_true(srv.clients[stalled.slot].active);
  t.assert_true(srv.clients[stalled.slot].closing);
  t.assert_false(srv.clients[stalled.slot].want_in);
  t.assert_true(srv.clients[stalled.slot].close_deadline_ns > 0);

  // healthy peer stays responsive while stalled peer waits on its close deadline
  let h_cb, ok_h = healthy.send_sync();
  t.assert_true(ok_h);
  t.assert_true(live::step(srv, rx, tx, state, rt));
  let _ = healthy.drain();
  live::assert_sync_done(t, healthy, h_cb);

  srv.advance_clock(server::CLOSE_TIMEOUT_NS);
  t.assert_eq(0, reactor::poll_timeout_ms(srv, state, rt));
  t.assert_true(live::step(srv, rx, tx, state, rt));
  t.assert_false(srv.clients[stalled.slot].active);
  t.assert_eq(1, srv.live_clients);
  t.assert_eq(-1, reactor::poll_timeout_ms(srv, state, rt));
}

fn test_deferred_flush_high_slot_and_reuse(t: goosetest::Test&) {
  var srv = server::Server {};
  live::init_server(t, srv);
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var rt = reactor::Loop {};
  var peer = live::Peer {};
  defer {
    peer.close_fd();
    live::teardown_server(srv, rx, tx, state);
  }
  for _ in server::MAX_CLIENTS - 1 { srv.clients.push(server::Client {}); }
  t.assert_true(live::attach(srv, peer));
  t.assert_eq(63, peer.slot);
  t.assert_eq(0, server::slot_bit(64));
  t.assert_eq(0, server::slot_bit(-1));
  t.assert_false(server::is_client_tag(0xFFFFFFFFFFFFFFFF));
  t.assert_true(wl::send_callback_done(srv.out_buf, 12, 42));
  srv.queue_events(tx, peer.slot);
  t.assert_eq(0x8000000000000000, srv.flush_mask);
  t.assert_eq(0, reactor::poll_timeout_ms(srv, state, rt));
  t.assert_true(live::step(srv, rx, tx, state, rt));
  t.assert_eq(12, peer.drain());
  t.assert_eq(42, peer.done_times[0]);

  srv.set_manual_clock(1_000_000);
  srv.track_close_deadline(peer.slot);
  t.assert_eq(2000, reactor::poll_timeout_ms(srv, state, rt));
  srv.advance_clock(1_000_000);
  srv.post_error(tx, peer.slot, 1, 0, "test");
  t.assert_eq(2_001_000_000, srv.clients[peer.slot].close_deadline_ns);
  t.assert_eq(0, reactor::poll_timeout_ms(srv, state, rt));
  t.assert_true(live::step(srv, rx, tx, state, rt));
  t.assert_true(peer.drain() > 0);
  t.assert_true(peer.has_error);
  t.assert_eq(0, srv.live_clients);
  peer.close_fd();
  t.assert_true(live::attach(srv, peer));
  t.assert_eq(63, peer.slot);
  t.assert_eq(2, srv.clients[peer.slot].gen);
  t.assert_eq(-1, reactor::poll_timeout_ms(srv, state, rt));
  t.assert_eq(0, srv.close_deadline_mask);
  t.assert_eq(0, srv.flush_mask);
}

fn test_stale_epoll_tag_ignored_on_reused_slot(t: goosetest::Test&) {
  var srv = server::Server {};
  live::init_server(t, srv);
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var peer = live::Peer {};
  defer {
    peer.close_fd();
    live::teardown_server(srv, rx, tx, state);
  }

  t.assert_true(live::attach(srv, peer));
  let slot = peer.slot;
  let old_gen = srv.clients[slot].gen;
  peer.close_fd();
  wayland::disconnect_client(srv, rx, tx, state, slot);

  t.assert_true(live::attach(srv, peer));
  t.assert_eq(slot, peer.slot);
  t.assert_ne(old_gen, srv.clients[slot].gen);

  // deliver a stale EPOLLERR tag carrying old_gen directly to handle_client_event
  reactor::handle_client_event(srv, rx, tx, state, reactor::ClientEvent {
    slot: slot,
    gen: old_gen,
    flags: linux::EPOLLERR,
  }, wayland::drain_requests);

  t.assert_true(srv.clients[slot].active);
  t.assert_false(srv.clients[slot].closing);
  live::assert_sync(t, srv, rx, tx, state, peer);
}

fn test_burst_fairness_and_error_reserve(t: goosetest::Test&) {
  var srv = server::Server {};
  live::init_server(t, srv);
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var rt = reactor::Loop {};
  var burst = live::Peer {};
  var healthy = live::Peer {};
  t.assert_true(live::attach(srv, burst));
  t.assert_true(live::attach(srv, healthy));
  defer {
    burst.close_fd();
    healthy.close_fd();
    live::teardown_server(srv, rx, tx, state);
  }

  // burst exceeds MAX_REQUESTS_PER_DRAIN while healthy sends a single sync in the same step
  for _ in 4 { t.assert_true(burst.send_sync_burst()); }
  let h_sync, ok_h = healthy.send_sync();
  t.assert_true(ok_h);

  t.assert_true(live::step(srv, rx, tx, state, rt));
  t.assert_true(srv.buffered_mask != 0);
  t.assert_true(healthy.drain() > 0);
  live::assert_sync_done(t, healthy, h_sync);

  // drain remaining burst turns and clear burst's socket before filling its send buffer
  t.assert_true(live::step_drain(srv, rx, tx, state, rt));
  let _ = burst.drain();
  burst.clear_events();

  // saturate burst's kernel send queue until want_out is set but still below SEND_LIMIT
  for _ in 600 {
    if srv.clients[burst.slot].send.pending_bytes() > 0 { break; }
    t.assert_true(burst.send_sync_burst());
    t.assert_true(live::step_drain(srv, rx, tx, state, rt));
  }
  t.assert_false(srv.clients[burst.slot].closing);
  t.assert_true(srv.clients[burst.slot].want_out);

  // post a fatal error into ERROR_RESERVE and verify it decodes intact on a frame boundary
  srv.post_error(tx, burst.slot, wire::DISPLAY_ID, wl::DISPLAY_ERROR_INVALID_METHOD, "reserve-check");
  t.assert_true(srv.clients[burst.slot].closing);

  for _ in 64 {
    let _ = burst.drain();
    if burst.has_error { break; }
    t.assert_true(live::step(srv, rx, tx, state, rt));
  }
  live::assert_error(t, burst, wire::DISPLAY_ID, wl::DISPLAY_ERROR_INVALID_METHOD);
  t.assert_false(srv.clients[burst.slot].active);
  live::assert_sync(t, srv, rx, tx, state, healthy);
}
