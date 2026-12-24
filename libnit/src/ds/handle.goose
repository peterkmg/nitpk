// Generation-checked entity handles and recycled slot pools.
namespace ds;

const MAX_HANDLE_GEN: u32 = 0xFFFFFFFF;

// Generation-checked handle referencing an entity slot in a `HandlePool`.
struct Handle {
  slot: i32 = -1,
  gen: u32 = 0,
}

// Recycled generation-checked slot pool with an intrusive LIFO free-list (`free_head`) and live count.
// Pooled element types `T` must declare `active: bool = false`, `gen: u32 = 0`, and `next_free: i32 = -1`.
struct HandlePool<T> {
  free_head: i32 = -1,
  live: i64 = 0,
  items: T[>..] = [],
}

// Checks for a non-null handle. Use `is_live` to validate it against its pool.
//
// **Parameters**
//
// - `handle` - Generation-checked entity handle to test.
//
// **Returns**
//
// `true` if `handle` is non-null, `false` for a default or cleared `Handle`.
fn is_set(handle: Handle) -> bool { handle.slot >= 0 && handle.gen != 0 }

// Reports whether two handles identify the same non-null slot and generation.
//
// **Parameters**
//
// - `left` - First handle to compare.
// - `right` - Second handle to compare.
//
// **Returns**
//
// `true` if both handles are non-null and match in slot and generation.
fn same_handle(left: Handle, right: Handle) -> bool {
  left.is_set() && left.slot == right.slot && left.gen == right.gen
}

// Advances a pool slot generation counter, wrapping from `0xFFFFFFFF` to `1` so `0` stays reserved.
//
// **Parameters**
//
// - `gen` - Previous generation counter stored in the recycled slot.
//
// **Returns**
//
// Next non-zero generation counter.
fn next_gen(gen: u32) -> u32 {
  if gen == MAX_HANDLE_GEN { 1 } else { gen + 1 }
}

// Peeks the exact `Handle` (`slot`, `gen`) that `claim_slot` or `commit_slot` will populate next
// without mutating `pool`. Callers can bind external references first so failures need no rollback.
//
// **Parameters**
//
// - `pool` - Target recycled entity pool.
//
// **Returns**
//
// `Handle` for the next slot (`gen = 1` if fresh, or `next_gen` of the top recycled slot).
fn next_handle<T>(pool: const HandlePool<T>&) -> Handle {
  if pool.free_head < 0 {
    return Handle { slot: pool.items.len as i32, gen: 1 };
  }

  return Handle { slot: pool.free_head, gen: next_gen(pool.items[pool.free_head].gen) };
}

// Claims the slot selected by `next_handle` for in-place initialization and increments `pool.live`.
// Only fresh slots construct a default value; recycled slots retain their backing storage.
// Callers must not mutate `pool` between `next_handle` and `claim_slot`, must set `active = true`
// and `gen = handle.gen` on the returned slot, and must not early-return before finishing init.
//
// **Parameters**
//
// - `pool` - Target recycled entity pool.
//
// **Returns**
//
// Mutable reference to the claimed slot for in-place initialization.
inline fn claim_slot<T>(pool: HandlePool<T>&) -> T& {
  pool.live += 1;

  if pool.free_head >= 0 {
    let slot = pool.free_head;
    pool.free_head = pool.items[slot].next_free;
    pool.items[slot].next_free = -1;

    return pool.items[slot];
  }

  return pool.items.push(T {});
}

// Commits a new entity into the slot previously peeked by `next_handle` and increments `pool.live`.
// Callers must not mutate `pool` between `next_handle` and `commit_slot`, and `value` must carry
// `active = true` and `gen = handle.gen`.
//
// **Parameters**
//
// - `pool` - Target recycled entity pool.
// - `value` - Initialized entity record to store in the slot.
fn commit_slot<T>(pool: HandlePool<T>&, value: T) {
  if pool.free_head >= 0 {
    let slot = pool.free_head;
    pool.free_head = pool.items[slot].next_free;
    pool.items[slot] = value;
    pool.items[slot].next_free = -1;
  } else {
    pool.items.push(value).next_free = -1;
  }

  pool.live += 1;
}

// Resolves a generation-checked handle to a mutable nullable reference in `pool`.
//
// **Parameters**
//
// - `pool` - Target recycled entity pool.
// - `handle` - Generation-checked handle to resolve.
//
// **Returns**
//
// Live reference to the matching slot in `pool`.
// `null` for a missing, stale or out-of-range handle.
checkfree inline fn live_slot<T>(pool: HandlePool<T>&, handle: Handle) -> T? {
  let slot = handle.slot as i64;
  guard handle.gen != 0 && slot >= 0 && slot < pool.items.len else { return null; }

  let entry .= pool.items[slot];
  guard entry.active && entry.gen == handle.gen else { return null; }

  return entry;
}

// Checks whether a generation-checked handle points to an active entry in `pool`.
//
// **Parameters**
//
// - `pool` - Target recycled entity pool.
// - `handle` - Generation-checked handle to validate.
//
// **Returns**
//
// `true` for a non-null handle matching an active slot and its generation.
// `false` for a missing, stale or out-of-range handle.
checkfree inline fn is_live<T>(pool: const HandlePool<T>&, handle: Handle) -> bool {
  let slot = handle.slot as i64;
  guard handle.gen != 0 && slot >= 0 && slot < pool.items.len else { return false; }

  return pool.items[slot].active && pool.items[slot].gen == handle.gen;
}

// Deactivates a generation-checked entity slot, decrements `pool.live`, and recycles the slot.
// No-ops safely if the slot is out of bounds, already inactive, or has a mismatched generation.
//
// **Parameters**
//
// - `pool` - Target recycled entity pool.
// - `handle` - Generation-checked handle to release.
fn release_slot<T>(pool: HandlePool<T>&, handle: Handle) {
  let entry = pool.live_slot(handle);
  guard entry;

  entry.active = false;
  entry.next_free = pool.free_head;

  pool.free_head = handle.slot;
  pool.live -= 1;
}
