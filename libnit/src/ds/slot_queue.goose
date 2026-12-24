// Bounded, deduplicated FIFO ring of slot indices in `0..63` backed by a `u64` membership bitmask.
namespace ds;

const SLOT_QUEUE_CAP: i64 = 64;

// Bounded FIFO ring of unique slot indices (`0..63`) with O(1) membership checks.
struct SlotQueue64 {
  ring: i32[SLOT_QUEUE_CAP] = [-1; SLOT_QUEUE_CAP],
  head: i64 = 0,
  len: i64 = 0,
  mask: u64 = 0,
}

// Computes the membership bit for a slot index in `0..63`, or `0` if out of range.
inline fn slot_queue_bit(slot: i32) -> u64 {
  if slot < 0 || slot >= SLOT_QUEUE_CAP { return 0; }
  return (1 as u64) << (slot as u64);
}

// Reports whether `queue` currently holds no queued slots.
inline fn slot_queue_is_empty(queue: const SlotQueue64&) -> bool {
  return queue.len == 0;
}

// Reports whether `slot` is currently present in `queue`.
inline fn slot_queue_contains(queue: const SlotQueue64&, slot: i32) -> bool {
  let bit = slot_queue_bit(slot);
  return bit != 0 && (queue.mask & bit) != 0;
}

// Appends `slot` to the tail of `queue` if valid, not already queued, and within capacity.
//
// **Parameters**
//
// - `queue` - Target bounded FIFO slot ring.
// - `slot` - Slot index in `0..63` to enqueue.
//
// **Returns**
//
// `true` if `slot` was newly enqueued, `false` if invalid, duplicate, or full.
fn slot_queue_push(queue: SlotQueue64&, slot: i32) -> bool {
  let bit = slot_queue_bit(slot);
  guard bit != 0 && (queue.mask & bit) == 0 && queue.len < SLOT_QUEUE_CAP else { return false; }

  let tail = (queue.head + queue.len) % SLOT_QUEUE_CAP;
  queue.ring[tail] = slot;
  queue.len += 1;
  queue.mask = queue.mask | bit;

  return true;
}

// Pops and returns the oldest queued slot index from `queue`, or `-1` when empty.
//
// **Parameters**
//
// - `queue` - Target bounded FIFO slot ring.
//
// **Returns**
//
// Oldest queued slot index (`0..63`), or `-1` if `queue` is empty.
fn slot_queue_pop(queue: SlotQueue64&) -> i32 {
  if queue.len == 0 { return -1; }

  let slot = queue.ring[queue.head];
  queue.ring[queue.head] = -1;
  queue.head = (queue.head + 1) % SLOT_QUEUE_CAP;
  queue.len -= 1;

  if queue.len == 0 { queue.head = 0; }

  queue.mask = queue.mask & ~slot_queue_bit(slot);

  return slot;
}

// Removes `slot` from `queue` while preserving FIFO order of remaining entries.
//
// **Parameters**
//
// - `queue` - Target bounded FIFO slot ring.
// - `slot` - Slot index to remove if present.
//
// **Returns**
//
// `true` if `slot` was present and removed, `false` otherwise.
fn slot_queue_remove(queue: SlotQueue64&, slot: i32) -> bool {
  let bit = slot_queue_bit(slot);
  if bit == 0 || (queue.mask & bit) == 0 { return false; }

  queue.mask = queue.mask & ~bit;
  var kept: i64 = 0;

  for i in queue.len {
    let idx = (queue.head + i) % SLOT_QUEUE_CAP;
    let candidate = queue.ring[idx];
    if candidate != slot {
      let dst = (queue.head + kept) % SLOT_QUEUE_CAP;
      queue.ring[dst] = candidate;
      kept += 1;
    }
  }

  for i in kept..queue.len {
    let idx = (queue.head + i) % SLOT_QUEUE_CAP;
    queue.ring[idx] = -1;
  }

  queue.len = kept;
  if kept == 0 { queue.head = 0; }

  return true;
}

// Resets `queue` to an empty state.
inline fn slot_queue_clear(queue: SlotQueue64&) {
  queue = SlotQueue64 {};
}
