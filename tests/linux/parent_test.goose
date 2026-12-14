// Parent display reads after backpressure, timeouts and cancellation.
namespace parent_test;

import goosetest;
import native.linux;
import native.wayland.wayland_client;
import src.render.nested.output;

fn test_parent_retry_cancels_read_before_sync_reply(t: goosetest::Test&) {
  var pair: i32[2] = [-1; 2];
  let flags = linux::SOCK_STREAM | linux::SOCK_CLOEXEC | linux::SOCK_NONBLOCK;
  t.assert_eq(0, linux::socketpair(linux::AF_UNIX, flags, 0, pair[0]));

  defer linux::close_fd(pair[1]);

  var window = nested::Window {
    display: parent::connect_fd(pair[0]),
    redraw: true
  };
  t.assert_true(window.display != 0);

  defer nested::close_window(window);

  let epfd = linux::epoll_create();
  t.assert_true(epfd >= 0);

  defer linux::close_fd(epfd);

  // a failed interest update must cancel the prepared read before we retry
  t.assert_false(nested::wait_events(window, epfd, pair[0]));
  t.assert_true(linux::epoll_ctl(epfd, linux::EPOLL_CTL_ADD, pair[0], linux::EPOLLIN, nested::TAG_DISPLAY));

  // fill the outgoing socket so the sync must survive a failed flush
  var bytes: u8[4096] = [0; 4096];
  while linux::send(pair[0], bytes[0], 4096, linux::MSG_DONTWAIT) > 0 {}
  t.assert_eq(linux::EAGAIN, linux::errno());

  window.callback = parent::sync(window.display);
  t.assert_true(window.callback != 0);
  t.assert_true(nested::wait_events(window, epfd, pair[0]));

  while linux::recv(pair[1], bytes[0], 4096, linux::MSG_DONTWAIT) > 0 {}

  // retry, flush the request and time out without reading
  t.assert_true(nested::wait_events(window, epfd, pair[0]));
  t.assert_eq(12, linux::recv(pair[1], bytes[0], 4096, linux::MSG_DONTWAIT));

  var reply: u8[12] = [0, 0, 0, 0, 0, 0, 12, 0, 42, 0, 0, 0];
  reply[..4].copy_from(bytes[8..12]);
  t.assert_true(linux::write_fd(pair[1], reply));

  // an uncancelled reader would prevent libwayland from completing this read
  t.assert_true(nested::wait_events(window, epfd, pair[0]));

  var event = parent::Event {};
  t.assert_true(parent::dispatch(window.display, event) > 0);
  t.assert_eq(parent::DONE, event.kind);
  t.assert_eq(42, event.serial);
}

fn test_parent_stop_before_first_configure(t: goosetest::Test&) {
  var display: i32[2] = [-1; 2];
  var stop: i32[2] = [-1; 2];
  let flags = linux::SOCK_STREAM | linux::SOCK_CLOEXEC;
  t.assert_eq(0, linux::socketpair(linux::AF_UNIX, flags, 0, display[0]));

  defer linux::close_fd(display[1]);

  t.assert_eq(0, linux::socketpair(linux::AF_UNIX, flags, 0, stop[0]));

  defer linux::close_fd(stop[0]);

  // a silent parent must not delay shutdown or require a Vulkan device
  linux::close_fd(stop[1]);
  t.assert_true(nested::run_output(display[0], stop[0]));
}
