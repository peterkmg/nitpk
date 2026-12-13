// Pooled growable byte-span primitives backed by slice_pool<u8>.
namespace io;

import slice_pool;

const INIT_SPAN_CAP: i64 = 4096;

// Offset and cursor descriptor indexing a single byte span inside a shared `slice_pool<u8>`.
struct Span {
  off: i64 = 0,
  cap: i64 = 0,
  head: i64 = 0,
  tail: i64 = 0,
}

// Resets a span descriptor's offsets and cursors to zero without freeing backing storage.
//
// **Parameters**
//
// - `s` — Span descriptor to clear.
fn reset_span(s: Span&) {
  s.off = 0;
  s.cap = 0;
  s.head = 0;
  s.tail = 0;
}

// Returns a span's allocated slice (if any) back to `pool` and zeroes the span descriptor.
//
// **Parameters**
//
// - `pool` — Owning byte slice pool that allocated `s`.
// - `s` — Span descriptor to free and reset.
fn free_span(pool: slice_pool<u8>&, s: Span&) {
  if s.cap > 0 {
    pool.free_slice(pool.items[s.off..s.off + s.cap]);
  }

  reset_span(s);
}

// Computes the number of unread or unsent bytes currently buffered in a span.
//
// **Parameters**
//
// - `s` — Span descriptor to inspect.
//
// **Returns**
//
// Byte count between `s.head` and `s.tail`.
fn span_pending(s: Span&) -> i64 { s.tail - s.head }

// Advances a span's head cursor by `n` bytes and resets `head`/`tail` to 0 once fully drained.
//
// **Parameters**
//
// - `s` — Span descriptor whose head cursor is advanced.
// - `n` — Number of consumed bytes.
fn consume_span(s: Span&, n: i64) {
  s.head += n;
  if s.head >= s.tail {
    s.head = 0;
    s.tail = 0;
  }
}

// Ensures `s` has at least `min_cap` bytes of capacity in `pool`, growing geometrically
// from `INIT_SPAN_CAP` up to `max_cap`.
//
// **Parameters**
//
// - `pool` — Shared byte pool backing `s`.
// - `s` — Span descriptor whose offset and capacity are updated on allocation/reallocation.
// - `min_cap` — Minimum required byte capacity.
// - `max_cap` — Hard per-span capacity ceiling.
//
// **Returns**
//
// `true` if `s` now has `>= min_cap` bytes.
// `false` if `min_cap` exceeds `max_cap`.
fn grow_span(pool: slice_pool<u8>&, s: Span&, min_cap: i64, max_cap: i64) -> bool {
  // if requested capacity exceeds the configured ceiling, fail without allocating
  guard min_cap <= max_cap else { return false; }

  if s.cap >= min_cap {
    return true;
  }

  var next_cap = if s.cap == 0 { INIT_SPAN_CAP } else { s.cap };
  while next_cap < min_cap {
    next_cap *= 2;
  }

  if next_cap > max_cap {
    next_cap = max_cap;
  }

  if s.cap == 0 {
    let allocated = pool.alloc_slice(next_cap);
    s.off = pool.items.range_index(allocated);
    s.cap = allocated.len;
  } else {
    let old = pool.items[s.off..s.off + s.cap];
    let grown = pool.realloc_slice(old, next_cap);
    s.off = pool.items.range_index(grown);
    s.cap = grown.len;
  }

  return true;
}

// Compacts live unread/unsent bytes to offset 0 within `s` when remaining tail room runs low.
//
// **Parameters**
//
// - `pool` — Shared byte pool backing `s`.
// - `s` — Span descriptor to shift in place.
fn compact_span(pool: slice_pool<u8>&, s: Span&) {
  // if head is already at 0, nothing to shift
  guard s.head > 0;

  let remain = s.tail - s.head;
  if remain <= 0 {
    s.head = 0;
    s.tail = 0;
    return;
  }

  pool.items[s.off..s.off + remain].move_from(pool.items[s.off + s.head..s.off + s.tail]);
  s.head = 0;
  s.tail = remain;
}

// Appends `bytes` into a pooled span, compacting and growing up to `limit`/`max_cap` as needed.
//
// **Parameters**
//
// - `pool` — Shared byte pool backing `s`.
// - `s` — Destination span descriptor.
// - `bytes` — Bytes to copy onto the tail of `s`.
// - `limit` — Maximum pending byte count, excluding any reserved capacity.
// - `max_cap` — Hard pool allocation ceiling for `s`.
//
// **Returns**
//
// `true` if `bytes` were copied into `s`.
// `false` if `limit` or `max_cap` would be exceeded.
fn append_span_bytes(
  pool: slice_pool<u8>&,
  s: Span&,
  bytes: const u8[:],
  limit: i64,
  max_cap: i64,
) -> bool {
  let ceiling = min(limit, max_cap);
  let pending = span_pending(s);
  guard pending <= ceiling && bytes.len <= ceiling - pending else { return false; }

  // reclaim consumed bytes before growing or crossing into reserved capacity
  if bytes.len > min(s.cap, ceiling) - s.tail {
    compact_span(pool, s);
  }

  let needed = s.tail + bytes.len;
  guard grow_span(pool, s, needed, max_cap) else { return false; }

  pool.items[s.off + s.tail..s.off + needed].move_from(bytes);
  s.tail = needed;

  return true;
}
