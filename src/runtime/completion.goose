// Bounded min-heap of delayed runtime completions and ordered frame-batch retirement.
namespace runtime;

const MAX_COMPLETIONS: i64 = 128;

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
  guard can_schedule_completion(rt) else {
    log::warn("runtime", "completion queue full") {
      it.int("queued", rt.completions.len);
    };
    return 0, false;
  }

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
  let initial = core::live_slot(state.frame_batches, batch);
  guard initial && initial.detached else {
    rt.stats.completions_stale += 1;
    return;
  }

  var current = batch;
  loop {
    let entry = core::live_slot(state.frame_batches, current);
    guard entry else { return; }

    let next = entry.next;
    match core::complete_frame_batch(srv, tx, state, current, time_ms) {
      Delivered => { rt.stats.completions_delivered += 1; },
      Held => { return; },
      Stale,
      AlreadyRetired => {
        rt.stats.completions_stale += 1;
        return;
      },
    }

    let following = core::live_slot(state.frame_batches, next);
    guard following && following.ready else { return; }

    current = next;
  }
}

// Retires every remaining completion on shutdown and releases any detached committed frame batches.
//
// **Parameters**
//
// - `state` — Core state owning detached frame batches.
// - `rt` — Runtime scheduler whose active completions are retired.
fn retire_all_completions(state: core::State&, rt: Loop&) {
  if rt.completions.len > 0 {
    log::debug("runtime", "retiring pending completions") {
      it.int("count", rt.completions.len);
    };
  }

  rt.has_repaint_deadline = false;
  rt.next_repaint_ns = 0;
  rt.stats.completions_retired += rt.completions.len;

  for &item in rt.completions {
    match item.kind {
      FrameBatch frame => {
        let entry = core::live_slot(state.frame_batches, frame.batch);
        if entry && entry.detached {
          core::release_frame_batch(state, frame.batch);
        }
      },
      RetireOnly => {},
    }
  }

  rt.completions.clear();
}
