// Epoll runtime event loop coordinating wire I/O, user FDs, repaint pacing, completions, and flushes.
namespace reactor;

import .client_io;
import .scheduler;
import src.log.log;
import src.platform.os;

// Registers a compositor-owned descriptor (e.g. IPC socket or config watcher) on the event loop.
fn add_user_fd(srv: server::Server&, fd: i32, events: u32, tag: u64) -> bool {
  guard srv.epfd >= 0 && fd >= 0 && server::is_user_tag(tag) else { return false; }
  return platform::poll_add(srv.epfd, fd, events, tag);
}

// Updates interest flags for a compositor-owned descriptor registered on the event loop.
fn mod_user_fd(srv: server::Server&, fd: i32, events: u32, tag: u64) -> bool {
  guard srv.epfd >= 0 && fd >= 0 && server::is_user_tag(tag) else { return false; }
  return platform::poll_mod(srv.epfd, fd, events, tag);
}

// Removes a compositor-owned descriptor from the event loop.
fn del_user_fd(srv: server::Server&, fd: i32) -> bool {
  guard srv.epfd >= 0 && fd >= 0 else { return false; }
  return platform::poll_del(srv.epfd, fd);
}

fn ignore_user_fd(tag: u64, events: u32) {}

// Runs due repaints and completions, flushes sockets and expires close deadlines without polling.
fn tick<OnWindow>(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: Loop&,
) -> bool {
  if state.frame_batches.live == 0 && rt.completions.len == 0 && srv.close_deadline_mask == 0 {
    state.update_repaint_deadline(rt, false, 0);
    return srv.flush_mask != 0 && srv.flush_pending_clients(rx, tx, state, rt, OnWindow);
  }

  let now = srv.now_ns();
  let ran_work = srv.run_due_work(tx, state, rt, now);
  let flushed = srv.flush_mask != 0 && srv.flush_pending_clients(rx, tx, state, rt, OnWindow);
  let expired = srv.close_deadline_mask != 0 && srv.expire_closing_clients(rx, tx, state, now, OnWindow);

  state.update_repaint_deadline(rt, wayland::has_repaint_batches(srv, state, rt.repaint), now);

  return ran_work || flushed || expired;
}

// Dispatches one ready poll event to internal sources, compositor user FDs, or client slots.
fn dispatch_poll_event<DrainRequests, OnWindow, OnUserFd>(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: Loop&,
  ev: platform::PollEvent,
) -> u64 {
  match ev.tag {
    server::TAG_SHM_WORKER => {
      wayland::poll_shm_workers(srv, state);
    },
    server::TAG_GPU_FENCE => {
      rt.gpu_fence_ready = true;
    },
    server::TAG_PARENT => {
      rt.output_event = true;
    },
    server::TAG_LISTEN => {
      match srv.accept_clients() {
        Drained => {},
        Err => { log::error("reactor", "accept4 failed") },
      }
    },
    _ => {
      if server::is_client_tag(ev.tag) {
        let slot = server::tag_slot(ev.tag);

        srv.handle_client_event(rx, tx, state, ClientEvent {
          slot: slot,
          gen: server::tag_gen(ev.tag),
          flags: ev.events,
          defer_flush: true,
        }, DrainRequests, OnWindow);

        return server::slot_bit(slot);
      } else if server::is_user_tag(ev.tag) {
        OnUserFd(ev.tag, ev.events);
      } else {
        wayland::ready_dma_wait(srv, state, ev.tag);
      }
    },
  }

  return 0;
}

// Polls using `rt`'s own 64-event batch buffer, dispatches ready sources and user FDs, and drains
// buffered client requests. Records turn state on `rt.turn` for `flush_and_tick`.
// Only pass `after_tick` when polling immediately after `flush_and_tick` with no intervening changes.
fn poll_and_dispatch<DrainRequests, OnWindow, OnUserFd>(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: Loop&,
  after_tick: bool = false,
) -> bool {
  let timeout = srv.poll_timeout_ms(state, rt, after_tick);
  let n = platform::poll_wait(srv.epfd, rt.events, timeout);

  rt.stats.epoll_waits += 1;

  guard n >= 0 else {
    log::error("reactor", "epoll_wait failed");
    rt.turn = Turn {};
    return false;
  }

  let had_buffered = srv.buffered_mask != 0;
  var serviced: u64 = 0;

  for i in n as i64 {
    let ev = rt.events[i];
    serviced = serviced | srv.dispatch_poll_event(
      rx,
      tx,
      state,
      rt,
      ev,
      DrainRequests,
      OnWindow,
      OnUserFd,
    );
  }

  let pending_buffered = srv.buffered_mask & ~serviced;
  if srv.running && pending_buffered != 0 {
    srv.drain_buffered_clients(rx, tx, state, pending_buffered, true, DrainRequests, OnWindow);
  }

  rt.turn = Turn {
    serviced: serviced,
    pending_buffered: pending_buffered,
    had_buffered: had_buffered,
    checking: rt.recheck_ns != 0,
    polled: n,
  };

  return true;
}

// Flushes replies for clients serviced during `rt.turn`, runs due repaints/completions/close deadlines,
// and updates idle-wakeup accounting.
fn flush_and_tick<OnWindow>(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: Loop&,
) {
  let turn = rt.turn;
  let flush_set = turn.serviced | turn.pending_buffered;

  if srv.running && flush_set != 0 {
    let res = srv.flush_serviced_fast(tx, flush_set);
    if res.failed != 0 || res.slow != 0 {
      srv.finish_fast_flush(rx, tx, state, res, OnWindow);
    }
  }

  let did_work = srv.running && srv.tick(rx, tx, state, rt, OnWindow);

  if turn.polled == 0 && !turn.had_buffered && !did_work && !turn.checking {
    rt.stats.idle_wakeups += 1;
  }
}

// Executes one full poll iteration with custom lifecycle, user-FD, and output servicing hooks.
// Preserves submit-before-reply-flush turn order so GPU work overlaps socket I/O.
fn step<DrainRequests, OnWindow, OnUserFd, ServiceOutput>(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: Loop&,
) -> bool {
  guard srv.poll_and_dispatch(
    rx,
    tx,
    state,
    rt,
    DrainRequests,
    OnWindow,
    OnUserFd,
  ) else { return false; }

  if srv.running {
    // submit ready output work before flushing replies so GPU work overlaps socket I/O
    guard ServiceOutput(srv, state, rt) else { return false; }
    srv.flush_and_tick(rx, tx, state, rt, OnWindow);
  }

  return true;
}
