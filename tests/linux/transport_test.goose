// Linux transport integration tests: SCM_RIGHTS and nonblocking wire socket I/O.
namespace transport_test;

import slice_pool;

import goosetest;
import native.linux;
import src.io.fd_queue;
import src.io.span;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.wire.client;
import src.wire.codec;
import src.wire.server;
import tests.common.proto.output;
import tests.common.proto.presentation;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;
import tests.probe_client.probe_client;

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
  t.assert_true(match wire::read_chunk(rx, c) {
    WouldBlock => true,
    _ => false
  });

  // peer write arrives via read_chunk directly into rx span
  t.assert_true(linux::socket_write(socks[1], "hello-wire"));
  t.assert_true(match wire::read_chunk(rx, c) {
    Read => true,
    _ => false
  });
  t.assert_true(wire::recv_view(rx, c) == "hello-wire");
  io::consume_span(c.recv, 10);
  t.assert_eq(0, io::pending_bytes(c.recv));

  // queue_bytes + flush_client delivers bytes to peer
  t.assert_true(wire::queue_bytes(tx, c, "reply-wire"));
  t.assert_true(wire::flush_client(epfd, tx, 0, c));
  t.assert_eq(0, io::pending_bytes(c.send));
  var got: u8[10] = [0; 10];
  t.assert_eq(10, linux::socket_read(socks[1], got));
  t.assert_true(got[..] == "reply-wire");

  // unexpected SCM_RIGHTS fd while ALLOW_CLIENT_FDS is false returns Err and closes received fd
  var pipe: i32[2] = [-1; 2];
  t.assert_eq(0, linux::pipe2(pipe[0], linux::SOCK_NONBLOCK | linux::SOCK_CLOEXEC));
  defer linux::close_fd(pipe[0]);
  t.assert_eq(1, linux::send_msg(socks[1], "x", [pipe[1]]));
  linux::close_fd(pipe[1]);
  t.assert_true(match wire::read_chunk(rx, c) {
    Err => true,
    _ => false
  });
  var eof_byte: u8[1] = [0; 1];
  t.assert_eq(0, linux::read(pipe[0], eof_byte[0], 1));

  // peer closing write side reports Eof
  t.assert_true(linux::shut_write(socks[1]));
  t.assert_true(match wire::read_chunk(rx, c) {
    Eof => true,
    _ => false
  });
}

// Creates a nonblocking close-on-exec `AF_UNIX` stream socketpair.
//
// **Parameters**
//
// - `t` — Test context for assertions.
//
// **Returns**
//
// Pair of connected socket descriptors.
fn make_nonblock_pair(t: goosetest::Test&) -> i32, i32 {
  var socks: i32[2] = [-1; 2];
  let flags = linux::SOCK_STREAM | linux::SOCK_NONBLOCK | linux::SOCK_CLOEXEC;
  t.assert_eq(0, linux::socketpair(linux::AF_UNIX, flags, 0, socks[0]));
  return socks[0], socks[1];
}

// Creates a nonblocking close-on-exec pipe pair.
//
// **Parameters**
//
// - `t` — Test context for assertions.
//
// **Returns**
//
// Pipe read and write descriptors.
fn make_pipe(t: goosetest::Test&) -> i32, i32 {
  var ends: i32[2] = [-1; 2];
  t.assert_eq(0, linux::pipe2(ends[0], linux::SOCK_NONBLOCK | linux::SOCK_CLOEXEC));
  return ends[0], ends[1];
}

// Fills the send buffer of nonblocking `fd` until `EAGAIN` and returns the bytes written.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `fd` — Nonblocking Unix stream socket descriptor.
//
// **Returns**
//
// Total bytes written before hitting `EAGAIN`.
fn saturate_socket(t: goosetest::Test&, fd: i32) -> i64 {
  var fill: u8[4096] = [0x5A; 4096];
  var no_fds: i32[1] = [-1];
  var filled: i64 = 0;

  loop {
    let n = linux::send_msg(fd, fill, no_fds[..0]);
    if n == -1 { break; }
    t.assert_true(n > 0);
    filled += n;
  }

  t.assert_true(filled > 0);
  return filled;
}

// Drains all currently readable bytes and FDs from `fd`, closing every received FD.
//
// **Parameters**
//
// - `fd` — Nonblocking Unix stream socket descriptor.
// - `bytes_out` — Accumulator incremented by received byte count.
// - `fds_out` — Accumulator incremented by received descriptor count.
fn drain_socket_with_fds(fd: i32, bytes_out: i64&, fds_out: i64&) {
  var buf: u8[4096] = [0; 4096];
  var got_fds: i32[32] = [-1; 32];
  var nfds: i32 = 0;

  loop {
    let n = linux::recv_msg(fd, buf, got_fds, nfds);
    if n <= 0 { break; }
    bytes_out += n;
    if nfds > 0 {
      fds_out += nfds;
      io::close_fds(got_fds[..nfds]);
    }
  }
}

fn test_probe_client_short_writes_with_fds(t: goosetest::Test&) {
  let client_fd, peer_fd = make_nonblock_pair(t);
  defer linux::close_fd(peer_fd);

  var client = probe_client::Client {
    fd: client_fd,
    ..
  };
  defer probe_client::disconnect(client);

  let filled = saturate_socket(t, client.fd);
  let read_a, write_a = make_pipe(t);
  let read_b, write_b = make_pipe(t);
  defer linux::close_fd(read_a);
  defer linux::close_fd(read_b);

  t.assert_true(wl_req::req_shm_create_pool(client.tx, client.tx_fds, 3, 10, write_a, 4096));
  t.assert_true(wl_req::req_shm_create_pool(client.tx, client.tx_fds, 3, 11, write_b, 8192));

  var chunk: u8[4096] = [0x33; 4096];
  for _ in(filled / 4096) + 2 { client.tx.append(chunk); }
  let total_payload = client.tx.len;

  // EAGAIN before any byte is sent must keep bytes and tx_fds intact
  t.assert_true(probe_client::flush_once(client) == probe_client::FlushStatus.WouldBlock);
  t.assert_eq(total_payload, client.tx.len);
  t.assert_eq(2, io::fd_count(client.tx_fds));

  var drain_buf: u8[4096] = [0; 4096];
  var got_fds: i32[32] = [-1; 32];
  var nfds: i32 = 0;
  var total_bytes: i64 = 0;
  var total_fds: i64 = 0;
  var short_write_seen = false;

  while client.tx.len > 0 {
    let n = linux::recv_msg(peer_fd, drain_buf, got_fds, nfds);
    if n > 0 {
      total_bytes += n;
      if nfds > 0 {
        total_fds += nfds;
        io::close_fds(got_fds[..nfds]);
      }
    }

    let status = probe_client::flush_once(client);
    if status == probe_client::FlushStatus.WouldBlock && client.tx.len < total_payload {
      t.assert_eq(0, io::fd_count(client.tx_fds));
      short_write_seen = true;
    } else {
      t.assert_true(status != probe_client::FlushStatus.Err);
    }
  }

  drain_socket_with_fds(peer_fd, total_bytes, total_fds);

  t.assert_true(short_write_seen);
  t.assert_eq(filled + total_payload, total_bytes);
  t.assert_eq(2, total_fds);

  var eof_byte: u8[1] = [0; 1];
  t.assert_eq(0, linux::read(read_a, eof_byte[0], 1));
  t.assert_eq(0, linux::read(read_b, eof_byte[0], 1));
}

fn test_wire_flush_client_short_writes_with_fds(t: goosetest::Test&) {
  let server_fd, peer_fd = make_nonblock_pair(t);
  defer linux::close_fd(server_fd);
  defer linux::close_fd(peer_fd);

  let epfd = linux::epoll_create();
  t.assert_true(epfd >= 0);
  defer linux::close_fd(epfd);
  t.assert_true(linux::epoll_ctl(epfd, linux::EPOLL_CTL_ADD, server_fd, linux::EPOLLIN, wire::client_tag(0, 1)));

  var rx_pool = slice_pool<u8> {};
  var tx_pool = slice_pool<u8> {};
  var client = wire::Client {
    active: true,
    gen: 1,
    fd: server_fd,
    ..
  };
  defer {
    io::close_fd_queue(client.send_fds);
    wire::free_client_buffers(rx_pool, tx_pool, client);
  }

  let filled = saturate_socket(t, server_fd);
  let read_fd, write_fd = make_pipe(t);
  defer linux::close_fd(read_fd);
  t.assert_true(io::push_fd(client.send_fds, write_fd));

  var fill: u8[4096] = [0x6B; 4096];
  var big_msg: u8[>..] = [];
  for _ in 16 { big_msg.append(fill); }
  t.assert_true(wire::queue_bytes(tx_pool, client, big_msg));

  // EAGAIN before first byte keeps send_fds queued
  t.assert_true(wire::flush_client(epfd, tx_pool, 0, client));
  t.assert_eq(big_msg.len, io::pending_bytes(client.send));
  t.assert_eq(1, io::fd_count(client.send_fds));

  var drain_buf: u8[4096] = [0; 4096];
  var got_fds: i32[32] = [-1; 32];
  var nfds: i32 = 0;
  var received_bytes: i64 = 0;
  var received_fds: i64 = 0;

  while io::pending_bytes(client.send) > 0 {
    let n = linux::recv_msg(peer_fd, drain_buf, got_fds, nfds);
    if n > 0 {
      received_bytes += n;
      if nfds > 0 {
        received_fds += nfds;
        io::close_fds(got_fds[..nfds]);
      }
    }

    t.assert_true(wire::flush_client(epfd, tx_pool, 0, client));
    if io::pending_bytes(client.send) < big_msg.len {
      t.assert_eq(0, io::fd_count(client.send_fds));
    }
  }

  drain_socket_with_fds(peer_fd, received_bytes, received_fds);

  t.assert_eq(filled + big_msg.len, received_bytes);
  t.assert_eq(1, received_fds);

  var eof_byte: u8[1] = [0; 1];
  t.assert_eq(0, linux::read(read_fd, eof_byte[0], 1));
}

fn test_probe_client_recv_fds_trunc_and_disconnect(t: goosetest::Test&) {
  let client_fd, peer_fd = make_nonblock_pair(t);
  defer linux::close_fd(peer_fd);

  var client = probe_client::Client {
    fd: client_fd,
    ..
  };

  let rx_read, rx_write = make_pipe(t);
  let tx_read, tx_write = make_pipe(t);
  defer linux::close_fd(rx_read);
  defer linux::close_fd(tx_read);

  // receive an FD into rx_fds and stage another in tx_fds
  var msg: u8[1] = [1];
  t.assert_eq(1, linux::send_msg(peer_fd, msg, [rx_write]));
  linux::close_fd(rx_write);

  t.assert_true(probe_client::read_chunk(client) == probe_client::RecvStatus.Read);
  t.assert_eq(1, io::fd_count(client.rx_fds));
  t.assert_true(io::push_fd(client.tx_fds, tx_write));

  // truncated SCM_RIGHTS (> 32 FDs) fails read_chunk and closes all 33 excess FDs
  var read_fds: i32[33] = [-1; 33];
  var write_fds: i32[33] = [-1; 33];
  defer io::close_fds(read_fds);
  for i in 33 {
    let read_fd, write_fd = make_pipe(t);
    read_fds[i] = read_fd;
    write_fds[i] = write_fd;
  }

  t.assert_eq(1, linux::send_rights(peer_fd, msg[0], 1, write_fds[0], 33, linux::MSG_DONTWAIT | linux::MSG_NOSIGNAL));
  io::close_fds(write_fds);

  t.assert_true(probe_client::read_chunk(client) == probe_client::RecvStatus.Err);
  var eof_byte: u8[1] = [0; 1];
  for i in 33 { t.assert_eq(0, linux::read(read_fds[i], eof_byte[0], 1)); }

  // disconnect closes all queued rx_fds and tx_fds cleanly
  probe_client::disconnect(client);
  t.assert_eq(0, io::fd_count(client.rx_fds));
  t.assert_eq(0, io::fd_count(client.tx_fds));
  t.assert_eq(0, linux::read(rx_read, eof_byte[0], 1));
  t.assert_eq(0, linux::read(tx_read, eof_byte[0], 1));
}
