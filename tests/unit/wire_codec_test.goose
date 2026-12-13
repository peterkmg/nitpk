// Unit tests for Wayland wire codec framing, UTF-8 validation, tags, and transmit reserves.
namespace wire_codec_test;

import binary;
import slice_pool;

import goosetest;
import src.wire.client;
import src.wire.codec;
import src.wire.server;

fn test_peek_header_states(t: goosetest::Test&) {
  // fewer than 8 bytes -> Incomplete
  var short_buf: u8[4] = [0; 4];
  t.assert_true(match wire::peek_header(short_buf) {
    Incomplete => true,
    _ => false
  });

  // size < HEADER_BYTES (4) -> Malformed
  var small: u8[>..] = [];
  binary::write_u32le(small, 1);
  binary::write_u32le(small, (4 << 16) | 0);
  t.assert_true(match wire::peek_header(small) {
    Malformed => true,
    _ => false
  });

  // unaligned size (10) -> Malformed
  var unaligned: u8[>..] = [];
  binary::write_u32le(unaligned, 1);
  binary::write_u32le(unaligned, (10 << 16) | 1);
  t.assert_true(match wire::peek_header(unaligned) {
    Malformed => true,
    _ => false
  });

  // header claims 12 bytes, only 8 arrived -> Incomplete
  var partial: u8[>..] = [];
  binary::write_u32le(partial, 7);
  binary::write_u32le(partial, (12 << 16) | 2);
  t.assert_true(match wire::peek_header(partial) {
    Incomplete => true,
    _ => false
  });

  // complete 12-byte frame -> Complete with decoded fields
  binary::write_u32le(partial, 0x12345678);
  match wire::peek_header(partial) {
    Complete c => {
      t.assert_eq(7, c.header.object_id);
      t.assert_eq(12, c.header.size);
      t.assert_eq(2, c.header.opcode);
    },
    _ => t.fail("expected Complete header"),
  }
}

fn test_utf8_validation(t: goosetest::Test&) {
  // valid ASCII and multi-byte RFC 3629 sequences (1, 2, 3, 4 bytes)
  t.assert_true(wire::is_valid_utf8_no_nul(""));
  t.assert_true(wire::is_valid_utf8_no_nul("nitpk-wayland"));
  var two_byte: u8[2] = [0xC3, 0xA9]; // U+00E9
  t.assert_true(wire::is_valid_utf8_no_nul(two_byte));
  var three_byte: u8[3] = [0xE2, 0x82, 0xAC]; // U+20AC
  t.assert_true(wire::is_valid_utf8_no_nul(three_byte));
  var four_byte: u8[4] = [0xF0, 0x9F, 0x98, 0x80]; // U+1F600
  t.assert_true(wire::is_valid_utf8_no_nul(four_byte));

  // interior NUL, stray continuation, and invalid leading bytes
  var nul: u8[3] = ['a', 0, 'b'];
  t.assert_false(wire::is_valid_utf8_no_nul(nul));
  var stray_cont: u8[1] = [0x80];
  t.assert_false(wire::is_valid_utf8_no_nul(stray_cont));
  var bad_lead: u8[1] = [0xF5];
  t.assert_false(wire::is_valid_utf8_no_nul(bad_lead));

  // truncated 2/3/4-byte sequences
  var trunc2: u8[1] = [0xC3];
  t.assert_false(wire::is_valid_utf8_no_nul(trunc2));
  var trunc3: u8[2] = [0xE2, 0x82];
  t.assert_false(wire::is_valid_utf8_no_nul(trunc3));
  var trunc4: u8[3] = [0xF0, 0x9F, 0x98];
  t.assert_false(wire::is_valid_utf8_no_nul(trunc4));

  // overlong sequences, UTF-16 surrogates, and > U+10FFFF
  var overlong2: u8[2] = [0xC0, 0x80];
  t.assert_false(wire::is_valid_utf8_no_nul(overlong2));
  var overlong3: u8[3] = [0xE0, 0x80, 0x80];
  t.assert_false(wire::is_valid_utf8_no_nul(overlong3));
  var surrogate: u8[3] = [0xED, 0xA0, 0x80];
  t.assert_false(wire::is_valid_utf8_no_nul(surrogate));
  var overlong4: u8[4] = [0xF0, 0x80, 0x80, 0x80];
  t.assert_false(wire::is_valid_utf8_no_nul(overlong4));
  var above_max: u8[4] = [0xF4, 0x90, 0x80, 0x80];
  t.assert_false(wire::is_valid_utf8_no_nul(above_max));
}

fn test_string_and_array_roundtrip(t: goosetest::Test&) {
  var buf: u8[>..] = [];
  wire::write_opt_string(buf, wire::OptStr {});
  wire::write_opt_string(buf, wire::OptStr {
    data: ""[..0],
    present: true
  });
  wire::write_string(buf, "hello");
  wire::write_array(buf, "abc");
  wire::write_array(buf, ""[..0]);

  var r = binary::reader(buf);

  let s0, ok0 = wire::read_opt_string(r);
  t.assert_true(ok0);
  t.assert_false(s0.present);

  let s1, ok1 = wire::read_opt_string(r);
  t.assert_true(ok1);
  t.assert_true(s1.present);
  t.assert_eq(0, s1.data.len);

  let s2, ok2 = wire::read_string(r);
  t.assert_true(ok2);
  t.assert_true(s2 == "hello");

  let a0, ok3 = wire::read_array(r);
  t.assert_true(ok3);
  t.assert_true(a0 == "abc");

  let a1, ok4 = wire::read_array(r);
  t.assert_true(ok4);
  t.assert_eq(0, a1.len);
  t.assert_true(wire::expect_empty(r));

  // read_string rejects wire-null (length 0) and missing trailing NUL
  var bad: u8[>..] = [];
  binary::write_u32le(bad, 0);
  var r_null = binary::reader(bad);
  let _, ok_null = wire::read_string(r_null);
  t.assert_false(ok_null);

  bad.clear();
  binary::write_u32le(bad, 2);
  bad.append("ab\0\0");
  var r_nonul = binary::reader(bad);
  let _, ok_nonul = wire::read_string(r_nonul);
  t.assert_false(ok_nonul);
}

fn test_begin_finish_msg_and_rollback(t: goosetest::Test&) {
  var out: u8[>..] = [];
  let start = wire::begin_msg(out, 42, 3);
  binary::write_u32le(out, 99);
  t.assert_true(wire::finish_msg(out, start));
  t.assert_eq(12, out.len);

  // unaligned frame rolls back staged bytes cleanly
  let bad_start = wire::begin_msg(out, 42, 4);
  out.push(1);
  t.assert_false(wire::finish_msg(out, bad_start));
  t.assert_eq(12, out.len);

  // oversized frame (> MAX_MSG_BYTES) rolls back staged bytes cleanly
  let big_start = wire::begin_msg(out, 42, 5);
  out.resize(big_start + wire::MAX_MSG_BYTES + 4, 0);
  t.assert_false(wire::finish_msg(out, big_start));
  t.assert_eq(12, out.len);
}

fn test_client_tags_and_error_reserve(t: goosetest::Test&) {
  t.assert_false(wire::is_client_tag(wire::TAG_SIGNAL));
  t.assert_false(wire::is_client_tag(wire::TAG_LISTEN));

  let tag = wire::client_tag(17, 5);
  t.assert_true(wire::is_client_tag(tag));
  t.assert_eq(17, wire::slot_of_tag(tag));
  t.assert_eq(5, wire::gen_of_tag(tag));

  // queue_bytes stops at SEND_LIMIT while leaving ERROR_RESERVE intact for queue_error_bytes
  var tx = slice_pool<u8> {};
  var c = wire::Client {
    active: true,
    gen: 1,
    fd: -1,
    ..
  };
  defer io::free_span(tx, c.send);

  var fill: u8[65536] = [0xAA; 65536];
  t.assert_true(wire::queue_bytes(tx, c, fill));
  t.assert_false(c.closing);

  var one_more: u8[4] = [0; 4];
  t.assert_false(wire::queue_bytes(tx, c, one_more));
  t.assert_true(c.closing);

  var err_frame: u8[64] = [0xEE; 64];
  t.assert_true(wire::queue_error_bytes(tx, c, err_frame));
  t.assert_eq(65600, wire::send_pending(c));

  // arm_close_deadline sets a non-zero deadline once and preserves it on subsequent calls
  wire::arm_close_deadline(c, 1_000_000);
  let first_deadline = c.close_deadline_ns;
  t.assert_eq(1_000_000 + wire::CLOSE_TIMEOUT_NS, first_deadline);
  wire::arm_close_deadline(c, 9_000_000);
  t.assert_eq(first_deadline, c.close_deadline_ns);

  // server socket-name validation mirrors CLI rules
  t.assert_true(wire::is_valid_socket_name("wayland-nitpk"));
  t.assert_false(wire::is_valid_socket_name(""));
  t.assert_false(wire::is_valid_socket_name("bad/name"));
}
