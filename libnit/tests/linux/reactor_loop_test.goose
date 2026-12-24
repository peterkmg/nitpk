// Live socketpair and epoll tests for frame pacing, delayed completions, half-close, and full HUP drain.
namespace reactor_loop_test;

import slice_pool;

import goosetest;
import native.linux;
import src.platform.os;
import src.reactor.event_loop;
import src.reactor.scheduler;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import src.wayland.wl.frame;
import tests.common.live.peer;
import tests.common.os_fd;

fn test_quiet_reader_busy_peer_and_idle_sleep(t: goosetest::Test&) {
  var srv = server::Server {};
  live::init_server(t, srv);
  srv.set_manual_clock(10_000_000_000);

  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var rt = reactor::Loop { frame_interval_ns: 16_000_000, .. };

  var quiet = live::Peer {};
  var busy = live::Peer {};
  t.assert_true(live::attach(srv, quiet));
  t.assert_true(live::attach(srv, busy));
  defer {
    quiet.close_fd();
    busy.close_fd();
    reactor::retire_all_completions(state, rt);
    live::teardown_server(srv, rx, tx, state);
  }

  let surf, bind_sync, ok_bind = quiet.send_bind_surface();
  t.assert_true(ok_bind);
  t.assert_true(live::step(srv, rx, tx, state, rt));
  let _ = quiet.drain();
  live::assert_sync_done(t, quiet, bind_sync);

  let cb1, cb2, sync1 = quiet.send_two_frames_and_sync(surf);
  t.assert_ne(0, sync1);

  t.assert_true(live::step(srv, rx, tx, state, rt));
  let _ = quiet.drain();
  live::assert_sync_done(t, quiet, sync1);
  t.assert_eq(16, reactor::poll_timeout_ms(srv, state, rt));

  // busy peer completes 20 syncs while quiet peer sends nothing else
  for _ in 20 {
    let scb, ok_b = busy.send_sync();
    t.assert_true(ok_b);
    t.assert_true(live::step(srv, rx, tx, state, rt));
    let _ = busy.drain();
    live::assert_sync_done(t, busy, scb);
  }
  t.assert_eq(0, quiet.drain());

  srv.advance_clock(16_000_000);
  t.assert_true(live::step(srv, rx, tx, state, rt));
  t.assert_true(rt.stats.deferred_flushes >= 1);
  t.assert_eq(0, rt.stats.idle_wakeups);
  t.assert_true(quiet.drain() > 0);
  t.assert_eq(2, quiet.done_ids.len);
  t.assert_eq(cb1, quiet.done_ids[0]);
  t.assert_eq(cb2, quiet.done_ids[1]);
  t.assert_eq(10016, quiet.done_times[0]);
  t.assert_eq(-1, reactor::poll_timeout_ms(srv, state, rt));
}

fn test_delayed_completion_after_source_closes(t: goosetest::Test&) {
  var srv = server::Server {};
  live::init_server(t, srv);
  srv.set_manual_clock(20_000_000_000);

  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var rt = reactor::Loop {};

  var src_peer = live::Peer {};
  var dst_peer = live::Peer {};
  t.assert_true(live::attach(srv, src_peer));
  t.assert_true(live::attach(srv, dst_peer));
  defer {
    src_peer.close_fd();
    dst_peer.close_fd();
    reactor::retire_all_completions(state, rt);
    live::teardown_server(srv, rx, tx, state);
  }

  let surf_a, _, ok_a = src_peer.send_bind_surface();
  let surf_b, _, ok_b = dst_peer.send_bind_surface();
  t.assert_true(ok_a);
  t.assert_true(ok_b);
  t.assert_true(live::step(srv, rx, tx, state, rt));
  let _ = src_peer.drain();
  let _ = dst_peer.drain();
  src_peer.clear_events();
  dst_peer.clear_events();

  let _, ok_fa = src_peer.send_frame_commit(surf_a);
  let cb_b, ok_fb = dst_peer.send_frame_commit(surf_b);
  t.assert_true(ok_fa);
  t.assert_true(ok_fb);
  t.assert_true(live::step(srv, rx, tx, state, rt));

  let ha, ok_ha = wayland::resolve_object(srv, state, src_peer.slot, surf_a, wayland::ObjectKind.Surface);
  let hb, ok_hb = wayland::resolve_object(srv, state, dst_peer.slot, surf_b, wayland::ObjectKind.Surface);
  t.assert_true(ok_ha);
  t.assert_true(ok_hb);
  let bha, ok_bha = state.latest_frame_batch(ha);
  let bhb, ok_bhb = state.latest_frame_batch(hb);
  t.assert_true(ok_bha);
  t.assert_true(ok_bhb);
  let _, s_a = rt.schedule_frame_completion(state, bha, 20_010_000_000);
  let _, s_b = rt.schedule_frame_completion(state, bhb, 20_020_000_000);
  t.assert_true(s_a);
  t.assert_true(s_b);

  src_peer.close_fd();
  wayland::disconnect_client(srv, rx, tx, state, src_peer.slot);

  srv.advance_clock(10_000_000);
  t.assert_true(live::step(srv, rx, tx, state, rt));
  t.assert_eq(1, rt.stats.completions_stale);
  t.assert_eq(0, dst_peer.drain());

  srv.advance_clock(10_000_000);
  t.assert_true(live::step(srv, rx, tx, state, rt));
  t.assert_eq(1, rt.stats.completions_delivered);
  t.assert_true(dst_peer.drain() > 0);
  t.assert_eq(cb_b, dst_peer.done_ids[0]);
  t.assert_eq(20020, dst_peer.done_times[0]);
  t.assert_eq(-1, reactor::poll_timeout_ms(srv, state, rt));
}

fn test_half_close_waits_for_paced_reply(t: goosetest::Test&) {
  var srv = server::Server {};
  live::init_server(t, srv);
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var rt = reactor::Loop { frame_interval_ns: 2_000_000, .. };
  var peer = live::Peer {};
  defer {
    peer.close_fd();
    live::teardown_server(srv, rx, tx, state);
  }
  srv.set_manual_clock(4_294_967_295_000_000);
  t.assert_true(live::attach(srv, peer));
  let surf, sync_id, ok = peer.send_bind_surface();
  t.assert_true(ok);
  let frame_id, sent = peer.send_frame_commit(surf);
  t.assert_true(sent);
  t.assert_true(platform::shutdown_write(peer.peer_fd));
  t.assert_true(live::step(srv, rx, tx, state, rt));
  t.assert_true(srv.clients[peer.slot].read_eof);
  t.assert_false(srv.clients[peer.slot].want_in);
  t.assert_eq(2, reactor::poll_timeout_ms(srv, state, rt));
  srv.advance_clock(2_000_000);
  t.assert_true(live::step(srv, rx, tx, state, rt));
  t.assert_true(peer.drain() > 0);
  t.assert_eq(2, peer.done_ids.len);
  t.assert_eq(sync_id, peer.done_ids[0]);
  t.assert_eq(frame_id, peer.done_ids[1]);
  t.assert_eq(1, peer.done_times[1]);
  t.assert_eq(0, srv.live_clients);
  t.assert_eq(-1, reactor::poll_timeout_ms(srv, state, rt));
}

fn test_full_hup_drains_multiple_turns(t: goosetest::Test&) {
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
  t.assert_true(live::attach(srv, peer));
  for _ in 5 { t.assert_true(peer.send_sync_burst()); }
  peer.close_fd();

  t.assert_true(live::step(srv, rx, tx, state, rt));
  t.assert_true(srv.clients[peer.slot].active);
  t.assert_true(srv.clients[peer.slot].peer_hup);
  t.assert_true(srv.buffered_mask != 0);
  t.assert_eq(2 + (wayland::MAX_REQUESTS_PER_DRAIN as u32), srv.clients[peer.slot].next_client_id);
  t.assert_eq(0, srv.flush_mask);
  t.assert_eq(0, srv.clients[peer.slot].send.pending_bytes());
  for _ in 8 {
    if srv.live_clients == 0 { break; }
    t.assert_true(live::step(srv, rx, tx, state, rt));
  }
  t.assert_eq(peer.next_id, srv.clients[peer.slot].next_client_id);
  t.assert_eq(0, srv.live_clients);
  t.assert_eq(0, srv.buffered_mask);
  t.assert_eq(0, srv.close_deadline_mask);
}

fn test_user_fd_dispatch(t: goosetest::Test&) {
  var srv = server::Server {};
  live::init_server(t, srv);
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var rt = reactor::Loop {};
  defer live::teardown_server(srv, rx, tx, state);

  let pipe_r, pipe_w = os_fd::make_pipe(t);
  defer platform::close_fd(pipe_r);
  defer platform::close_fd(pipe_w);

  // reserved internal and client tags must be rejected
  t.assert_false(reactor::add_user_fd(srv, pipe_r, platform::POLL_IN, server::TAG_LISTEN));
  t.assert_false(reactor::add_user_fd(srv, pipe_r, platform::POLL_IN, server::CLIENT_TAG_OFFSET));

  let tag = server::TAG_USER_BASE + 7;
  t.assert_true(reactor::add_user_fd(srv, pipe_r, platform::POLL_IN, tag));
  t.assert_true(platform::write_fd(pipe_w, "x"));

  var got_tag: u64 = 0;
  var got_events: u32 = 0;
  var hits: i32 = 0;

  fn on_user(u_tag: u64, u_events: u32) {
    got_tag = u_tag;
    got_events = u_events;
    hits += 1;
  }

  fn no_out(s: server::Server&, st: wayland::State&, loop_rt: reactor::Loop&) -> bool {
    return true;
  }

  fn check_dispatch(expected_tag: u64, expected_hits: i32) {
    let ok = reactor::step(
      srv,
      rx,
      tx,
      state,
      rt,
      wayland::drain_requests,
      wayland::default_window_event,
      on_user,
      no_out,
    );
    t.assert_true(ok);
    t.assert_eq(expected_hits, hits);
    t.assert_eq(expected_tag, got_tag);
  }

  check_dispatch(tag, 1);
  t.assert_true((got_events & platform::POLL_IN) != 0);

  let next_tag = server::TAG_USER_BASE + 9;
  t.assert_true(reactor::mod_user_fd(srv, pipe_r, platform::POLL_IN, next_tag));
  check_dispatch(next_tag, 2);

  t.assert_true(reactor::del_user_fd(srv, pipe_r));
}

// Verifies that when `flush_serviced_fast` sends all pending bytes and `update_epoll_interest`
// subsequently fails (e.g. a resumed client whose epoll registration is gone), the slow path
// immediately disconnects the client instead of dropping the error on an empty send queue.
fn test_fast_flush_epoll_error_after_send(t: goosetest::Test&) {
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
  t.assert_true(live::attach(srv, peer));
  let slot = peer.slot;

  // simulate a resumed paused client (`want_in == false`) with a queued small reply
  srv.clients[slot].want_in = false;
  let small_reply: u8[8] = [1, 0, 0, 0, 8, 0, 0, 0];
  t.assert_true(io::append_bytes(tx, srv.clients[slot].send, small_reply, server::SEND_BUF_CAP, server::SEND_BUF_CAP));
  srv.request_flush(slot);

  // remove the client's fd from epoll so `poll_mod` fails after `send_msg` drains all 8 bytes
  t.assert_true(platform::poll_del(srv.epfd, srv.clients[slot].fd));

  rt.turn = reactor::Turn { serviced: server::slot_bit(slot), .. };
  reactor::flush_and_tick(srv, rx, tx, state, rt, wayland::default_window_event);

  t.assert_false(srv.clients[slot].active);
  t.assert_eq(0, srv.live_clients);
  t.assert_eq(0, srv.flush_mask);
  t.assert_eq(0, srv.close_deadline_mask);
}
