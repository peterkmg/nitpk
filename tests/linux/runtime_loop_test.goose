// Live socketpair and epoll tests for pacing, deferred flushes, completions, EAGAIN, and stalled readers.
namespace runtime_loop_test;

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
import src.wire.server;
import tests.common.proto.wayland_client;
import tests.common.socket_peer;

// Executes one `runtime::step` iteration with a reusable stack event array.
//
// **Parameters**
//
// - `srv` — Wire server.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol state.
// - `rt` — Runtime scheduler.
//
// **Returns**
//
// `true` if `runtime::step` succeeded.
fn step_loop(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  rt: runtime::Loop&,
) -> bool {
  var events: linux::PollEvent[32] = [linux::PollEvent {
    tag: 0,
    events: 0
  }; 32];
  return runtime::step(srv, rx, tx, state, rt, events, core::drain_requests);
}

// Drives `step_loop` until `srv.buffered_mask` is cleared or the loop fails.
//
// **Parameters**
//
// - `srv` — Wire server.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol state.
// - `rt` — Runtime scheduler.
//
// **Returns**
//
// `true` if every step succeeded.
fn step_drain(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  rt: runtime::Loop&,
) -> bool {
  guard step_loop(srv, rx, tx, state, rt) else { return false; }
  while srv.buffered_mask != 0 {
    guard step_loop(srv, rx, tx, state, rt) else { return false; }
  }
  return true;
}

fn test_quiet_reader_busy_peer_and_idle_sleep(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.epfd = linux::epoll_create();
  t.assert_true(srv.epfd >= 0);
  srv.running = true;
  wire::set_manual_clock(srv, 10_000_000_000);

  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var rt = runtime::Loop {
    frame_interval_ns: 16_000_000,
    ..
  };

  var quiet = socket_peer::Peer {};
  var busy = socket_peer::Peer {};
  t.assert_true(socket_peer::attach(srv, quiet));
  t.assert_true(socket_peer::attach(srv, busy));
  defer {
    socket_peer::close_fd(quiet);
    socket_peer::close_fd(busy);
    core::disconnect_client(srv, rx, tx, state, quiet.slot);
    core::disconnect_client(srv, rx, tx, state, busy.slot);
    runtime::retire_all_completions(state, rt);
    linux::close_fd(srv.epfd);
  }

  let surf, bind_sync, ok_bind = socket_peer::send_bind_surface(quiet);
  t.assert_true(ok_bind);
  t.assert_true(step_loop(srv, rx, tx, state, rt));
  let _ = socket_peer::drain(quiet);
  t.assert_eq(bind_sync, quiet.done_ids[0]);
  socket_peer::clear_events(quiet);

  let cb1, cb2, sync1 = socket_peer::send_two_frames_and_sync(quiet, surf);
  t.assert_ne(0, sync1);

  t.assert_true(step_loop(srv, rx, tx, state, rt));
  let _ = socket_peer::drain(quiet);
  t.assert_eq(1, quiet.done_ids.len);
  t.assert_eq(sync1, quiet.done_ids[0]);
  t.assert_eq(16, runtime::poll_timeout_ms(srv, state, rt));
  socket_peer::clear_events(quiet);

  // busy peer completes 20 syncs while quiet peer sends nothing else
  for _ in 20 {
    let scb, ok_b = socket_peer::send_sync(busy);
    t.assert_true(ok_b);
    t.assert_true(step_loop(srv, rx, tx, state, rt));
    let _ = socket_peer::drain(busy);
    t.assert_eq(scb, busy.done_ids[0]);
    socket_peer::clear_events(busy);
  }
  t.assert_eq(0, socket_peer::drain(quiet));

  wire::advance_clock(srv, 16_000_000);
  t.assert_true(step_loop(srv, rx, tx, state, rt));
  t.assert_true(rt.stats.deferred_flushes >= 1);
  t.assert_eq(0, rt.stats.idle_wakeups);
  t.assert_true(socket_peer::drain(quiet) > 0);
  t.assert_eq(2, quiet.done_ids.len);
  t.assert_eq(cb1, quiet.done_ids[0]);
  t.assert_eq(cb2, quiet.done_ids[1]);
  t.assert_eq(10016, quiet.done_times[0]);
  t.assert_eq(-1, runtime::poll_timeout_ms(srv, state, rt));
}

fn test_delayed_completion_after_source_closes(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.epfd = linux::epoll_create();
  t.assert_true(srv.epfd >= 0);
  srv.running = true;
  wire::set_manual_clock(srv, 20_000_000_000);

  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var rt = runtime::Loop {};

  var src_peer = socket_peer::Peer {};
  var dst_peer = socket_peer::Peer {};
  t.assert_true(socket_peer::attach(srv, src_peer));
  t.assert_true(socket_peer::attach(srv, dst_peer));
  defer {
    socket_peer::close_fd(src_peer);
    socket_peer::close_fd(dst_peer);
    core::disconnect_client(srv, rx, tx, state, src_peer.slot);
    core::disconnect_client(srv, rx, tx, state, dst_peer.slot);
    runtime::retire_all_completions(state, rt);
    linux::close_fd(srv.epfd);
  }

  let surf_a, _, ok_a = socket_peer::send_bind_surface(src_peer);
  let surf_b, _, ok_b = socket_peer::send_bind_surface(dst_peer);
  t.assert_true(ok_a);
  t.assert_true(ok_b);
  t.assert_true(step_loop(srv, rx, tx, state, rt));
  let _ = socket_peer::drain(src_peer);
  let _ = socket_peer::drain(dst_peer);
  socket_peer::clear_events(src_peer);
  socket_peer::clear_events(dst_peer);

  let _, ok_fa = socket_peer::send_frame_commit(src_peer, surf_a);
  let cb_b, ok_fb = socket_peer::send_frame_commit(dst_peer, surf_b);
  t.assert_true(ok_fa);
  t.assert_true(ok_fb);
  t.assert_true(step_loop(srv, rx, tx, state, rt));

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

  socket_peer::close_fd(src_peer);
  core::disconnect_client(srv, rx, tx, state, src_peer.slot);

  wire::advance_clock(srv, 10_000_000);
  t.assert_true(step_loop(srv, rx, tx, state, rt));
  t.assert_eq(1, rt.stats.completions_stale);
  t.assert_eq(0, socket_peer::drain(dst_peer));

  wire::advance_clock(srv, 10_000_000);
  t.assert_true(step_loop(srv, rx, tx, state, rt));
  t.assert_eq(1, rt.stats.completions_delivered);
  t.assert_true(socket_peer::drain(dst_peer) > 0);
  t.assert_eq(cb_b, dst_peer.done_ids[0]);
  t.assert_eq(20020, dst_peer.done_times[0]);
  t.assert_eq(-1, runtime::poll_timeout_ms(srv, state, rt));
}

fn test_live_eagain_recovery(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.epfd = linux::epoll_create();
  t.assert_true(srv.epfd >= 0);
  srv.running = true;
  wire::set_manual_clock(srv, 30_000_000_000);

  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var rt = runtime::Loop {
    frame_interval_ns: 10_000_000,
    ..
  };
  var slow = socket_peer::Peer {};
  var healthy = socket_peer::Peer {};
  t.assert_true(socket_peer::attach(srv, slow));
  t.assert_true(socket_peer::attach(srv, healthy));
  defer {
    socket_peer::close_fd(slow);
    socket_peer::close_fd(healthy);
    core::disconnect_client(srv, rx, tx, state, slow.slot);
    core::disconnect_client(srv, rx, tx, state, healthy.slot);
    runtime::retire_all_completions(state, rt);
    linux::close_fd(srv.epfd);
  }

  let surf, _, ok_bind = socket_peer::send_bind_surface(slow);
  t.assert_true(ok_bind);
  t.assert_true(step_loop(srv, rx, tx, state, rt));
  let _ = socket_peer::drain(slow);
  socket_peer::clear_events(slow);

  for _ in 600 {
    if io::pending_bytes(srv.clients[slow.slot].send) > 0 { break; }
    t.assert_true(socket_peer::send_sync_burst(slow));
    t.assert_true(step_drain(srv, rx, tx, state, rt));
  }
  t.assert_false(srv.clients[slow.slot].closing);
  t.assert_true(srv.clients[slow.slot].want_out);

  let paced_cb, ok_fc = socket_peer::send_frame_commit(slow, surf);
  t.assert_true(ok_fc);
  t.assert_true(step_loop(srv, rx, tx, state, rt));
  let before = io::pending_bytes(srv.clients[slow.slot].send);
  wire::advance_clock(srv, 10_000_000);
  t.assert_true(step_loop(srv, rx, tx, state, rt));
  t.assert_true(io::pending_bytes(srv.clients[slow.slot].send) > before);

  let h_cb, ok_h = socket_peer::send_sync(healthy);
  t.assert_true(ok_h);
  t.assert_true(step_loop(srv, rx, tx, state, rt));
  let _ = socket_peer::drain(healthy);
  t.assert_eq(h_cb, healthy.done_ids[0]);

  var saw_paced = false;
  for _ in 64 {
    let _ = socket_peer::drain(slow);
    for id in slow.done_ids {
      if id == paced_cb { saw_paced = true; }
    }
    socket_peer::clear_events(slow);
    if io::pending_bytes(srv.clients[slow.slot].send) == 0 && saw_paced { break; }
    t.assert_true(step_loop(srv, rx, tx, state, rt));
  }
  t.assert_true(saw_paced);
  t.assert_eq(0, io::pending_bytes(srv.clients[slow.slot].send));
  t.assert_false(srv.clients[slow.slot].want_out);
}

fn test_live_stalled_reader_eviction(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.epfd = linux::epoll_create();
  t.assert_true(srv.epfd >= 0);
  srv.running = true;
  wire::set_manual_clock(srv, 40_000_000_000);

  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var rt = runtime::Loop {};

  var stalled = socket_peer::Peer {};
  var healthy = socket_peer::Peer {};
  t.assert_true(socket_peer::attach(srv, stalled));
  t.assert_true(socket_peer::attach(srv, healthy));
  defer {
    socket_peer::close_fd(stalled);
    socket_peer::close_fd(healthy);
    core::disconnect_client(srv, rx, tx, state, stalled.slot);
    core::disconnect_client(srv, rx, tx, state, healthy.slot);
    runtime::retire_all_completions(state, rt);
    linux::close_fd(srv.epfd);
  }

  for _ in 800 {
    if !srv.clients[stalled.slot].active || srv.clients[stalled.slot].closing { break; }
    t.assert_true(socket_peer::send_sync_burst(stalled));
    t.assert_true(step_drain(srv, rx, tx, state, rt));
  }

  t.assert_true(srv.clients[stalled.slot].active);
  t.assert_true(srv.clients[stalled.slot].closing);
  t.assert_false(srv.clients[stalled.slot].want_in);
  t.assert_true(srv.clients[stalled.slot].close_deadline_ns > 0);

  // healthy peer stays responsive while stalled peer waits on its close deadline
  let h_cb, ok_h = socket_peer::send_sync(healthy);
  t.assert_true(ok_h);
  t.assert_true(step_loop(srv, rx, tx, state, rt));
  let _ = socket_peer::drain(healthy);
  t.assert_eq(h_cb, healthy.done_ids[0]);

  wire::advance_clock(srv, wire::CLOSE_TIMEOUT_NS);
  t.assert_eq(0, runtime::poll_timeout_ms(srv, state, rt));
  t.assert_true(step_loop(srv, rx, tx, state, rt));
  t.assert_false(srv.clients[stalled.slot].active);
  t.assert_eq(1, srv.live_clients);
  t.assert_eq(-1, runtime::poll_timeout_ms(srv, state, rt));
}

fn test_half_close_waits_for_paced_reply(t: goosetest::Test&) {
  var srv = wire::Server {
    epfd: linux::epoll_create(),
    running: true,
    ..
  };
  t.assert_true(srv.epfd >= 0);
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var rt = runtime::Loop {
    frame_interval_ns: 2_000_000,
    ..
  };
  var peer = socket_peer::Peer {};
  defer {
    socket_peer::close_fd(peer);
    core::disconnect_client(srv, rx, tx, state, peer.slot);
    linux::close_fd(srv.epfd);
  }
  wire::set_manual_clock(srv, 4_294_967_295_000_000);
  t.assert_true(socket_peer::attach(srv, peer));
  let surf, sync_id, ok = socket_peer::send_bind_surface(peer);
  t.assert_true(ok);
  let frame_id, sent = socket_peer::send_frame_commit(peer, surf);
  t.assert_true(sent);
  t.assert_true(linux::shut_write(peer.peer_fd));
  t.assert_true(step_loop(srv, rx, tx, state, rt));
  t.assert_true(srv.clients[peer.slot].read_eof);
  t.assert_false(srv.clients[peer.slot].want_in);
  t.assert_eq(2, runtime::poll_timeout_ms(srv, state, rt));
  wire::advance_clock(srv, 2_000_000);
  t.assert_true(step_loop(srv, rx, tx, state, rt));
  t.assert_true(socket_peer::drain(peer) > 0);
  t.assert_eq(2, peer.done_ids.len);
  t.assert_eq(sync_id, peer.done_ids[0]);
  t.assert_eq(frame_id, peer.done_ids[1]);
  t.assert_eq(1, peer.done_times[1]);
  t.assert_eq(0, srv.live_clients);
  t.assert_eq(-1, runtime::poll_timeout_ms(srv, state, rt));
}

fn test_full_hup_drains_multiple_turns(t: goosetest::Test&) {
  var srv = wire::Server {
    epfd: linux::epoll_create(),
    running: true,
    ..
  };
  t.assert_true(srv.epfd >= 0);
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var rt = runtime::Loop {};
  var peer = socket_peer::Peer {};
  defer {
    socket_peer::close_fd(peer);
    core::disconnect_client(srv, rx, tx, state, peer.slot);
    linux::close_fd(srv.epfd);
  }
  t.assert_true(socket_peer::attach(srv, peer));
  for _ in 5 { t.assert_true(socket_peer::send_sync_burst(peer)); }
  socket_peer::close_fd(peer);

  t.assert_true(step_loop(srv, rx, tx, state, rt));
  t.assert_true(srv.clients[peer.slot].active);
  t.assert_true(srv.clients[peer.slot].peer_hup);
  t.assert_true(srv.buffered_mask != 0);
  t.assert_eq(2 + (core::MAX_REQUESTS_PER_DRAIN as u32), srv.clients[peer.slot].next_client_id);
  t.assert_eq(0, srv.flush_mask);
  t.assert_eq(0, io::pending_bytes(srv.clients[peer.slot].send));
  for _ in 8 {
    if srv.live_clients == 0 { break; }
    t.assert_true(step_loop(srv, rx, tx, state, rt));
  }
  t.assert_eq(peer.next_id, srv.clients[peer.slot].next_client_id);
  t.assert_eq(0, srv.live_clients);
  t.assert_eq(0, srv.buffered_mask);
  t.assert_eq(0, srv.close_deadline_mask);
}

fn test_deferred_flush_high_slot_and_reuse(t: goosetest::Test&) {
  var srv = wire::Server {
    epfd: linux::epoll_create(),
    running: true,
    ..
  };
  t.assert_true(srv.epfd >= 0);
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var rt = runtime::Loop {};
  var peer = socket_peer::Peer {};
  defer {
    socket_peer::close_fd(peer);
    core::disconnect_client(srv, rx, tx, state, peer.slot);
    linux::close_fd(srv.epfd);
  }
  for _ in wire::MAX_CLIENTS - 1 { srv.clients.push(wire::Client {}); }
  t.assert_true(socket_peer::attach(srv, peer));
  t.assert_eq(63, peer.slot);
  t.assert_eq(0, wire::slot_bit(64));
  t.assert_eq(0, wire::slot_bit(-1));
  t.assert_false(wire::is_client_tag(0xFFFFFFFFFFFFFFFF));
  t.assert_true(wl::send_callback_done(srv.out_buf, 12, 42));
  wire::queue_events(srv, tx, peer.slot);
  t.assert_eq(0x8000000000000000, srv.flush_mask);
  t.assert_eq(0, runtime::poll_timeout_ms(srv, state, rt));
  t.assert_true(step_loop(srv, rx, tx, state, rt));
  t.assert_eq(12, socket_peer::drain(peer));
  t.assert_eq(42, peer.done_times[0]);

  wire::set_manual_clock(srv, 1_000_000);
  wire::track_close_deadline(srv, peer.slot);
  t.assert_eq(2000, runtime::poll_timeout_ms(srv, state, rt));
  wire::advance_clock(srv, 1_000_000);
  wire::post_error(srv, tx, peer.slot, 1, 0, "test");
  t.assert_eq(2_001_000_000, srv.clients[peer.slot].close_deadline_ns);
  t.assert_eq(0, runtime::poll_timeout_ms(srv, state, rt));
  t.assert_true(step_loop(srv, rx, tx, state, rt));
  t.assert_true(socket_peer::drain(peer) > 0);
  t.assert_true(peer.has_error);
  t.assert_eq(0, srv.live_clients);
  socket_peer::close_fd(peer);
  t.assert_true(socket_peer::attach(srv, peer));
  t.assert_eq(63, peer.slot);
  t.assert_eq(2, srv.clients[peer.slot].gen);
  t.assert_eq(-1, runtime::poll_timeout_ms(srv, state, rt));
  t.assert_eq(0, srv.close_deadline_mask);
  t.assert_eq(0, srv.flush_mask);
}
