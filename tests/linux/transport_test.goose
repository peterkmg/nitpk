// Linux transport integration tests: SCM_RIGHTS and nonblocking wire socket I/O.
namespace transport_test;

import slice_pool;

import goosetest;
import native.linux;
import src.io.span;
import src.wire.client;
import src.wire.server;

fn test_scm_rights(t: goosetest::Test&) {
  var sockets: i32[2] = [-1; 2];
  t.assert_eq(0, linux::socketpair(linux::AF_UNIX, linux::SOCK_STREAM | linux::SOCK_CLOEXEC, 0, sockets[0]));
  defer linux::close_fd(sockets[0]);
  defer linux::close_fd(sockets[1]);
  let tx = sockets[0];
  let rx = sockets[1];

  var pipe: i32[2] = [-1; 2];
  t.assert_eq(0, linux::pipe2(pipe[0], linux::SOCK_NONBLOCK | linux::SOCK_CLOEXEC));
  defer linux::close_fd(pipe[0]);
  defer linux::close_fd(pipe[1]);

  let message = "ab";
  var bytes: u8[2] = [0; 2];
  var received: i32[1] = [-1; 1];
  var nfds: i32 = 0;
  defer linux::close_fd(received[0]);
  t.assert_eq(-1, linux::recv_msg(rx, bytes, received, nfds));
  t.assert_eq(0, nfds);

  t.assert_eq(message.len as i32, linux::send_msg(tx, message, [pipe[1]]));
  t.assert_eq(message.len as i32, linux::recv_msg(rx, bytes, received, nfds));
  t.assert_eq(1, nfds);
  t.assert_true(bytes[..] == message);
  t.assert_true(linux::write_fd(received[0], bytes));
  linux::close_fd(received[0]);
  received[0] = -1;
  t.assert_eq(message.len, linux::read(pipe[0], bytes[0], bytes.len as u64));
  t.assert_true(bytes[..] == message);

  t.assert_eq(message.len as i32, linux::send_msg(tx, message, [pipe[1], pipe[1]]));
  linux::close_fd(pipe[1]);
  pipe[1] = -1;
  t.assert_eq(-2, linux::recv_msg(rx, bytes, received, nfds));
  t.assert_eq(1, nfds);
  linux::close_fd(received[0]);
  received[0] = -1;

  // excess descriptor must already be closed for the pipe to reach EOF
  t.assert_eq(0, linux::read(pipe[0], bytes[0], bytes.len as u64));
}

fn test_wire_client_socket_read_flush_and_fd_policy(t: goosetest::Test&) {
  var socks: i32[2] = [-1; 2];
  t.assert_eq(
    0,
    linux::socketpair(linux::AF_UNIX, linux::SOCK_STREAM | linux::SOCK_NONBLOCK | linux::SOCK_CLOEXEC, 0, socks[0]),
  );
  defer linux::close_fd(socks[0]);
  defer linux::close_fd(socks[1]);

  let epfd = linux::epoll_create();
  t.assert_true(epfd >= 0);
  defer linux::close_fd(epfd);
  t.assert_true(linux::epoll_ctl(epfd, linux::EPOLL_CTL_ADD, socks[0], linux::EPOLLIN, wire::client_tag(0, 1)));

  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var c = wire::Client {
    active: true,
    gen: 1,
    fd: socks[0],
    ..
  };
  defer wire::free_client_buffers(rx, tx, c);

  // empty nonblocking socket returns WouldBlock
  t.assert_true(match wire::read_client_chunk(rx, c) {
    WouldBlock => true,
    _ => false
  });

  // peer write arrives via read_client_chunk directly into rx span
  t.assert_true(linux::socket_write(socks[1], "hello-wire"));
  t.assert_true(match wire::read_client_chunk(rx, c) {
    Read => true,
    _ => false
  });
  t.assert_true(wire::recv_view(rx, c) == "hello-wire");
  wire::consume_recv(c, 10);
  t.assert_eq(0, wire::recv_pending(c));

  // queue_bytes + flush_client_io delivers bytes to peer
  t.assert_true(wire::queue_bytes(tx, c, "reply-wire"));
  t.assert_true(wire::flush_client_io(epfd, tx, 0, c));
  t.assert_eq(0, wire::send_pending(c));
  var got: u8[10] = [0; 10];
  t.assert_eq(10, linux::socket_read(socks[1], got));
  t.assert_true(got[..] == "reply-wire");

  // unexpected SCM_RIGHTS fd while ALLOW_CLIENT_FDS is false returns Err and closes received fd
  var pipe: i32[2] = [-1; 2];
  t.assert_eq(0, linux::pipe2(pipe[0], linux::SOCK_NONBLOCK | linux::SOCK_CLOEXEC));
  defer linux::close_fd(pipe[0]);
  t.assert_eq(1, linux::send_msg(socks[1], "x", [pipe[1]]));
  linux::close_fd(pipe[1]);
  t.assert_true(match wire::read_client_chunk(rx, c) {
    Err => true,
    _ => false
  });
  var eof_byte: u8[1] = [0; 1];
  t.assert_eq(0, linux::read(pipe[0], eof_byte[0], 1));

  // peer closing write side reports Eof
  t.assert_true(linux::shut_write(socks[1]));
  t.assert_true(match wire::read_client_chunk(rx, c) {
    Eof => true,
    _ => false
  });
}
