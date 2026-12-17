// Top-level epoll runtime event loop coordinating wire I/O, repaint pacing, completions, and deferred flushes.
namespace runtime;

import .client_io;
import .scheduler;
import src.log.log;

// Runs due repaints and completions, flushes sockets and expires close deadlines without polling.
// Uses the server clock in both the event loop and manual-clock tests.
//
// **Parameters**
//
// - `srv` — Wire server holding client slots and clock state.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `rt` — Runtime scheduler.
//
// **Returns**
//
// `true` if any repaint, completion, deferred flush, or close expiration ran.
fn tick(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  rt: Loop&,
) -> bool {
  if state.live_frame_batches == 0 && rt.completions.len == 0 && srv.close_deadline_mask == 0 {
    update_repaint_deadline(state, rt, false, 0);
    return flush_pending_clients(srv, rx, tx, state, rt);
  }

  let now = wire::now_ns(srv);
  let ran_work = run_due_work(srv, tx, state, rt, now);
  let flushed = flush_pending_clients(srv, rx, tx, state, rt);
  let expired = expire_closing_clients(srv, rx, tx, state, now);

  update_repaint_deadline(state, rt, core::has_repaint_batches(srv, state, rt.link.repaint), now);

  return ran_work || flushed || expired;
}

// Dispatches one ready `epoll_wait` event to the parent link, signal fd, listener, or client slot.
//
// **Parameters**
//
// - `srv` — Open wire server owning signalfd, listening socket, and client slots.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `rt` — Runtime scheduler owning the nested handoff link.
// - `ev` — Ready poll event returned by `linux::epoll_wait`.
// - `DrainRequests` — Per-client frame drainer returning `true` when more buffered frames remain.
//
// **Returns**
//
// Slot bit for a serviced client event, or `0` for non-client events.
fn dispatch_poll_event<DrainRequests>(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  rt: Loop&,
  ev: linux::PollEvent,
) -> u64 {
  match ev.tag {
    wire::TAG_SHM_WORKER => {
      core::poll_shm_workers(srv, state);
    },

    wire::TAG_GPU_FENCE => {
      rt.gpu_fence_ready = true;
    },

    wire::TAG_PARENT => {
      if !receive_parent(srv, tx, state, rt.link) {
        log::warn("runtime", "nested output worker channel closed");
        srv.running = false;
      }
    },

    wire::TAG_SIGNAL => {
      if linux::signalfd_drain(srv.sig_fd) {
        log::info("runtime", "received shutdown signal");
        srv.running = false;
      }
    },

    wire::TAG_LISTEN => {
      match wire::accept_clients(srv) {
        Drained => {},
        Err => log::error("runtime", "accept4 failed"),
      }
    },

    _ => {
      if wire::is_client_tag(ev.tag) {
        let slot = wire::tag_slot(ev.tag);

        handle_client_event(srv, rx, tx, state, ClientEvent {
          slot: slot,
          gen: wire::tag_gen(ev.tag),
          flags: ev.events,
        }, DrainRequests);

        return wire::slot_bit(slot);
      }
    },
  }

  return 0;
}

// Executes one full `epoll_wait` iteration of the runtime loop: waits up to the earliest
// deadline, dispatches ready FDs, drains buffered frames, runs due repaints and completions,
// flushes deferred outbound traffic, expires stalled closing clients, hands off nested scenes,
// and invokes the caller's optional output servicing hook.
//
// **Parameters**
//
// - `srv` — Open wire server owning epoll, signalfd, listen socket, and client table.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `rt` — Runtime scheduler owning pacing deadlines, completions and counters.
// - `events` — Reusable scratch array for `linux::epoll_wait`.
// - `DrainRequests` — Per-client frame drainer returning `true` when more buffered frames remain.
// - `ServiceOutput` — Compile-time output servicing callback invoked after `send_scene`.
//
// **Returns**
//
// `true` if the iteration succeeded.
// `false` on fatal polling, nested channel, or output servicing failure.
fn step_with_output<DrainRequests, ServiceOutput>(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  rt: Loop&,
  events: linux::PollEvent[:],
) -> bool {
  let timeout = poll_timeout_ms(srv, state, rt);
  let n = linux::epoll_wait(srv.epfd, events, timeout);

  rt.stats.epoll_waits += 1;

  guard n >= 0 else {
    log::error("runtime", "epoll_wait failed");
    return false;
  }

  let had_buffered = srv.buffered_mask != 0;
  var serviced: u64 = 0;

  for i in n as i64 {
    serviced = serviced | dispatch_poll_event(srv, rx, tx, state, rt, events[i], DrainRequests);
  }

  let pending_buffered = srv.buffered_mask & ~serviced;
  if srv.running && pending_buffered != 0 {
    drain_buffered_clients(srv, rx, tx, state, pending_buffered, DrainRequests);
  }

  if srv.running {
    let did_work = tick(srv, rx, tx, state, rt);
    let checking = rt.recheck_ns != 0;

    guard send_scene(srv, tx, state, rt.link) else {
      log::error("runtime", "nested scene handoff failed");
      return false;
    }

    guard ServiceOutput(srv, state, rt) else { return false; }

    // arm or run due frame callbacks if the in-thread output just released repaint credit
    if srv.running && (srv.flush_mask != 0 || (state.live_frame_batches > 0 && !rt.has_repaint_deadline)) {
      let _ = tick(srv, rx, tx, state, rt);
    }

    if n == 0 && !had_buffered && !did_work && !checking {
      rt.stats.idle_wakeups += 1;
    }
  }

  return true;
}

// Executes one full `epoll_wait` iteration of the runtime loop without an in-thread output hook.
//
// **Parameters**
//
// - `srv` — Open wire server owning epoll, signalfd, listen socket, and client table.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `rt` — Runtime scheduler owning pacing deadlines, completions and counters.
// - `events` — Reusable scratch array for `linux::epoll_wait`.
// - `DrainRequests` — Per-client frame drainer returning `true` when more buffered frames remain.
//
// **Returns**
//
// `true` if the iteration succeeded.
// `false` on fatal polling or nested channel failure.
fn step<DrainRequests>(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  rt: Loop&,
  events: linux::PollEvent[:],
) -> bool {
  return step_with_output(srv, rx, tx, state, rt, events, DrainRequests) {
    s,
    st,
    loop_rt => true
  };
}

// Runs the compositor epoll event loop with an in-thread output hook until shutdown or fatal error.
//
// **Parameters**
//
// - `srv` — Open wire server owning epoll, signalfd, listen socket, and client table.
// - `rx` — Shared receive byte pool for client sockets.
// - `tx` — Shared transmit byte pool for client sockets.
// - `state` — Core Wayland protocol entity state.
// - `control` — Nested worker endpoint, or -1 when headless or standalone.
// - `restrict_repaint` — Whether frame callback pacing waits for output repaint credit.
// - `ServiceOutput` — Compile-time output servicing callback invoked each iteration.
//
// **Returns**
//
// `true` on shutdown.
// `false` on fatal polling, nested channel, or output servicing failure.
fn run_with_output<ServiceOutput>(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  control: i32,
  restrict_repaint: bool,
) -> bool {
  if state.pixels {
    let _ = core::start_shm_workers(state, srv.epfd);
  }
  defer core::stop_shm_workers(srv, state);

  var rt = Loop {};
  rt.link.control = control;
  rt.link.repaint.restricted = restrict_repaint;
  defer retire_all_completions(state, rt);

  var events: linux::PollEvent[64] = [linux::PollEvent {
    tag: 0,
    events: 0
  }; 64];

  while srv.running {
    guard step_with_output(srv, rx, tx, state, rt, events, core::drain_requests, ServiceOutput) else { return false; }
  }

  return true;
}

// Runs the compositor epoll event loop until a shutdown signal or parent worker exit.
//
// **Parameters**
//
// - `srv` — Open wire server owning epoll, signalfd, listen socket, and client table.
// - `rx` — Shared receive byte pool for client sockets.
// - `tx` — Shared transmit byte pool for client sockets.
// - `state` — Core Wayland protocol entity state.
// - `control` — Nested worker endpoint, or -1 when headless.
//
// **Returns**
//
// `true` on shutdown. The caller collects the parent worker result separately.
// `false` on fatal polling or nested channel failure.
fn run(srv: wire::Server&, rx: slice_pool<u8>&, tx: slice_pool<u8>&, state: core::State&, control: i32) -> bool {
  return run_with_output(srv, rx, tx, state, control, control >= 0) {
    s,
    st,
    loop_rt => true
  };
}
