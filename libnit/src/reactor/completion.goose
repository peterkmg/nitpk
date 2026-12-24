// Bounded min-heap of delayed runtime completions and ordered frame-batch retirement.
namespace reactor;

import src.ds.handle;

const MAX_COMPLETIONS: i64 = 128;
const MAX_COMPLETION_ID: u64 = 0xFFFFFFFFFFFFFFFF;

// Work item executed independently of client request turns once its deadline arrives.
enum CompletionKind {
  FrameBatch {
    batch: ds::Handle,
  },
  RetireOnly,
}

// One scheduled completion entry ordered in a binary min-heap by `(due_ns, id)`.
struct Completion {
  id: u64 = 0,
  due_ns: i64 = 0,
  kind: CompletionKind = CompletionKind.RetireOnly,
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
    if right < heap.len && heap[right].completion_before(heap[left]) {
      best = right;
    }

    if !heap[best].completion_before(last) { break; }

    heap[idx] = heap[best];
    idx = best;
  }

  heap[idx] = last;
  return top;
}

// Inserts one completion into the min-heap in `O(log K)` preserving `(due_ns, id)` order.
fn push_completion(heap: Completion[>..]&, item: Completion) {
  var idx = heap.len;
  heap.push(item);

  while idx > 0 {
    let parent = (idx - 1) / 2;
    if !item.completion_before(heap[parent]) { break; }

    heap[idx] = heap[parent];
    idx = parent;
  }

  if idx != heap.len - 1 {
    heap[idx] = item;
  }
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
  guard rt.can_schedule_completion() else {
    let reason = if rt.completions.len >= MAX_COMPLETIONS {
      "completion queue full"
    } else {
      "completion id rollover pending drain"
    };

    log::warn("reactor", reason) {
      it.int("queued", rt.completions.len);
    };

    return 0, false;
  }

  return rt.enqueue_completion(kind, due_ns), true;
}

// The caller has reserved capacity and checked rollover before transferring ownership.
fn enqueue_completion(rt: Loop&, kind: CompletionKind, due_ns: i64) -> u64 {
  let id = if rt.next_completion_id == 0 { 1 as u64 } else { rt.next_completion_id };
  rt.next_completion_id = if id == MAX_COMPLETION_ID { 0 } else { id + 1 };

  rt.completions.push_completion(Completion { id: id, due_ns: due_ns, kind: kind });
  rt.stats.completions_scheduled += 1;
  rt.stats.max_queued_completions = max(rt.stats.max_queued_completions, rt.completions.len);

  return id;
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
fn schedule_frame_completion(rt: Loop&, state: wayland::State&, batch: ds::Handle, due_ns: i64) -> u64, bool {
  // verify heap capacity and rollover before taking ownership of the frame batch
  guard rt.can_schedule_completion() else { return 0, false; }
  guard state.detach_frame_batch(batch) else { return 0, false; }

  return rt.enqueue_completion(CompletionKind.FrameBatch { batch: batch }, due_ns), true;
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
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: Loop&,
  batch: ds::Handle,
  time_ms: u32,
) {
  var current = batch;
  var first = true;
  loop {
    let entry = state.frame_batches.live_slot(current);
    if !entry || (first && !entry.detached) {
      if first { rt.stats.completions_stale += 1; }
      return;
    }
    if !first && !entry.ready { return; }

    let next = entry.link.next;
    match wayland::complete_live_batch(srv, tx, state, current, entry, time_ms) {
      Delivered => { rt.stats.completions_delivered += 1; },
      Held => { return; },
      Stale,
      AlreadyRetired => {
        rt.stats.completions_stale += 1;
        return;
      },
    }

    if !next.is_set() { return; }
    current = next;
    first = false;
  }
}

// Retires every remaining completion on shutdown and releases any detached committed frame batches.
//
// **Parameters**
//
// - `state` — Core state owning detached frame batches.
// - `rt` — Runtime scheduler whose active completions are retired.
fn retire_all_completions(state: wayland::State&, rt: Loop&) {
  if rt.completions.len > 0 {
    log::debug("reactor", "retiring pending completions") {
      it.int("count", rt.completions.len);
    };
  }

  rt.has_repaint_deadline = false;
  rt.next_repaint_ns = 0;
  rt.stats.completions_retired += rt.completions.len;

  for &item in rt.completions {
    match item.kind {
      FrameBatch frame => {
        let entry = state.frame_batches.live_slot(frame.batch);
        if entry && entry.detached {
          state.release_live_batch(frame.batch, entry);
        }
      },
      RetireOnly => {},
    }
  }

  rt.completions.clear();
}
