// Unit tests for pooled growable byte-span primitives in `src/io/span.goose`.
namespace io_span_test;

import slice_pool;

import goosetest;
import src.io.span;

fn test_grow_and_cap_ceiling(t: goosetest::Test&) {
  var pool = slice_pool<u8> {};
  var s = io::Span {};
  defer io::free_span(pool, s);

  // rejects requests exceeding configured max_cap without allocating
  t.assert_false(io::grow_span(pool, s, 9000, 8192));
  t.assert_eq(0, s.cap);

  // initial allocation rounds up to INIT_SPAN_CAP
  t.assert_true(io::grow_span(pool, s, 100, 10000));
  t.assert_eq(io::INIT_SPAN_CAP, s.cap);

  // no-op when capacity is already sufficient
  let prev_off = s.off;
  t.assert_true(io::grow_span(pool, s, 2048, 10000));
  t.assert_eq(prev_off, s.off);
  t.assert_eq(io::INIT_SPAN_CAP, s.cap);

  // geometric growth doubles and clamps to max_cap
  t.assert_true(io::grow_span(pool, s, 5000, 6000));
  t.assert_eq(6000, s.cap);
}

fn test_consume_compact_and_free(t: goosetest::Test&) {
  var pool = slice_pool<u8> {};
  var s = io::Span {};
  defer io::free_span(pool, s);

  t.assert_true(io::append_span_bytes(pool, s, "abcdefgh", 64, 64));
  t.assert_eq(8, io::span_pending(s));

  io::consume_span(s, 3);
  t.assert_eq(3, s.head);
  t.assert_eq(5, io::span_pending(s));

  io::compact_span(pool, s);
  t.assert_eq(0, s.head);
  t.assert_eq(5, s.tail);
  t.assert_true(pool.items[s.off..s.off + 5] == "defgh");

  // draining all remaining bytes resets cursors to 0
  io::consume_span(s, 5);
  t.assert_eq(0, s.head);
  t.assert_eq(0, s.tail);

  io::free_span(pool, s);
  t.assert_eq(0, s.cap);
  t.assert_eq(0, s.off);
}

fn test_append_compacts_and_enforces_limit(t: goosetest::Test&) {
  var pool = slice_pool<u8> {};
  var s = io::Span {};
  defer io::free_span(pool, s);

  var chunk: u8[3000] = ['x'; 3000];
  t.assert_true(io::append_span_bytes(pool, s, chunk, 4096, 4096));
  io::consume_span(s, 2500);
  t.assert_eq(500, io::span_pending(s));

  // appending 3000 more bytes triggers compaction to fit within 4096-byte limit
  var chunk2: u8[3000] = ['y'; 3000];
  t.assert_true(io::append_span_bytes(pool, s, chunk2, 4096, 4096));
  t.assert_eq(0, s.head);
  t.assert_eq(3500, s.tail);
  t.assert_eq('x', pool.items[s.off]);
  t.assert_eq('y', pool.items[s.off + 500]);

  // appending beyond limit fails without mutating existing buffered bytes
  var too_much: u8[600] = ['z'; 600];
  t.assert_false(io::append_span_bytes(pool, s, too_much, 4096, 4096));
  t.assert_eq(3500, s.tail);
}

fn test_append_preserves_reserved_space(t: goosetest::Test&) {
  var pool = slice_pool<u8> {};
  var span = io::Span {};
  defer io::free_span(pool, span);

  // reserve four bytes for a fatal error even after a partial send
  t.assert_true(io::append_span_bytes(pool, span, "abcdefgh", 8, 12));
  io::consume_span(span, 3);
  t.assert_false(io::append_span_bytes(pool, span, "ijkl", 8, 12));
  t.assert_eq(3, span.head);
  t.assert_true(io::append_span_bytes(pool, span, "ijk", 8, 12));
  t.assert_true(io::append_span_bytes(pool, span, "ERR!", 12, 12));
  t.assert_true(pool.items[span.off + span.head..span.off + span.tail] == "defghijkERR!");
}
