// Per-client nonblocking socket I/O turns, buffered-frame draining, deferred flushing, and close expiry.
namespace runtime;

import os;
import std;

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

// Reads up to `MAX_READ_ROUNDS` nonblocking chunks from a client socket and dispatches any
// buffered complete Wayland frames, tearing the client down on fatal I/O or stalled full buffer.
//
// **Parameters**
//
// - `srv` — Wire server holding client slots and wire object state.
// - `rx` — Shared receive byte pool for client sockets.
// - `tx` — Shared transmit byte pool for generated reply events.
// - `state` — Core Wayland protocol entity state.
// - `ev` — Validated client event carrying the slot and epoll readiness flags.
// - `DrainRequests` — Per-client frame drainer returning `true` when more buffered frames remain.
//
// **Returns**
//
// `InputDrain.Disconnected` if the client was torn down.
// `InputDrain.Buffered` if another turn is needed to dispatch buffered requests.
// `InputDrain.Drained` if the next request needs more input.
fn drain_client_input<DrainRequests>(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  ev: ClientEvent,
) -> InputDrain {
  let slot = ev.slot;
  let start_bytes = state.shm.total_copied_bytes;

  // service the previous read first so a burst cannot grow the receive pool on every revisit
  if (srv.buffered_mask & wire::slot_bit(slot)) != 0 {
    if DrainRequests(srv, rx, tx, state, slot, 0 as u64) { return InputDrain.Buffered; }

    let drained_client = wire::live_client(srv, slot, ev.gen);
    if !drained_client || drained_client.closing { return InputDrain.Drained; }
  }

  let readable = (ev.flags & (linux::EPOLLIN | linux::EPOLLHUP)) != 0;
  let initial_client = wire::live_client(srv, slot, ev.gen);
  if !readable || !initial_client || initial_client.read_eof { return InputDrain.Drained; }

  for _ in MAX_READ_ROUNDS {
    let client = wire::live_client(srv, slot, ev.gen);
    guard client else { return InputDrain.Disconnected; }

    match wire::read_chunk(rx, client, srv.allow_client_fds) {
      Err => {
        log::warn("runtime", "client socket read error; disconnecting") {
          it.int("client", slot);
        };
        core::disconnect_client(srv, rx, tx, state, slot);
        return InputDrain.Disconnected;
      },

      BufferFull => {
        // a full span with no dispatchable frame cannot make further progress
        log::warn("runtime", "client receive buffer full; disconnecting") {
          it.int("client", slot);
        };
        core::disconnect_client(srv, rx, tx, state, slot);
        return InputDrain.Disconnected;
      },

      Eof => {
        log::debug("runtime", "client reached EOF") {
          it.int("client", slot);
        };
        client.read_eof = true;
        wire::track_close_deadline(srv, slot);
        break;
      },

      WouldBlock => {
        if client.peer_hup { client.read_eof = true; }
        break;
      },

      Read => {
        if log::frame_trace_enabled() { client.last_read_ns = clock_ns(); }
        // a new recvmsg does not start a fresh copy budget
        let prior_bytes = state.shm.total_copied_bytes - start_bytes;
        if DrainRequests(srv, rx, tx, state, slot, prior_bytes) { return InputDrain.Buffered; }
        let after_read = wire::live_client(srv, slot, ev.gen);
        if !after_read || after_read.closing { break; }
      },
    }
  }

  return InputDrain.Drained;
}

// Flushes queued outbound bytes for a client after input draining or deferred work and tears it
// down once closing or EOF drain completes.
//
// **Parameters**
//
// - `srv` — Wire server holding epoll FD and client slots.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core Wayland protocol entity state.
// - `ev` — Validated client event, including write readiness.
fn finish_client_turn(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  ev: ClientEvent,
) {
  let slot = ev.slot;
  wire::clear_flush_request(srv, slot);

  let client = wire::live_client(srv, slot, ev.gen);
  guard client;

  let buffered = (srv.buffered_mask & wire::slot_bit(slot)) != 0;
  let eof = client.read_eof && !buffered;

  // a full hangup still permits draining pre-HUP input, including on buffered revisits
  if client.peer_hup {
    if client.closing || eof { core::disconnect_client(srv, rx, tx, state, slot); }
    return;
  }

  // a half-closed peer can still read paced replies until its original close deadline
  let closing = client.closing
    || (eof && !core::has_client_batches(state, core::make_handle(slot, ev.gen)));
  let pending = io::pending_bytes(client.send);

  if closing && pending == 0 {
    core::disconnect_client(srv, rx, tx, state, slot);
    return;
  }

  if ev.defer_flush && !closing && !client.want_out && pending > 0 && (ev.flags & linux::EPOLLOUT) == 0 {
    return;
  }

  // after EAGAIN only a writable notification should retry sendmsg; skip sendmsg when queue is empty
  let retry_send = !client.want_out || (ev.flags & linux::EPOLLOUT) != 0;
  let ok = if retry_send && pending > 0 {
    wire::flush_client(srv.epfd, tx, slot, client)
  } else {
    wire::update_epoll_interest(srv.epfd, slot, client)
  };

  if !ok {
    log::warn("runtime", "client flush or epoll update failed; disconnecting") {
      it.int("client", slot);
    };
  }

  if !ok || (closing && io::pending_bytes(client.send) == 0) {
    core::disconnect_client(srv, rx, tx, state, slot);
  }
}

// Handles one epoll readiness event or buffered-frame revisit for a single client connection.
// Coordinates error/HUP handling, input draining, nonblocking reply flushing, and deferred close.
//
// **Parameters**
//
// - `srv` — Wire server holding epoll FD and client slots.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core Wayland protocol entity state.
// - `ev` — Client slot, expected generation counter, and epoll event flags.
// - `DrainRequests` — Per-client frame drainer returning `true` when more buffered frames remain.
fn handle_client_event<DrainRequests>(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  ev: ClientEvent,
) {
  // discard stale kernel events before touching a recycled slot's work
  let client = wire::live_client(srv, ev.slot, ev.gen);
  guard client;

  let hup = (ev.flags & linux::EPOLLHUP) != 0;

  // disconnect immediately on bare EPOLLERR, but preserve EPOLLHUP pre-hangup drain
  guard hup || (ev.flags & linux::EPOLLERR) == 0 else {
    log::warn("runtime", "client socket error event; disconnecting") {
      it.int("client", ev.slot);
    };
    core::disconnect_client(srv, rx, tx, state, ev.slot);
    return;
  }

  let bit = wire::slot_bit(ev.slot);
  let was_closing = client.closing;
  if hup && !client.peer_hup {
    log::debug("runtime", "client hangup") {
      it.int("client", ev.slot);
    };
    client.peer_hup = true;
    wire::track_close_deadline(srv, ev.slot);
  }

  if client.paused && hup {
    core::disconnect_client(srv, rx, tx, state, ev.slot);
    return;
  }

  if !was_closing && !client.paused {
    match drain_client_input(srv, rx, tx, state, ev, DrainRequests) {
      Disconnected => { return; },
      Buffered => { srv.buffered_mask = srv.buffered_mask | bit; },
      Drained => { srv.buffered_mask = srv.buffered_mask & ~bit; },
    }
  } else {
    srv.buffered_mask = srv.buffered_mask & ~bit;
  }

  if srv.clients[ev.slot].paused {
    srv.buffered_mask = srv.buffered_mask & ~bit;
  } else {
    if state.shm_workers.wait_len > 0 && state.shm_workers.inflight < core::SHM_MAX_INFLIGHT {
      core::wake_shm_waiters(srv, state);
    }
    if state.shm_meta.wait_len > 0 && !state.shm_meta.inflight {
      core::wake_shm_meta_waiters(srv, state);
    }
  }

  finish_client_turn(srv, rx, tx, state, ev);
}

// Revisits only clients in `pending_mask` that still hold buffered requests from a prior turn
// and were not already serviced by epoll in the current step.
//
// **Parameters**
//
// - `srv` — Wire server holding the client table and buffered request mask.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core Wayland protocol entity state.
// - `pending_mask` — Bitmask of buffered client slots eligible for a revisit in this step.
// - `DrainRequests` — Per-client frame drainer returning `true` when more buffered frames remain.
fn drain_buffered_clients<DrainRequests>(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  pending_mask: u64,
  defer_flush: bool = false,
) {
  var mask = pending_mask;

  while mask != 0 {
    let slot = ctz(mask);

    mask = mask & (mask - 1);

    handle_client_event(srv, rx, tx, state, ClientEvent {
      slot: slot as i32,
      gen: srv.clients[slot].gen,
      defer_flush: defer_flush,
      ..
    }, DrainRequests);
  }
}

// Flushes only clients marked in `srv.flush_mask` outside their own socket-read turn,
// returning in `O(1)` when no deferred flushes are pending.
//
// **Parameters**
//
// - `srv` — Wire server holding epoll FD, client slots, and `flush_mask`.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `rt` — Runtime scheduler whose deferred-flush counter is incremented.
//
// **Returns**
//
// `true` if at least one live socket client was flushed or torn down, `false` otherwise.
fn flush_pending_clients(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  rt: Loop&,
) -> bool {
  var mask = srv.flush_mask;
  let flushed = mask != 0;

  while mask != 0 {
    let slot = ctz(mask);

    mask = mask & (mask - 1);
    rt.stats.deferred_flushes += 1;

    finish_client_turn(srv, rx, tx, state, ClientEvent {
      slot: slot as i32,
      gen: srv.clients[slot].gen,
      ..
    });
  }

  return flushed;
}

// Tears down any closing or EOF client marked in `srv.close_deadline_mask` whose bounded drain
// deadline has elapsed, returning in `O(1)` when no close deadlines are armed.
//
// **Parameters**
//
// - `srv` — Wire server holding client slots and `close_deadline_mask`.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core Wayland protocol entity state.
// - `now` — Current timestamp in nanoseconds.
//
// **Returns**
//
// `true` if at least one expired client was torn down, `false` otherwise.
fn expire_closing_clients(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  now: i64,
) -> bool {
  var mask = srv.close_deadline_mask;
  var expired = false;

  while mask != 0 {
    let slot = ctz(mask);

    mask = mask & (mask - 1);

    if now >= srv.clients[slot].close_deadline_ns {
      log::warn("runtime", "evicting stalled closing client") {
        it.int("client", slot);
      };
      core::disconnect_client(srv, rx, tx, state, slot as i32);
      expired = true;
    }
  }

  return expired;
}

// Flushes outbound replies queued by clients serviced before `ServiceOutput` so GPU submission
// starts before socket writes.
fn flush_serviced_clients(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  serviced_mask: u64,
) {
  var mask = serviced_mask;
  while mask != 0 {
    let slot = ctz(mask);
    mask = mask & (mask - 1);
    let client = wire::live_client(srv, slot as i32, srv.clients[slot].gen);
    if !client { continue; }
    if io::pending_bytes(client.send) == 0 && !client.closing && !client.peer_hup { continue; }
    finish_client_turn(srv, rx, tx, state, ClientEvent {
      slot: slot as i32,
      gen: srv.clients[slot].gen,
      ..
    });
  }
}
