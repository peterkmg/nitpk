// Generation-checked entity handles and recycled slot-pool helpers.
namespace core;

// Generation-checked handle referencing an entity slot in a core::State pool.
struct Handle {
  slot: i32 = -1,
  gen: u32 = 0,
}

// Constructs a generation-checked handle from a pool slot index and generation counter.
//
// **Parameters**
//
// - `slot` — Zero-based entity pool slot index.
// - `gen` — Non-zero slot generation counter.
//
// **Returns**
//
// `Handle` containing `(slot, gen)`.
fn make_handle(slot: i32, gen: u32) -> Handle {
  Handle {
    slot: slot,
    gen: gen
  }
}

// Checks for a non-null handle. Use `is_live` to validate it against its pool.
//
// **Parameters**
//
// - `handle` — Generation-checked entity handle to test.
//
// **Returns**
//
// `true` if `handle` is non-null, `false` for a default or cleared `Handle`.
fn is_set(handle: Handle) -> bool { handle.slot >= 0 && handle.gen != 0 }

// Reports whether two handles identify the same non-null slot and generation.
//
// **Parameters**
//
// - `left` — First handle to compare.
// - `right` — Second handle to compare.
//
// **Returns**
//
// `true` if both handles are non-null and match in slot and generation.
fn same_handle(left: Handle, right: Handle) -> bool {
  is_set(left) && left.slot == right.slot && left.gen == right.gen
}

// Advances a pool slot generation counter, wrapping from `0xFFFFFFFF` to `1` so `0` stays reserved.
//
// **Parameters**
//
// - `gen` — Previous generation counter stored in the recycled slot.
//
// **Returns**
//
// Next non-zero generation counter.
fn next_gen(gen: u32) -> u32 {
  if gen == 0xFFFFFFFF { 1 } else { gen + 1 }
}

// Peeks the exact `Handle` (`slot`, `gen`) that `commit_slot` will populate next without mutating the pool.
// Callers bind the wire object using this handle first so bind failures need no pool rollback.
//
// **Parameters**
//
// - `items` — Entity pool backing array.
// - `free` — Free-list of recycled slot indices for `items`.
//
// **Returns**
//
// `Handle` for the next slot (`gen = 1` if fresh, or `next_gen` of the top recycled slot).
fn next_handle<T>(items: T[>..]&, free: i64[>..<]&) -> Handle {
  if free.len == 0 {
    return make_handle(items.len as i32, 1);
  }

  let slot = free[free.len - 1] as i32;

  return make_handle(slot, next_gen(items[slot].gen));
}

// Commits a new entity into the slot previously peeked by `next_handle` and increments `live`.
//
// **Parameters**
//
// - `items` — Entity pool backing array.
// - `free` — Free-list of recycled slot indices for `items`.
// - `live` — Live entity count incremented after insertion.
// - `value` — Initialized entity record to store in the slot.
fn commit_slot<T>(items: T[>..]&, free: i64[>..<]&, live: i64&, value: T) {
  if free.len > 0 {
    let slot = free.pop();
    items[slot] = value;
  } else {
    items.push(value);
  }

  live += 1;
}

// Resolves a generation-checked handle to a mutable nullable reference in `items`.
//
// **Parameters**
//
// - `items` — Entity pool backing array.
// - `handle` — Generation-checked handle to resolve.
//
// **Returns**
//
// Live reference to the matching slot in `items`.
// `null` for a missing, stale or out-of-range handle.
checkfree inline fn live_slot<T>(items: T[>..]&, handle: Handle) -> T? {
  let slot = handle.slot as i64;
  guard handle.gen != 0 && slot >= 0 && slot < items.len else { return null; }

  let entry .= items[slot];
  guard entry.active && entry.gen == handle.gen else { return null; }

  return entry;
}

// Checks whether a generation-checked handle points to an active entry in `items`.
//
// **Parameters**
//
// - `items` — Entity pool backing array.
// - `handle` — Generation-checked handle to validate.
//
// **Returns**
//
// `true` for a non-null handle matching an active slot and its generation.
// `false` for a missing, stale or out-of-range handle.
checkfree inline fn is_live<T>(items: T[>..]&, handle: Handle) -> bool {
  let slot = handle.slot as i64;
  guard handle.gen != 0 && slot >= 0 && slot < items.len else { return false; }

  return items[slot].active && items[slot].gen == handle.gen;
}

// Deactivates a generation-checked entity slot, decrements its live counter, and recycles it.
// No-ops safely if the slot is out of bounds, already inactive, or has a mismatched generation.
//
// **Parameters**
//
// - `items` — Entity pool backing array.
// - `free` — Pool free-list receiving the recycled slot index.
// - `live` — Live entity count for this pool.
// - `handle` — Generation-checked handle to release.
fn release_slot<T>(items: T[>..]&, free: i64[>..<]&, live: i64&, handle: Handle) {
  // if slot is invalid, inactive, or generation mismatched, ignore release
  let entry = live_slot(items, handle);
  guard entry;

  entry.active = false;
  live -= 1;

  free.push(handle.slot);
}
