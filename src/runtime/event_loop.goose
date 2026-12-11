// Top-level epoll runtime event loop coordinating wire I/O and core protocol dispatch.
namespace runtime;

const MAX_READ_ROUNDS: i64 = 4;

// Pure-value client readiness event decoded from an epoll tag or buffered-drain revisit.
struct ClientEvent {
  slot: i32,
  gen: u32,
  flags: u32,
}

// Result of reading and dispatching incoming data for a single client turn.
enum InputDrain {
  Disconnected,
  Active {
    more_work: bool,
    kernel_drained: bool,
  },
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
// - `slot` — Validated active client slot index.
// - `ev_flags` — Epoll event bitmask for this client (`0` during buffered-drain revisits).
//
// **Returns**
//
// `InputDrain.Disconnected` if the client was torn down.
// `InputDrain.Active` with whether buffered frames remain (`more_work`) and whether receiving
// reached EOF or `EAGAIN` (`kernel_drained`).
fn drain_client_input(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  slot: i32,
  ev_flags: u32,
) -> InputDrain {
  var more_work = false;
  var kernel_drained = false;

  // drain readable input even when linux co-reports EPOLLHUP alongside EPOLLIN
  if !srv.clients[slot].read_eof && (ev_flags & (linux::EPOLLIN | linux::EPOLLHUP)) != 0 {
    for _ in MAX_READ_ROUNDS {
      match wire::read_client_chunk(rx, srv.clients[slot]) {
        Err => {
          core::teardown_client(srv, rx, tx, state, slot);
          return InputDrain.Disconnected;
        },
        Eof => {
          kernel_drained = true;
          srv.clients[slot].read_eof = true;
          wire::arm_close_deadline(srv.clients[slot]);
          more_work = core::drain_client_messages(srv, rx, tx, state, slot);
          break;
        },
        WouldBlock => {
          kernel_drained = true;
          if wire::recv_pending(srv.clients[slot]) >= wire::HEADER_BYTES {
            more_work = core::drain_client_messages(srv, rx, tx, state, slot);
          }
          break;
        },
        BufferFull => {
          more_work = core::drain_client_messages(srv, rx, tx, state, slot);
          if srv.clients[slot].closing {
            break;
          }

          if !more_work && wire::recv_pending(srv.clients[slot]) >= wire::RECV_BUF_CAP {
            // receive buffer is full with no complete frame, so progress is impossible
            core::teardown_client(srv, rx, tx, state, slot);
            return InputDrain.Disconnected;
          }
        },
        Read => {
          more_work = core::drain_client_messages(srv, rx, tx, state, slot);
          if srv.clients[slot].closing {
            break;
          }
        },
      }
    }
  } else if wire::recv_pending(srv.clients[slot]) >= wire::HEADER_BYTES {
    more_work = core::drain_client_messages(srv, rx, tx, state, slot);
  }

  return InputDrain.Active {
    more_work: more_work,
    kernel_drained: kernel_drained,
  };
}

// Flushes queued outbound bytes for a client after input draining and tears it down once
// closing or EOF drain completes.
//
// **Parameters**
//
// - `srv` — Wire server holding epoll FD and client slots.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core Wayland protocol entity state.
// - `slot` — Active client slot index.
// - `more_work` — Whether complete buffered requests remain to be drained on a future turn.
//
// **Returns**
//
// `true` if the client remains alive with buffered requests needing another turn.
fn finish_client_turn(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  slot: i32,
  more_work: bool,
) -> bool {
  if !wire::flush_client_io(srv.epfd, tx, slot, srv.clients[slot]) {
    core::teardown_client(srv, rx, tx, state, slot);
    return false;
  }

  if srv.clients[slot].closing {
    if wire::send_pending(srv.clients[slot]) == 0 {
      core::teardown_client(srv, rx, tx, state, slot);
    }
    return false;
  }

  if srv.clients[slot].read_eof && !more_work && wire::send_pending(srv.clients[slot]) == 0 {
    core::teardown_client(srv, rx, tx, state, slot);
    return false;
  }

  return more_work;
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
//
// **Returns**
//
// `true` if the client still has buffered frames or unread pre-HUP bytes needing another turn.
fn handle_client_event(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  ev: ClientEvent,
) -> bool {
  // if slot index is out of range, ignore event and return false
  guard ev.slot >= 0 && ev.slot < srv.clients.len else { return false; }

  // if client slot is inactive or generation mismatched, ignore stale event
  guard srv.clients[ev.slot].active && srv.clients[ev.slot].gen == ev.gen else { return false; }

  if (ev.flags & linux::EPOLLERR) != 0 {
    core::teardown_client(srv, rx, tx, state, ev.slot);
    return false;
  }

  let saw_hup = (ev.flags & linux::EPOLLHUP) != 0;

  // closing clients only flush queued fatal error bytes and never process new input
  if srv.clients[ev.slot].closing {
    let flushed = !saw_hup && wire::flush_client_io(srv.epfd, tx, ev.slot, srv.clients[ev.slot]);
    if !flushed || wire::send_pending(srv.clients[ev.slot]) == 0 {
      core::teardown_client(srv, rx, tx, state, ev.slot);
    }
    return false;
  }

  var more_work = false;
  var kernel_drained = false;
  match drain_client_input(srv, rx, tx, state, ev.slot, ev.flags) {
    Disconnected => { return false; },
    Active a => {
      more_work = a.more_work;
      kernel_drained = a.kernel_drained;
    },
  }

  if saw_hup {
    // peer closed socket on EPOLLHUP; skip writes and mark read_eof only after recv drains kernel buffer
    if kernel_drained {
      srv.clients[ev.slot].read_eof = true;
      wire::arm_close_deadline(srv.clients[ev.slot]);
      if !more_work {
        core::teardown_client(srv, rx, tx, state, ev.slot);
        return false;
      }
    }
    return true;
  }

  return finish_client_turn(srv, rx, tx, state, ev.slot, more_work);
}

// Revisits active non-closing clients that still hold buffered frame headers after a
// fairness-bounded dispatch turn so burst traffic drains without waiting for new socket reads.
//
// **Parameters**
//
// - `srv` — Wire server holding the client table.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core Wayland protocol entity state.
//
// **Returns**
//
// `true` if any client still has buffered work remaining for the next loop iteration.
fn drain_buffered_clients(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
) -> bool {
  var more_work = false;
  for i in srv.clients.len {
    if srv.clients[i].active && !srv.clients[i].closing && wire::recv_pending(srv.clients[i]) >= wire::HEADER_BYTES {
      let ev = ClientEvent {
        slot: i as i32,
        gen: srv.clients[i].gen,
        flags: 0,
      };
      if handle_client_event(srv, rx, tx, state, ev) {
        more_work = true;
      }
    }
  }

  return more_work;
}

// Tears down any closing or EOF client whose bounded shutdown drain deadline has elapsed
// so stalled or unresponsive peers cannot hold client slots or I/O spans indefinitely.
//
// **Parameters**
//
// - `srv` — Wire server holding the client table.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core Wayland protocol entity state.
fn expire_closing_clients(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
) {
  // if no clients are connected, skip scanning the client table
  guard srv.live_clients > 0;

  // fetch clock_ns lazily only when a client actually has an active close deadline
  var now: i64 = 0;
  for i in srv.clients.len {
    let c .= srv.clients[i];
    if c.active && (c.closing || c.read_eof) && c.close_deadline_ns > 0 {
      if now == 0 {
        now = clock_ns();
      }
      if now >= c.close_deadline_ns {
        core::teardown_client(srv, rx, tx, state, i as i32);
      }
    }
  }
}

// Computes the next `epoll_wait` timeout in milliseconds from pending buffered work and active
// close deadlines, returning `0` for immediate polling, `-1` for indefinite block, or `1..=60000` ms.
//
// **Parameters**
//
// - `srv` — Wire server whose active closing/EOF clients supply close deadlines.
// - `pending_work` — `true` when at least one client still has buffered frames to drain immediately.
//
// **Returns**
//
// Timeout in milliseconds to pass directly to `linux::epoll_wait`.
fn compute_timeout_ms(srv: wire::Server&, pending_work: bool) -> i32 {
  if pending_work { return 0; }
  if srv.live_clients == 0 { return -1; }

  var earliest: i64 = 0;
  for i in srv.clients.len {
    let c .= srv.clients[i];
    if c.active && (c.closing || c.read_eof) && c.close_deadline_ns > 0 {
      if earliest == 0 || c.close_deadline_ns < earliest {
        earliest = c.close_deadline_ns;
      }
    }
  }

  if earliest == 0 { return -1; }

  let now = clock_ns();
  if earliest <= now { return 0; }

  // round up to the next millisecond so epoll_wait does not wake early and spin
  let rem_ms = (earliest - now + 999_999) / 1_000_000;
  if rem_ms > 60_000 { return 60_000; }

  return rem_ms as i32;
}

// Runs the compositor epoll event loop until a shutdown signal (`SIGINT`/`SIGTERM`) arrives.
// Coordinates accepting clients, draining requests, flushing replies, and expiring stalled closes.
//
// **Parameters**
//
// - `srv` — Open wire server owning epoll, signalfd, listen socket, and client table.
// - `rx` — Shared receive byte pool for client sockets.
// - `tx` — Shared transmit byte pool for client sockets.
// - `state` — Core Wayland protocol entity state.
//
// **Returns**
//
// `true` on clean signal-driven shutdown.
// `false` on fatal `epoll_wait` failure.
fn run(srv: wire::Server&, rx: slice_pool<u8>&, tx: slice_pool<u8>&, state: core::State&) -> bool {
  var events: linux::PollEvent[64] = [linux::PollEvent {
    tag: 0,
    events: 0
  }; 64];

  var pending_work = false;

  while srv.running {
    let timeout = compute_timeout_ms(srv, pending_work);
    let n = linux::epoll_wait(srv.epfd, events, timeout);

    // if epoll_wait fails with an unrecoverable error, log to stderr and abort event loop
    guard n >= 0 else {
      write_stderr("nitpk: epoll_wait failed\n");
      return false;
    }

    let had_buffered = pending_work;
    pending_work = false;

    for i in n as i64 {
      let ev = events[i];
      match ev.tag {
        wire::TAG_SIGNAL => {
          if linux::signalfd_drain(srv.sig_fd) {
            srv.running = false;
          }
        },
        wire::TAG_LISTEN => {
          match wire::accept_pending(srv) {
            Drained => {},
            Err => write_stderr("nitpk: accept4 failed\n"),
          }
        },
        _ => {
          if wire::is_client_tag(ev.tag) {
            let client_ev = ClientEvent {
              slot: wire::slot_of_tag(ev.tag),
              gen: wire::gen_of_tag(ev.tag),
              flags: ev.events,
            };
            if handle_client_event(srv, rx, tx, state, client_ev) {
              pending_work = true;
            }
          }
        },
      }
    }

    if srv.running && (pending_work || had_buffered) {
      pending_work = drain_buffered_clients(srv, rx, tx, state);
    }

    if srv.running {
      expire_closing_clients(srv, rx, tx, state);
    }
  }

  return true;
}
