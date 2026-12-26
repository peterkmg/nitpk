// Strict request decoding and ordered, nonblocking subscriptions.
namespace control_test;

import goosetest;
import libnit;
import src.control.socket;

fn test_request_fields(t: goosetest::Test&) {
  let valid = control::parse_request(
    "{\"command\":\"focus\",\"slot\":0,\"gen\":4294967295,\"instance_id\":33,\"request_id\":2}"
  );
  t.assert_true(valid.command == control::Command.Focus);
  t.assert_eq(0xFFFFFFFF, valid.target.gen);
  t.assert_eq(33, valid.instance);

  for bad in [
    "null",
    "{}",
    "{\"command\":\"list\",\"request_id\":0}",
    "{\"command\":\"list\",\"request_id\":1}x",
    "{\"command\":\"list\",\"request_id\":1,\"request_id\":2}",
    "{\"command\":\"subscribe\",\"request_id\":true}",
    "{\"command\":\"focus\",\"slot\":0,\"gen\":0,\"instance_id\":33,\"request_id\":2}",
    "{\"command\":\"focus\",\"slot\":-1,\"gen\":1,\"instance_id\":33,\"request_id\":2}",
    "{\"command\":\"focus\",\"slot\":1,\"gen\":4294967296,\"instance_id\":33,\"request_id\":2}",
  ] {
    t.assert_true(control::parse_request(bad).command == control::Command.Invalid);
  }
}

fn test_blocked_reader_does_not_hold_cursor(t: goosetest::Test&) {
  var hub = control::Hub {};
  var state = wayland::State {};
  hub.observe(state, 1);
  t.assert_eq(0, hub.events);
  t.assert_eq(0, hub.buf.len);

  var pair: i32[2] = [-1, -1];
  t.assert_true(platform::seqpacket_pair(pair));
  defer platform::close_fd(pair[1]);
  t.assert_true(platform::same_user(pair[0]));
  t.assert_true(platform::set_send_buffer(pair[0], 4096) > 0);
  hub.peers[0].fd = pair[0];
  hub.peers[0].subscribed = true;
  hub.readers = 1;

  for i in 10000 { hub.publish(state, 1, i + 1, "stale_window"); }

  t.assert_eq(10001, hub.cursor.seq);
  t.assert_eq(0, hub.cursor.revision);
  t.assert_eq(0, hub.readers);
  t.assert_eq(1, hub.dropped);
  t.assert_eq(-1, hub.peers[0].fd);
  t.assert_true(hub.events < 10000);
}
