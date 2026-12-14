// Controllable-clock output repaint pacing, min-heap completion queue, and epoll timeout calculation.
namespace runtime;

import std;

import .nested;
import src.render.offscreen;

const DEFAULT_FRAME_INTERVAL_NS: i64 = 16_666_667;
const MAX_COMPLETIONS: i64 = 128;
const NS_PER_MS: i64 = 1_000_000;
const MAX_EPOLL_TIMEOUT_MS: i32 = 60_000;
const MAX_EPOLL_TIMEOUT_NS: i64 = MAX_EPOLL_TIMEOUT_MS * NS_PER_MS;

// Work item executed independently of client request turns once its deadline arrives.
enum CompletionKind {
  FrameBatch {
    batch: core::Handle,
  },
  RetireOnly,
}

// One scheduled completion entry ordered in a binary min-heap by `(due_ns, id)`.
struct Completion {
  id: u64 = 0,
  due_ns: i64 = 0,
  kind: CompletionKind = CompletionKind.RetireOnly,
}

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

// Root scheduler state owning output pacing deadlines, a min-heap of pending completions, and counters.
root struct Loop {
  frame_interval_ns: i64 = DEFAULT_FRAME_INTERVAL_NS,
  has_repaint_deadline: bool = false,
  next_repaint_ns: i64 = 0,
  has_last_repaint: bool = false,
  last_repaint_ns: i64 = 0,
  next_completion_id: u64 = 1,
  completions: Completion[>..] = [],
  stats: Stats = Stats {},
  // the controlled offscreen backend borrows a device until its last submission drains
  device: render::Device&? = null,
  output: render::Offscreen = render::Offscreen {},
  surface: core::Handle = core::Handle {},
  link: Handoff = Handoff {},
  recheck_ns: i64 = 0,
}

// Reports whether completion `left` precedes `right` in strict ascending `(due_ns, id)` order.
//
// **Parameters**
//
// - `left` — First completion entry.
// - `right` — Second completion entry.
//
// **Returns**
//
// `true` if `left` should execute before `right`.
fn completion_before(left: const Completion&, right: const Completion&) -> bool {
  left.due_ns < right.due_ns || (left.due_ns == right.due_ns && left.id < right.id)
}

// Pops the earliest `(due_ns, id)` completion from the min-heap in `O(log K)`.
//
// **Parameters**
//
// - `heap` — Non-empty completion min-heap.
//
// **Returns**
//
// Root completion entry with minimum `(due_ns, id)`.
fn pop_next_completion(heap: Completion[>..]&) -> Completion {
  let top = heap[0];
  let last = heap.pop();
  if heap.len == 0 { return top; }

  var idx: i64 = 0;
  loop {
    let left = idx * 2 + 1;
    if left >= heap.len { break; }

    var best = left;
    let right = left + 1;
    if right < heap.len && completion_before(heap[right], heap[left]) {
      best = right;
    }

    if !completion_before(heap[best], last) { break; }

    heap[idx] = heap[best];
    idx = best;
  }

  heap[idx] = last;
  return top;
}

// Reports whether the completion min-heap can accept another entry without exceeding `MAX_COMPLETIONS`
// or wrapping `next_completion_id` while live completions remain queued.
//
// **Parameters**
//
// - `rt` — Runtime loop owning the bounded completion min-heap.
//
// **Returns**
//
// `true` if another completion can be queued safely, `false` otherwise.
fn can_schedule_completion(rt: Loop&) -> bool {
  rt.completions.len < MAX_COMPLETIONS && (rt.next_completion_id != 0 || rt.completions.len == 0)
}

// Enqueues a completion item into the min-heap in `O(log K)`, enforcing `MAX_COMPLETIONS`
// and ID-rollover safety. Use `schedule_frame_completion` for `FrameBatch` completions so
// batch ownership is detached atomically.
//
// **Parameters**
//
// - `rt` — Runtime loop owning the bounded completion min-heap.
// - `kind` — Completion payload to execute or retire when due.
// - `due_ns` — Target timestamp in nanoseconds on the server clock.
//
// **Returns**
//
// Non-zero completion ID and `true` if queued, or `(0, false)` if capacity or rollover blocked it.
fn schedule_completion(rt: Loop&, kind: CompletionKind, due_ns: i64) -> u64, bool {
  // check capacity and ID rollover before mutating the heap
  guard can_schedule_completion(rt) else { return 0, false; }

  let id = if rt.next_completion_id == 0 { 1 as u64 } else { rt.next_completion_id };
  rt.next_completion_id = if id == 0xFFFFFFFFFFFFFFFF { 0 } else { id + 1 };

  let item = Completion {
    id: id,
    due_ns: due_ns,
    kind: kind,
  };

  var idx = rt.completions.len;
  rt.completions.push(item);

  while idx > 0 {
    let parent = (idx - 1) / 2;
    if !completion_before(item, rt.completions[parent]) {
      break;
    }

    rt.completions[idx] = rt.completions[parent];
    idx = parent;
  }

  if idx != rt.completions.len - 1 {
    rt.completions[idx] = item;
  }

  rt.stats.completions_scheduled += 1;

  if rt.completions.len > rt.stats.max_queued_completions {
    rt.stats.max_queued_completions = rt.completions.len;
  }

  return id, true;
}

// Detaches a committed frame batch from the surface repaint queue and schedules it as a delayed
// completion due at `due_ns`. Verifies capacity and ID rollover before detaching so failures are atomic.
//
// **Parameters**
//
// - `rt` — Runtime loop owning the bounded completion queue.
// - `state` — Core state owning the committed frame batch pool.
// - `batch` — Generation-checked handle of the committed batch to detach.
// - `due_ns` — Target completion timestamp in nanoseconds.
//
// **Returns**
//
// Non-zero completion ID and `true` if detached and scheduled.
// `(0, false)` if capacity, ID rollover or batch ownership prevents scheduling.
fn schedule_frame_completion(rt: Loop&, state: core::State&, batch: core::Handle, due_ns: i64) -> u64, bool {
  // verify heap capacity and rollover before taking ownership of the frame batch
  guard can_schedule_completion(rt) else { return 0, false; }
  guard core::detach_frame_batch(state, batch) else { return 0, false; }

  return schedule_completion(rt, CompletionKind.FrameBatch {
    batch: batch
  }, due_ns);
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
fn update_repaint_deadline(state: core::State&, rt: Loop&, eligible: bool, now: i64) {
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
  let next = wire::deadline_after(rt.last_repaint_ns, interval);
  if rt.has_last_repaint && now < next {
    rt.next_repaint_ns = next;
  } else {
    rt.next_repaint_ns = wire::deadline_after(now, interval);
  }
}

// Finishes one submission and any consecutive successors that completed early on the same surface.
//
// **Parameters**
//
// - `srv` — Wire server owning client slots and wire objects.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning the ordered surface batches.
// - `rt` — Scheduler collecting delivery counters.
// - `batch` — Batch owned by the due completion.
// - `time_ms` — Current monotonic millisecond timestamp.
fn complete_ready_batches(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: core::State&,
  rt: Loop&,
  batch: core::Handle,
  time_ms: u32,
) {
  guard core::is_live(state.frame_batches, batch) && state.frame_batches[batch.slot].detached else {
    rt.stats.completions_stale += 1;
    return;
  }

  var current = batch;
  loop {
    let next = state.frame_batches[current.slot].next;
    match core::complete_frame_batch(srv, tx, state, current, time_ms) {
      Delivered => { rt.stats.completions_delivered += 1; },
      Held => { return; },
      Stale,
      AlreadyRetired => {
        rt.stats.completions_stale += 1;
        return;
      },
    }

    guard core::is_live(state.frame_batches, next) && state.frame_batches[next.slot].ready;

    current = next;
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
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: core::State&,
  rt: Loop&,
  now: i64,
) -> bool {
  var ran = false;
  let time_ms = (now / NS_PER_MS) as! u32;

  if rt.has_repaint_deadline && now >= rt.next_repaint_ns {
    rt.has_repaint_deadline = false;
    rt.next_repaint_ns = 0;

    let delivered = core::deliver_visible_batches(srv, tx, state, time_ms, rt.link.repaint);
    if delivered > 0 {
      rt.has_last_repaint = true;
      rt.last_repaint_ns = now;
      rt.stats.repaints_run += 1;
      rt.stats.batches_delivered += delivered;
      ran = true;
    }
  }

  while rt.completions.len > 0 && rt.completions[0].due_ns <= now {
    let item = pop_next_completion(rt.completions);
    rt.stats.completions_retired += 1;

    match item.kind {
      FrameBatch frame => complete_ready_batches(srv, tx, state, rt, frame.batch, time_ms),
      RetireOnly => {},
    }

    ran = true;
  }

  return ran;
}

// Retires every remaining completion on shutdown and releases any detached committed frame batches.
//
// **Parameters**
//
// - `state` — Core state owning detached frame batches.
// - `rt` — Runtime scheduler whose active completions are retired.
fn retire_all_completions(state: core::State&, rt: Loop&) {
  rt.has_repaint_deadline = false;
  rt.next_repaint_ns = 0;
  rt.stats.completions_retired += rt.completions.len;

  for &item in rt.completions {
    match item.kind {
      FrameBatch frame => {
        if core::is_live(state.frame_batches, frame.batch) && state.frame_batches[frame.batch.slot].detached {
          core::release_frame_batch(state, frame.batch);
        }
      },
      RetireOnly => {},
    }
  }

  rt.completions.clear();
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
//
// **Returns**
//
// `0` when work is already due or buffered, `-1` when completely idle, or `1..=60000` ms.
fn poll_timeout_ms(srv: wire::Server&, state: core::State&, rt: Loop&) -> i32 {
  if srv.buffered_mask != 0 || srv.flush_mask != 0 { return 0; }

  let has_frames = core::has_repaint_batches(srv, state, rt.link.repaint);
  if rt.recheck_ns == 0 && !has_frames && rt.completions.len == 0 && srv.close_deadline_mask == 0 {
    update_repaint_deadline(state, rt, false, 0);
    return -1;
  }

  let now = wire::now_ns(srv);
  update_repaint_deadline(state, rt, has_frames, now);

  var earliest = wire::MAX_TIME_NS;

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
