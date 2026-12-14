// Exercise the live motion client against real SHM storage and controlled wire events.
namespace motion_test;

import binary;
import os;

import bench.motion.motion;
import goosetest;
import native.linux;
import src.io.fd_queue;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.wire.codec;
import tests.common.proto.test_proto;
import tests.probe_client.probe_client;

namespace client = probe_client;

fn setup(t: goosetest::Test&, c: client::Client&) -> i32 {
  var sockets: i32[2] = [-1; 2];
  let flags = linux::SOCK_STREAM | linux::SOCK_NONBLOCK | linux::SOCK_CLOEXEC;
  t.assert_eq(0, linux::socketpair(linux::AF_UNIX, flags, 0, sockets[0]));
  c.fd = sockets[0];
  c.next_id = 20;
  c.surfaces.push(client::Surface {
    wl_id: 4,
    xdg_id: 5,
    configure_count: 1,
    ..
  });
  return sockets[1];
}

fn deliver(c: client::Client&, fixture: motion::Fixture&, run: motion::Run&, bytes: u8[>..]&) -> bool {
  defer bytes.clear();
  match wire::peek_msg(bytes) {
    Complete msg => motion::event(c, fixture, run, msg.header, bytes[wire::HEADER_BYTES..]),
    _ => false,
  }
}

fn check_damage(t: goosetest::Test&, bytes: const u8[:], x: i32, full: bool) {
  match wire::peek_msg(bytes) {
    Complete msg => {
      t.assert_eq(4, msg.header.object_id);
      t.assert_eq(wl::SURFACE_REQ_DAMAGE, msg.header.opcode);
      var reader = binary::reader(bytes[wire::HEADER_BYTES..msg.header.size]);
      let damage, ok = wl::decode_surface_damage(reader);
      t.assert_true(ok);
      t.assert_eq(x, damage.x);
      t.assert_eq(if full { 0 } else { 328 }, damage.y);
      t.assert_eq(if full { 1280 } else { 64 }, damage.width);
      t.assert_eq(if full { 720 } else { 64 }, damage.height);
    },
    _ => { t.assert_true(false); },
  }
}

fn check_pixel(t: goosetest::Test&, fd: i32, slot: i64, x: i32, expected: u8) {
  var pixel: u8[4] = [0; 4];
  let offset = slot * motion::SIZE + motion::TOP * motion::STRIDE + x * 4;
  t.assert_eq(4, linux::pread_once(fd, pixel, offset));
  t.assert_eq(expected, pixel[0]);
  t.assert_eq(expected, pixel[1]);
  t.assert_eq(expected, pixel[2]);
}

fn test_motion_damage_and_delayed_release(t: goosetest::Test&) {
  var c = client::Client {};
  let peer = setup(t, c);
  defer linux::close_fd(peer);
  defer client::disconnect(c);
  let name = "motion-test\0";
  let fd = linux::memfd_create(name[0], linux::MFD_CLOEXEC);
  t.assert_true(fd >= 0);
  defer linux::close_fd(fd);
  var fixture = motion::Fixture {};
  var run = motion::Run {};
  var events: u8[>..] = [];
  t.assert_true(motion::create_buffers(c, fixture, 3, fd));
  t.assert_eq(1, io::fd_count(c.tx_fds));
  t.assert_true(client::flush_once(c) == client::FlushStatus.Flushed);
  check_pixel(t, fd, 0, 0, motion::BACKGROUND);
  check_pixel(t, fd, 1, 0, motion::BACKGROUND);

  t.assert_true(motion::draw(c, fixture, fd));
  check_damage(t, c.tx[20..], 0, true);
  t.assert_true(motion::submit(c, run, fixture.x));
  t.assert_true(run.samples[0].outcome == motion::Outcome.Unavailable);
  t.assert_eq(0, run.pending.count);
  wl::send_callback_done(events, run.callback, 10);
  t.assert_true(deliver(c, fixture, run, events));

  // the first frame callback did not release its storage
  t.assert_eq(1, motion::free_slot(fixture));
  t.assert_true(motion::draw(c, fixture, fd));
  check_damage(t, c.tx[20..], 0, false);
  check_damage(t, c.tx[44..], 8, false);
  t.assert_true(motion::submit(c, run, fixture.x));
  wl::send_callback_done(events, run.callback, 11);
  t.assert_true(deliver(c, fixture, run, events));
  t.assert_false(motion::draw(c, fixture, fd));
  check_pixel(t, fd, 0, 0, motion::SQUARE);
  check_pixel(t, fd, 1, 0, motion::BACKGROUND);

  // range zero last held x=0, but damage is relative to the surface at x=8
  wl::send_buffer_release(events, fixture.buffers[0].id);
  t.assert_true(deliver(c, fixture, run, events));
  t.assert_true(motion::draw(c, fixture, fd));
  check_damage(t, c.tx[20..], 8, false);
  check_damage(t, c.tx[44..], 16, false);
  check_pixel(t, fd, 0, 0, motion::BACKGROUND);
  check_pixel(t, fd, 0, 16, motion::SQUARE);
  check_pixel(t, fd, 1, 8, motion::SQUARE);
}

fn test_motion_reverses_at_both_edges(t: goosetest::Test&) {
  var c = client::Client {};
  let peer = setup(t, c);
  defer linux::close_fd(peer);
  defer client::disconnect(c);
  let name = "motion-edges\0";
  let fd = linux::memfd_create(name[0], linux::MFD_CLOEXEC);
  t.assert_true(fd >= 0);
  defer linux::close_fd(fd);
  var fixture = motion::Fixture {};
  t.assert_true(motion::create_buffers(c, fixture, 3, fd));

  for frame in 306 {
    c.tx.clear();
    let slot = motion::free_slot(fixture);
    t.assert_true(motion::draw(c, fixture, fd));
    let phase = frame % 304;
    let expected = 8 * min(phase, 304 - phase);
    t.assert_eq(expected, fixture.x);
    if frame == 153 || frame == 305 {
      check_damage(t, c.tx[20..], if frame == 153 { 1216 } else { 0 }, false);
      check_damage(t, c.tx[44..], expected as i32, false);
    }
    fixture.buffers[slot].busy = false;
  }
}

fn check_feedback_request(t: goosetest::Test&, peer: i32, callback: u32, feedback: u32) {
  var expected: u8[>..] = [];
  wl_req::req_surface_frame(expected, 4, callback);
  wp_req::req_presentation_feedback(expected, 9, 4, feedback);
  wl_req::req_surface_commit(expected, 4);
  var requests: u8[64] = [0; 64];
  var size: i64 = 0;
  while size < expected.len {
    let count = linux::socket_read(peer, requests[size..]);
    guard count > 0 else {
      t.assert_true(false);
      return;
    }
    size += count;
  }
  t.assert_true(requests[..size] == expected);
}

fn test_motion_independent_feedback(t: goosetest::Test&) {
  var c = client::Client {};
  let peer = setup(t, c);
  defer linux::close_fd(peer);
  defer client::disconnect(c);
  var fixture = motion::Fixture {};
  fixture.buffers[0] = motion::Buffer {
    id: 8,
    busy: true
  };
  var run = motion::Run {
    presentation: 9,
    ..
  };
  run.outputs.push(10);
  var events: u8[>..] = [];

  // no clock event yet, but feedback is still requested
  t.assert_true(motion::submit(c, run, 0));
  let first = run.samples[0].feedback;
  check_feedback_request(t, peer, run.callback, first);
  t.assert_eq(-1, run.samples[0].commit_ns);
  wl::send_buffer_release(events, 8);
  t.assert_true(deliver(c, fixture, run, events));
  t.assert_false(fixture.buffers[0].busy);
  t.assert_false(motion::submit(c, run, 8));
  t.assert_eq(-1, run.samples[0].callback_ms);
  wl::send_callback_done(events, run.callback, 0xffffffff);
  t.assert_true(deliver(c, fixture, run, events));
  t.assert_eq(4294967295, run.samples[0].callback_ms);
  t.assert_eq(0, run.presented);

  wp::send_presentation_clock_id(events, 9, 1);
  t.assert_true(deliver(c, fixture, run, events));
  t.assert_true(motion::submit(c, run, 8));
  let second = run.samples[1].feedback;
  t.assert_true(run.samples[1].commit_ns > 0);
  t.assert_eq(2, run.pending.count);

  wp::send_presentation_feedback_discarded(events, second);
  t.assert_true(deliver(c, fixture, run, events));
  wp::send_presentation_feedback_discarded(events, second);
  t.assert_false(deliver(c, fixture, run, events));
  t.assert_eq(1, run.discarded);
  t.assert_true(run.samples[1].outcome == motion::Outcome.Discarded);
  t.assert_eq(1, run.pending.count);
  t.assert_true(run.samples[0].outcome == motion::Outcome.Outstanding);

  wp::send_presentation_feedback_sync_output(events, first, 10);
  t.assert_true(deliver(c, fixture, run, events));
  wp::send_presentation_feedback_presented(events, first, 0, 1, 1_000_000_000, 0, 0, 0, 0);
  t.assert_false(deliver(c, fixture, run, events));
  t.assert_eq(1, run.pending.count);
  wp::send_presentation_feedback_presented(events, first, 1, 2, 345, 16666667, 1, 5, 3);
  t.assert_true(deliver(c, fixture, run, events));

  t.assert_eq(0, run.pending.count);
  t.assert_eq(1, run.presented);
  t.assert_eq(10, run.samples[0].output);
  t.assert_eq(4294967298000000345, run.samples[0].presented_ns);
  t.assert_eq(16666667, run.samples[0].refresh_ns);
  t.assert_eq(4294967301, run.samples[0].sequence);
  t.assert_eq(3, run.samples[0].flags);
  t.assert_eq(-1, run.samples[0].commit_ns);
  t.assert_eq(-1, motion::latency_ns(run.samples[0]));
  t.assert_ne(0, run.callback);
}

fn test_motion_partial_callback_timeout(t: goosetest::Test&) {
  var c = client::Client {};
  let peer = setup(t, c);
  defer linux::close_fd(peer);
  defer client::disconnect(c);
  let epfd = linux::epoll_create();
  defer linux::close_fd(epfd);
  t.assert_true(linux::epoll_ctl(epfd, linux::EPOLL_CTL_ADD, c.fd, linux::EPOLLIN, 0));
  var events: u8[>..] = [];
  wl::send_callback_done(events, 20, 42);
  t.assert_true(linux::socket_write(peer, events[..10]));

  var frame: u8[>..] = [];
  let deadline = clock_ns() + 5_000_000;
  let _, ok = client::receive(c, frame, epfd, deadline);
  t.assert_false(ok);
  t.assert_true(clock_ns() >= deadline);

  t.assert_true(linux::socket_write(peer, events[10..]));
  let header, received = client::receive(c, frame, epfd, clock_ns() + 1_000_000_000);
  t.assert_true(received);
  t.assert_eq(20, header.object_id);
  t.assert_eq(4, frame.len);
}

fn test_motion_clock_unavailable_and_latency(t: goosetest::Test&) {
  var c = client::Client {};
  let peer = setup(t, c);
  defer linux::close_fd(peer);
  defer client::disconnect(c);
  var run = motion::Run {
    presentation: 9,
    clock_id: 2147483647,
    ..
  };

  t.assert_true(motion::submit(c, run, 0));
  t.assert_eq(-1, run.samples[0].commit_ns);
  t.assert_eq(1, run.pending.count);

  var sample = motion::Sample {
    x: 8,
    commit_ns: 150,
    ..
  };
  t.assert_eq(-1, motion::latency_ns(sample));
  sample.presented_ns = 149;
  t.assert_eq(-1, motion::latency_ns(sample));
  sample.presented_ns = 220;
  t.assert_eq(70, motion::latency_ns(sample));
}
