// Controllable-clock output repaint pacing, due-work execution, and epoll timeout calculation.
namespace reactor;

import std;

import .completion;
import src.platform.os;
import src.wayland.dispatch;

const DEFAULT_FRAME_INTERVAL_NS: i64 = 16_666_667;
const NS_PER_MS: i64 = 1_000_000;
const MAX_EPOLL_TIMEOUT_MS: i32 = 60_000;
const MAX_EPOLL_TIMEOUT_NS: i64 = MAX_EPOLL_TIMEOUT_MS * NS_PER_MS;
const POLL_BATCH_CAP: i64 = 64;

// Lightweight runtime counters for deterministic deadline verification and idle-wakeup checks.
struct Stats {
  epoll_waits: i64 = 0,
  idle_wakeups: i64 = 0,
  repaints_run: i64 = 0,
  batches_delivered: i64 = 0,
  completions_scheduled: i64 = 0,
  completions_delivered: i64 = 0,
  completions_stale: i64 = 0,
  completions_retired: i64 = 0,
  deferred_flushes: i64 = 0,
  max_queued_batches: i64 = 0,
  max_queued_completions: i64 = 0,
}

// Per-turn readiness accounting recorded by `poll_and_dispatch` and consumed by `flush_and_tick`.
struct Turn {
  serviced: u64 = 0,
  pending_buffered: u64 = 0,
  had_buffered: bool = false,
  checking: bool = false,
  polled: i32 = 0,
}

// Root scheduler state owning output pacing deadlines, poll batch storage, completions, and counters.
root struct Loop {
  frame_interval_ns: i64 = DEFAULT_FRAME_INTERVAL_NS,
  has_repaint_deadline: bool = false,
  next_repaint_ns: i64 = 0,
  has_last_repaint: bool = false,
  last_repaint_ns: i64 = 0,
  next_completion_id: u64 = 1,
  completions: Completion[>..] = [],
  stats: Stats = Stats {},
  repaint: wayland::Repaint = wayland::Repaint {},
  output_event: bool = false,
  // optional neutral deadline for out-of-band output retirement checks
  recheck_ns: i64 = 0,
  gpu_fence_ready: bool = false,
  events: platform::PollEvent[POLL_BATCH_CAP] = default<platform::PollEvent[POLL_BATCH_CAP]>(),
  turn: Turn = Turn {},
}

// Arms or disarms the next output repaint deadline based on whether any eligible visible surface
// currently holds committed frame callbacks. Leaves the timer disarmed when idle.
//
// **Parameters**
//
// - `state` — Core state owning committed frame batches.
// - `rt` — Runtime scheduler whose repaint deadline is synchronized.
// - `eligible` — Whether any surface can receive a repaint.
// - `now` — Current timestamp in nanoseconds.
fn update_repaint_deadline(state: wayland::State&, rt: Loop&, eligible: bool, now: i64) {
  if state.max_frame_batches > rt.stats.max_queued_batches {
    rt.stats.max_queued_batches = state.max_frame_batches;
  }

  if !eligible {
    rt.has_repaint_deadline = false;
    rt.next_repaint_ns = 0;
    return;
  }

  if rt.has_repaint_deadline { return; }

  let interval = if rt.frame_interval_ns > 0 { rt.frame_interval_ns } else { 1 };
  rt.has_repaint_deadline = true;

  let next = server::deadline_after(rt.last_repaint_ns, interval);
  if rt.has_last_repaint && now < next {
    rt.next_repaint_ns = next;
  } else {
    rt.next_repaint_ns = server::deadline_after(now, interval);
  }
}

// Executes due output repaints and due independent completions at timestamp `now`.
//
// **Parameters**
//
// - `srv` — Wire server owning client slots and wire objects.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning surfaces and committed frame batches.
// - `rt` — Runtime scheduler owning repaint deadlines and completions.
// - `now` — Current timestamp in nanoseconds.
//
// **Returns**
//
// `true` if a repaint opportunity or at least one completion executed, `false` otherwise.
fn run_due_work(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: Loop&,
  now: i64,
) -> bool {
  var ran = false;
  let time_ms = (now / NS_PER_MS) as! u32;

  if rt.has_repaint_deadline && now >= rt.next_repaint_ns {
    rt.has_repaint_deadline = false;
    rt.next_repaint_ns = 0;

    let delivered = wayland::deliver_repaint_batches(srv, tx, state, time_ms, rt.repaint);
    if delivered > 0 {
      rt.has_last_repaint = true;
      rt.last_repaint_ns = now;
      rt.stats.repaints_run += 1;
      rt.stats.batches_delivered += delivered;
      ran = true;
    }
  }

  while rt.completions.len > 0 && rt.completions[0].due_ns <= now {
    let item = rt.completions.pop_next_completion();
    rt.stats.completions_retired += 1;

    match item.kind {
      FrameBatch frame => { srv.complete_ready_batches(tx, state, rt, frame.batch, time_ms) },
      RetireOnly => {},
    }

    ran = true;
  }

  return ran;
}

// Computes the next `epoll_wait` timeout in milliseconds from buffered input, output repaint
// deadlines, the min-heap root completion (even with zero live clients), and active close
// deadlines. Skips clock reads and client scans completely when idle.
//
// **Parameters**
//
// - `srv` — Wire server owning active close-deadline bitmask and clock control.
// - `state` — Core state owning eligible committed frame batches.
// - `rt` — Runtime scheduler owning repaint deadlines and completions.
// - `after_tick` — Reuse the deadline only when nothing changed since the preceding tick.
//
// **Returns**
//
// `0` when work is already due or buffered, `-1` when completely idle, or `1..=60000` ms.
fn poll_timeout_ms(srv: server::Server&, state: wayland::State&, rt: Loop&, after_tick: bool = false) -> i32 {
  if srv.buffered_mask != 0 || srv.flush_mask != 0 { return 0; }

  let has_frames = if after_tick {
    rt.has_repaint_deadline
  } else {
    wayland::has_repaint_batches(srv, state, rt.repaint)
  };
  if rt.recheck_ns == 0 && !has_frames && rt.completions.len == 0 && srv.close_deadline_mask == 0 {
    if !after_tick { state.update_repaint_deadline(rt, false, 0); }
    return -1;
  }

  let now = srv.now_ns();
  if !after_tick { state.update_repaint_deadline(rt, has_frames, now); }

  var earliest = server::MAX_TIME_NS;

  if rt.has_repaint_deadline {
    earliest = rt.next_repaint_ns;
  }

  if rt.completions.len > 0 {
    earliest = min(earliest, rt.completions[0].due_ns);
  }

  if rt.recheck_ns != 0 {
    earliest = min(earliest, rt.recheck_ns);
  }

  var mask = srv.close_deadline_mask;
  while mask != 0 {
    let slot = ctz(mask);
    mask = mask & (mask - 1);
    earliest = min(earliest, srv.clients[slot].close_deadline_ns);
  }

  if earliest <= now { return 0; }

  // round up to the next millisecond so epoll_wait does not wake early and spin
  let diff = earliest - now;
  if diff >= MAX_EPOLL_TIMEOUT_NS { return MAX_EPOLL_TIMEOUT_MS; }

  let rem_ms = (diff + NS_PER_MS - 1) / NS_PER_MS;
  return rem_ms as i32;
}
