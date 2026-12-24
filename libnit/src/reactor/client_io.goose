// Per-client nonblocking socket I/O turns, buffered-frame draining, deferred flushing, and close expiry.
namespace reactor;

import os;
import std;

import src.ds.handle;

const MAX_READ_ROUNDS: i64 = 4;

// Pure-value client readiness event decoded from an epoll tag or buffered-drain revisit.
struct ClientEvent {
  slot: i32,
  gen: u32,
  flags: u32 = 0,
  defer_flush: bool = false,
}

// Result of reading and dispatching incoming data for a single client turn.
enum InputDrain {
  Disconnected,
  Buffered,
  Drained,
}

// Result of the state-free fast flush pass across a bitmask of client slots (fits in two registers).
struct FastFlush {
  slow: u64 = 0,
  failed: u64 = 0,
}

// Logs a fatal receive-path error and disconnects `slot`.
fn disconnect_read_failure<OnWindow>(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  slot: i32,
  reason: const u8[:],
) -> InputDrain {
  log::warn("reactor", reason) {
    it.int("client", slot);
  };

  wayland::disconnect_client(srv, rx, tx, state, slot, OnWindow);

  return InputDrain.Disconnected;
}

// Reads up to `MAX_READ_ROUNDS` nonblocking chunks from a client socket and dispatches any
// buffered complete Wayland frames, tearing the client down on fatal I/O or stalled full buffer.
fn drain_client_input<DrainRequests, OnWindow>(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  ev: ClientEvent,
) -> InputDrain {
  let slot = ev.slot;
  let start_bytes = state.shm.total_copied_bytes;

  // service the previous read first so a burst cannot grow the receive pool on every revisit
  if (srv.buffered_mask & server::slot_bit(slot)) != 0 {
    if DrainRequests(srv, rx, tx, state, slot, 0 as u64) { return InputDrain.Buffered; }

    let drained_client = srv.live_client(slot, ev.gen);
    if !drained_client || drained_client.closing { return InputDrain.Drained; }
  }

  let readable = (ev.flags & (platform::POLL_IN | platform::POLL_HUP)) != 0;
  let initial_client = srv.live_client(slot, ev.gen);
  if !readable || !initial_client || initial_client.read_eof { return InputDrain.Drained; }

  for _ in MAX_READ_ROUNDS {
    let client = srv.live_client(slot, ev.gen);
    guard client else { return InputDrain.Disconnected; }

    match server::read_chunk(rx, client, srv.allow_client_fds) {
      Err => {
        return disconnect_read_failure(srv, rx, tx, state, slot, "client socket read error; disconnecting", OnWindow);
      },
      BufferFull => {
        // a full span with no dispatchable frame cannot make further progress
        return disconnect_read_failure(srv, rx, tx, state, slot, "client receive buffer full; disconnecting", OnWindow);
      },
      Eof => {
        log::debug("reactor", "client reached EOF") {
          it.int("client", slot);
        };

        client.read_eof = true;
        srv.track_close_deadline(slot);

        break;
      },
      WouldBlock => {
        if client.peer_hup {
          client.read_eof = true;
        }

        break;
      },
      Read => {
        if log::frame_trace_enabled() {
          client.last_read_ns = clock_ns();
        }

        // a new recvmsg does not start a fresh copy budget
        let prior_bytes = state.shm.total_copied_bytes - start_bytes;
        if DrainRequests(srv, rx, tx, state, slot, prior_bytes) { return InputDrain.Buffered; }

        let after_read = srv.live_client(slot, ev.gen);
        if !after_read || after_read.closing { break; }
      },
    }
  }

  return InputDrain.Drained;
}

// Flushes queued outbound bytes for a client after input draining or deferred work and tears it
// down once closing or EOF drain completes.
fn finish_client_turn<OnWindow>(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  ev: ClientEvent,
) {
  let slot = ev.slot;
  srv.clear_flush_request(slot);

  let client = srv.live_client(slot, ev.gen);
  guard client;

  let buffered = (srv.buffered_mask & server::slot_bit(slot)) != 0;
  let eof = client.read_eof && !buffered;

  // a full hangup still permits draining pre-HUP input, including on buffered revisits
  if client.peer_hup {
    if client.closing || eof {
      wayland::disconnect_client(srv, rx, tx, state, slot, OnWindow);
    }

    return;
  }

  // a half-closed peer can still read paced replies until its original close deadline
  let closing = client.closing
    || (eof && !state.has_client_batches(ds::Handle { slot: slot, gen: ev.gen }));

  let pending = client.send.pending_bytes();

  if closing && pending == 0 {
    wayland::disconnect_client(srv, rx, tx, state, slot, OnWindow);
    return;
  }

  if ev.defer_flush && !closing && !client.want_out && pending > 0 && (ev.flags & platform::POLL_OUT) == 0 {
    return;
  }

  // after EAGAIN only a writable notification should retry sendmsg; skip sendmsg when queue is empty
  let retry_send = !client.want_out || (ev.flags & platform::POLL_OUT) != 0;
  let ok = if retry_send && pending > 0 {
    server::flush_client(srv.epfd, tx, slot, client)
  } else {
    server::update_epoll_interest(srv.epfd, slot, client)
  };

  if !ok {
    log::warn("reactor", "client flush or epoll update failed; disconnecting") {
      it.int("client", slot);
    };
  }

  if !ok || (closing && client.send.pending_bytes() == 0) {
    wayland::disconnect_client(srv, rx, tx, state, slot, OnWindow);
  }
}

// Marks a client as having received peer hangup and arms its close deadline.
fn record_client_hangup(srv: server::Server&, slot: i32) {
  log::debug("reactor", "client hangup") {
    it.int("client", slot);
  };

  srv.clients[slot].peer_hup = true;
  srv.track_close_deadline(slot);
}

// Handles one epoll readiness event or buffered-frame revisit for a single client connection.
fn handle_client_event<DrainRequests, OnWindow>(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  ev: ClientEvent,
) {
  // discard stale kernel events before touching a recycled slot's work
  let client = srv.live_client(ev.slot, ev.gen);
  guard client;

  let hup = (ev.flags & platform::POLL_HUP) != 0;

  // disconnect immediately on bare EPOLLERR, but preserve EPOLLHUP pre-hangup drain
  guard hup || (ev.flags & platform::POLL_ERR) == 0 else {
    let _ = disconnect_read_failure(srv, rx, tx, state, ev.slot, "client socket error event; disconnecting", OnWindow);
    return;
  }

  if hup {
    if !client.peer_hup { srv.record_client_hangup(ev.slot); }
    if client.paused {
      wayland::disconnect_client(srv, rx, tx, state, ev.slot, OnWindow);
      return;
    }
  }

  var keep_buffered = false;
  if !client.closing && !client.paused {
    match srv.drain_client_input(rx, tx, state, ev, DrainRequests, OnWindow) {
      Disconnected => { return; },
      Buffered => { keep_buffered = true; },
      Drained => {},
    }
  }

  let bit = server::slot_bit(ev.slot);
  let paused = srv.clients[ev.slot].paused;
  if keep_buffered && !paused {
    srv.buffered_mask = srv.buffered_mask | bit;
  } else {
    srv.buffered_mask = srv.buffered_mask & ~bit;
  }

  if !paused {
    wayland::wake_pending_shm_waiters(srv, state);
  }

  srv.finish_client_turn(rx, tx, state, ev, OnWindow);
}

// Revisits only clients in `pending_mask` that still hold buffered requests from a prior turn.
fn drain_buffered_clients<DrainRequests, OnWindow>(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  pending_mask: u64,
  defer_flush: bool = false,
) {
  var mask = pending_mask;

  while mask != 0 {
    let slot = ctz(mask);

    mask = mask & (mask - 1);

    srv.handle_client_event(rx, tx, state, ClientEvent {
      slot: slot as i32,
      gen: srv.clients[slot].gen,
      defer_flush: defer_flush,
      ..
    }, DrainRequests, OnWindow);
  }
}

// Flushes only clients marked in `srv.flush_mask` outside their own socket-read turn.
fn flush_pending_clients<OnWindow>(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: Loop&,
) -> bool {
  let pending = srv.flush_mask;
  guard pending != 0 else { return false; }

  var count_mask = pending;
  while count_mask != 0 {
    count_mask = count_mask & (count_mask - 1);
    rt.stats.deferred_flushes += 1;
  }

  let res = srv.flush_serviced_fast(tx, pending);
  if res.failed != 0 || res.slow != 0 {
    srv.finish_fast_flush(rx, tx, state, res, OnWindow);
  }

  return true;
}

// Tears down any closing or EOF client marked in `srv.close_deadline_mask` whose bounded drain
// deadline has elapsed.
fn expire_closing_clients<OnWindow>(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  now: i64,
) -> bool {
  var mask = srv.close_deadline_mask;
  var expired = false;

  while mask != 0 {
    let slot = ctz(mask);

    mask = mask & (mask - 1);

    if now >= srv.clients[slot].close_deadline_ns {
      log::warn("reactor", "evicting stalled closing client") {
        it.int("client", slot);
      };

      wayland::disconnect_client(srv, rx, tx, state, slot as i32, OnWindow);
      expired = true;
    }
  }

  return expired;
}

// Fast-path flush for healthy, non-closing serviced clients without touching `wayland::State`.
// Separates slots that failed flush/epoll (`failed`, disconnect directly) from slots that need
// lifecycle-aware `finish_client_turn` handling (`slow`: closing, HUP, or EOF).
fn flush_serviced_fast(srv: server::Server&, tx: slice_pool<u8>&, serviced_mask: u64) -> FastFlush {
  var mask = serviced_mask;
  var res = FastFlush {};

  while mask != 0 {
    let slot = ctz(mask);
    let bit = (1 as u64) << (slot as u64);
    mask = mask & (mask - 1);

    let client = srv.live_client(slot as i32, srv.clients[slot].gen);
    if !client { continue; }

    if client.closing || client.peer_hup || client.read_eof {
      res.slow = res.slow | bit;
      continue;
    }

    srv.clear_flush_request(slot as i32);

    let pending = client.send.pending_bytes();
    if pending == 0 && client.want_in == !client.paused && !client.want_out { continue; }

    let ok = if !client.want_out && pending > 0 {
      server::flush_client(srv.epfd, tx, slot as i32, client)
    } else {
      server::update_epoll_interest(srv.epfd, slot as i32, client)
    };

    if !ok {
      res.failed = res.failed | bit;
    }
  }

  return res;
}

// Completes slow-path disconnection and lifecycle-aware turn finalization for slots flagged by
// `flush_serviced_fast`.
fn finish_fast_flush<OnWindow>(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  res: FastFlush,
) {
  var failed = res.failed;
  while failed != 0 {
    let slot = ctz(failed);
    failed = failed & (failed - 1);

    let client = srv.live_client(slot as i32, srv.clients[slot].gen);
    if !client { continue; }

    log::warn("reactor", "client flush or epoll update failed; disconnecting") {
      it.int("client", slot);
    };

    wayland::disconnect_client(srv, rx, tx, state, slot as i32, OnWindow);
  }

  var slow = res.slow;
  while slow != 0 {
    let slot = ctz(slow);
    slow = slow & (slow - 1);

    let client = srv.live_client(slot as i32, srv.clients[slot].gen);
    if !client { continue; }

    srv.finish_client_turn(rx, tx, state, ClientEvent { slot: slot as i32, gen: srv.clients[slot].gen, .. }, OnWindow);
  }
}
