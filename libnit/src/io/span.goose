// Pooled growable byte-span primitives backed by slice_pool<u8>.
namespace io;

import slice_pool;

import src.log.log;

const INIT_SPAN_CAP: i64 = 4096;

// Offset and cursor descriptor indexing a single byte span inside a shared `slice_pool<u8>`.
struct Span {
  off: i64 = 0,
  cap: i64 = 0,
  head: i64 = 0,
  tail: i64 = 0,
}

// Returns a span's allocated slice (if any) back to `pool` and zeroes the span descriptor.
//
// **Parameters**
//
// - `pool` — Owning byte slice pool that allocated `span`.
// - `span` — Span descriptor to free and reset.
fn free_span(pool: slice_pool<u8>&, span: Span&) {
  if span.cap > 0 {
    pool.free_slice(pool.items[span.off..span.off + span.cap]);
  }

  span = Span {};
}

// Computes the number of unread or unsent bytes currently buffered in a span.
//
// **Parameters**
//
// - `span` — Span descriptor to inspect.
//
// **Returns**
//
// Byte count between `span.head` and `span.tail`.
fn pending_bytes(span: Span&) -> i64 { span.tail - span.head }

// Advances a span's head cursor by `n` bytes and resets `head`/`tail` to 0 once fully drained.
//
// **Parameters**
//
// - `span` — Span descriptor whose head cursor is advanced.
// - `n` — Number of consumed bytes.
fn consume_span(span: Span&, n: i64) {
  span.head += n;

  if span.head >= span.tail {
    span.head = 0;
    span.tail = 0;
  }
}

// Ensures `span` has at least `min_cap` bytes of capacity in `pool`, growing geometrically
// from `INIT_SPAN_CAP` up to `max_cap`.
//
// **Parameters**
//
// - `pool` — Shared byte pool backing `span`.
// - `span` — Span descriptor whose offset and capacity are updated on allocation/reallocation.
// - `min_cap` — Minimum required byte capacity.
// - `max_cap` — Hard per-span capacity ceiling.
//
// **Returns**
//
// `true` if `span` now has `>= min_cap` bytes.
// `false` if `min_cap` exceeds `max_cap`.
fn reserve_span(pool: slice_pool<u8>&, span: Span&, min_cap: i64, max_cap: i64) -> bool {
  // if requested capacity exceeds the configured ceiling, fail without allocating
  guard min_cap <= max_cap else {
    log::trace("io", "span reserve exceeded limit") {
      it.int("need", min_cap)
        .int("max", max_cap);
    };

    return false;
  }

  if span.cap >= min_cap { return true; }

  var next_cap = if span.cap == 0 { INIT_SPAN_CAP } else { span.cap };
  while next_cap < min_cap {
    next_cap *= 2;
  }

  if next_cap > max_cap {
    next_cap = max_cap;
  }

  if span.cap == 0 {
    let allocated = pool.alloc_slice(next_cap);

    span.off = pool.items.range_index(allocated);
    span.cap = allocated.len;
  } else {
    let old = pool.items[span.off..span.off + span.cap];
    let grown = pool.realloc_slice(old, next_cap);

    span.off = pool.items.range_index(grown);
    span.cap = grown.len;
  }

  log::trace("io", "span resized") {
    it.int("cap", span.cap)
      .int("max", max_cap);
  };

  return true;
}

// Compacts live unread/unsent bytes to offset 0 within `span` when remaining tail room runs low.
//
// **Parameters**
//
// - `pool` — Shared byte pool backing `span`.
// - `span` — Span descriptor to shift in place.
fn compact_span(pool: slice_pool<u8>&, span: Span&) {
  if span.head <= 0 { return; }

  let remain = span.tail - span.head;
  if remain <= 0 {
    span.head = 0;
    span.tail = 0;
    return;
  }

  pool.items[span.off..span.off + remain].move_from(pool.items[span.off + span.head..span.off + span.tail]);
  span.head = 0;
  span.tail = remain;
}

// Appends `bytes` into a pooled span, compacting and growing up to `limit`/`max_cap` as needed.
//
// **Parameters**
//
// - `pool` — Shared byte pool backing `span`.
// - `span` — Destination span descriptor.
// - `bytes` — Bytes to copy onto the tail of `span`.
// - `limit` — Maximum pending byte count, excluding any reserved capacity.
// - `max_cap` — Hard pool allocation ceiling for `span`.
//
// **Returns**
//
// `true` if `bytes` were copied into `span`.
// `false` if `limit` or `max_cap` would be exceeded.
fn append_bytes(
  pool: slice_pool<u8>&,
  span: Span&,
  bytes: const u8[:],
  limit: i64,
  max_cap: i64,
) -> bool {
  let ceiling = min(limit, max_cap);
  let pending = span.pending_bytes();

  // enforce limit without touching the span when the append would cross into reserved headroom
  guard pending <= ceiling && bytes.len <= ceiling - pending else { return false; }

  // reclaim consumed bytes before growing or crossing into reserved capacity
  if bytes.len > min(span.cap, ceiling) - span.tail {
    pool.compact_span(span);
  }

  let needed = span.tail + bytes.len;
  guard pool.reserve_span(span, needed, max_cap) else { return false; }

  pool.items[span.off + span.tail..span.off + needed].move_from(bytes);
  span.tail = needed;

  return true;
}
