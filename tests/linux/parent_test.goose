// Parent display reads after backpressure, timeouts and cancellation.
namespace parent_test;

import goosetest;
import native.linux;
import native.wayland.wayland_client;
import src.core.dispatch;
import src.geom.geom;
import src.render.backends.nested.output;
import src.render.device;
import src.wire.server;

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

  // fill the outgoing socket so the sync must survive a failed flush
  var bytes: u8[4096] = [0; 4096];
  while linux::send(pair[0], bytes[0], 4096, linux::MSG_DONTWAIT) > 0 {}
  t.assert_eq(linux::EAGAIN, linux::errno());

  window.callback = parent::sync(window.display);
  t.assert_true(window.callback != 0);

  // a failed change to writable interest must cancel the read and leave the mask unchanged
  t.assert_false(nested::wait_events(window, epfd, pair[0]));
  t.assert_eq(linux::EPOLLIN, window.display_events);
  t.assert_true(linux::epoll_ctl(epfd, linux::EPOLL_CTL_ADD, pair[0], window.display_events, nested::TAG_DISPLAY));

  t.assert_true(nested::wait_events(window, epfd, pair[0]));
  t.assert_eq(linux::EPOLLIN | linux::EPOLLOUT, window.display_events);

  while linux::recv(pair[1], bytes[0], 4096, linux::MSG_DONTWAIT) > 0 {}

  // retry, flush the request and time out without reading
  t.assert_true(nested::wait_events(window, epfd, pair[0]));
  t.assert_eq(linux::EPOLLIN, window.display_events);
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
  t.assert_true(nested::run_output(display[0], stop[0], core::FIRST_OUTPUT));
}

fn test_parent_stop_drains_unclaimed_image(t: goosetest::Test&) {
  var display: i32[2] = [-1; 2];
  let flags = linux::SOCK_STREAM | linux::SOCK_CLOEXEC;
  t.assert_eq(0, linux::socketpair(linux::AF_UNIX, flags, 0, display[0]));
  defer linux::close_fd(display[1]);

  let epfd = linux::epoll_create();
  t.assert_true(epfd >= 0);
  defer linux::close_fd(epfd);

  var output = nested::Output {};
  t.assert_true(nested::start(output, display[0], epfd, wire::TAG_PARENT));

  t.assert_true(qput(render::Device {}));
  t.assert_true(qput(nested::Lease {
    target: nested::Attachment {
      image: 1,
      width: 8,
      height: 8,
      ..
    },
    generation: 1,
    count: 2,
    index: 0,
    format: 0,
    signal: 0,
    trace: render::AcquisitionTrace {},
  }));
  t.assert_true(nested::stop(output));
  let _, has_target = qpoll<nested::Lease>();
  t.assert_false(has_target);
  let _, has_device = qpoll<render::Device>();
  t.assert_false(has_device);
  t.assert_eq(core::FIRST_OUTPUT, output.name);

  var replacement: i32[2] = [-1; 2];
  t.assert_eq(0, linux::socketpair(linux::AF_UNIX, flags, 0, replacement[0]));
  defer linux::close_fd(replacement[1]);
  t.assert_true(nested::start(output, replacement[0], epfd, wire::TAG_PARENT));
  t.assert_eq(core::FIRST_OUTPUT + 1, output.name);
  t.assert_true(nested::stop(output));
}
