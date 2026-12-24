// Unit tests for Wayland wire codec framing, UTF-8 validation, tags, and transmit reserves.
namespace wire_codec_test;

import binary;
import slice_pool;

import goosetest;
import native.linux;
import src.io.fd_queue;
import src.platform.os;
import src.proto.wayland;
import src.server.client;
import src.server.lifecycle;
import src.wire.codec;
import tests.common.proto.wayland_client;

fn test_peek_msg_states(t: goosetest::Test&) {
  // fewer than 8 bytes -> Incomplete
  var short_buf = default<u8[4]>();
  t.assert_true(match wire::peek_msg(short_buf) {
    Incomplete => true,
    _ => false
  });

  // size < HEADER_BYTES (4) -> Malformed
  var small: u8[>..] = [];
  binary::write_u32le(small, 1);
  binary::write_u32le(small, (4 << 16) | 0);
  t.assert_true(match wire::peek_msg(small) {
    Malformed => true,
    _ => false
  });

  // unaligned size (10) -> Malformed
  var unaligned: u8[>..] = [];
  binary::write_u32le(unaligned, 1);
  binary::write_u32le(unaligned, (10 << 16) | 1);
  t.assert_true(match wire::peek_msg(unaligned) {
    Malformed => true,
    _ => false
  });

  // header claims 12 bytes, only 8 arrived -> Incomplete
  var partial: u8[>..] = [];
  binary::write_u32le(partial, 7);
  binary::write_u32le(partial, (12 << 16) | 2);
  t.assert_true(match wire::peek_msg(partial) {
    Incomplete => true,
    _ => false
  });

  // complete 12-byte frame -> Complete with decoded fields
  binary::write_u32le(partial, 0x12345678);
  match wire::peek_msg(partial) {
    Complete c => {
      t.assert_eq(7, c.header.object_id);
      t.assert_eq(12, c.header.size);
      t.assert_eq(2, c.header.opcode);
    },
    _ => { t.fail("expected Complete header") },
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
  wire::write_opt_string(buf, wire::OptStr { data: ""[..0], present: true });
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

  // out-of-range start offsets fail without modifying existing bytes
  t.assert_false(wire::finish_msg(out, -1));
  t.assert_false(wire::finish_msg(out, out.len + 1));
  t.assert_eq(12, out.len);
}

fn test_client_tags_and_error_reserve(t: goosetest::Test&) {
  t.assert_false(server::is_client_tag(server::TAG_PARENT));
  t.assert_false(server::is_client_tag(server::TAG_LISTEN));

  let tag = server::client_tag(17, 5);
  t.assert_true(server::is_client_tag(tag));
  t.assert_eq(17, server::tag_slot(tag));
  t.assert_eq(5, server::tag_gen(tag));

  // queue_bytes stops at SEND_LIMIT while leaving ERROR_RESERVE intact for fatal error frames
  var tx = slice_pool<u8> {};
  var c = server::Client { active: true, gen: 1, fd: -1, .. };
  defer io::free_span(tx, c.send);

  var fill: u8[65536] = [0xAA; 65536];
  t.assert_true(server::queue_bytes(tx, c, fill));
  t.assert_false(c.closing);

  var one_more = default<u8[4]>();
  t.assert_false(server::queue_bytes(tx, c, one_more));
  t.assert_true(c.closing);

  var err_frame: u8[64] = [0xEE; 64];
  t.assert_true(io::append_bytes(tx, c.send, err_frame, server::SEND_BUF_CAP, server::SEND_BUF_CAP));
  t.assert_eq(65600, c.send.pending_bytes());

  // arm_close_deadline sets a non-zero deadline once and preserves it on subsequent calls
  c.arm_close_deadline(1_000_000);
  let first_deadline = c.close_deadline_ns;
  t.assert_eq(1_000_000 + server::CLOSE_TIMEOUT_NS, first_deadline);
  c.arm_close_deadline(9_000_000);
  t.assert_eq(first_deadline, c.close_deadline_ns);
}

fn test_shm_request_spec_and_decode_status(t: goosetest::Test&) {
  let v1 = wl::shm_request_spec(wl::SHM_REQ_CREATE_POOL, 1);
  t.assert_true(v1.valid);
  t.assert_eq(1, v1.since);
  t.assert_eq(1, v1.fds);

  t.assert_false(wl::shm_request_spec(wl::SHM_REQ_CREATE_POOL, 0).valid);
  t.assert_false(wl::shm_request_spec(1, 1).valid);

  var fds = io::FdQueue {};
  defer fds.close_fd_queue();

  // truncated byte payload with 0 FDs must return BadPayload, not NeedFds
  var short_body: u8[>..] = [];
  binary::write_u32le(short_body, 10);
  var short_reader = binary::reader(short_body);
  let _, short_status = wl::decode_shm_create_pool(short_reader, fds);
  t.assert_true(short_status == wire::DecodeStatus.BadPayload);

  // valid byte payload with 0 FDs returns NeedFds
  var good_body: u8[>..] = [];
  binary::write_u32le(good_body, 10);
  binary::write_i32le(good_body, 4096);
  var need_reader = binary::reader(good_body);
  let _, need_status = wl::decode_shm_create_pool(need_reader, fds);
  t.assert_true(need_status == wire::DecodeStatus.NeedFds);

  // trailing garbage with 1 FD queued must return BadPayload without popping the FD
  var pipe_ends: i32[2] = [-1; 2];
  t.assert_eq(0, linux::pipe2(pipe_ends[0], linux::SOCK_NONBLOCK | linux::SOCK_CLOEXEC));
  defer platform::close_fd(pipe_ends[0]);
  t.assert_true(fds.push_fd(pipe_ends[1]));

  var trailing_body: u8[>..] = [];
  trailing_body.append(good_body);
  binary::write_u32le(trailing_body, 0xDEADBEEF);
  var trailing_reader = binary::reader(trailing_body);
  let _, trailing_status = wl::decode_shm_create_pool(trailing_reader, fds);
  t.assert_true(trailing_status == wire::DecodeStatus.BadPayload);
  t.assert_eq(1, fds.fd_count());

  // valid byte payload with 1 FD queued decodes and pops the FD cleanly
  var ok_reader = binary::reader(good_body);
  let decoded, ok_status = wl::decode_shm_create_pool(ok_reader, fds);
  t.assert_true(ok_status == wire::DecodeStatus.Ok);
  t.assert_eq(10, decoded.id);
  t.assert_eq(4096, decoded.size);
  t.assert_eq(pipe_ends[1], decoded.fd);
  t.assert_eq(0, fds.fd_count());
  platform::close_fd(decoded.fd);
}

fn test_req_shm_create_pool_rollback_on_fd_failure(t: goosetest::Test&) {
  var out: u8[>..] = [];
  var out_fds = io::FdQueue {};
  defer out_fds.close_fd_queue();

  // negative FD fails and rolls back staged bytes cleanly
  t.assert_false(wl_req::req_shm_create_pool(out, out_fds, 3, 4, -1, 4096));
  t.assert_eq(0, out.len);
  t.assert_eq(0, out_fds.fd_count());

  // fill the FD queue to capacity
  for _ in io::FD_QUEUE_CAP {
    var filler: i32[2] = [-1; 2];
    t.assert_eq(0, linux::pipe2(filler[0], linux::SOCK_NONBLOCK | linux::SOCK_CLOEXEC));
    platform::close_fd(filler[0]);
    t.assert_true(out_fds.push_fd(filler[1]));
  }

  // overflowing FD rolls back bytes and closes the rejected write end immediately
  var overflow_pipe: i32[2] = [-1; 2];
  t.assert_eq(0, linux::pipe2(overflow_pipe[0], linux::SOCK_NONBLOCK | linux::SOCK_CLOEXEC));
  defer platform::close_fd(overflow_pipe[0]);

  t.assert_false(wl_req::req_shm_create_pool(out, out_fds, 3, 4, overflow_pipe[1], 4096));
  t.assert_eq(0, out.len);
  t.assert_eq(io::FD_QUEUE_CAP, out_fds.fd_count());

  var eof_byte = default<u8[1]>();
  t.assert_eq(0, linux::read(overflow_pipe[0], eof_byte[0], 1));
}
