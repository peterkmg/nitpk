// Live socketpair failure-path tests for EOF, disconnect, truncation, FD overflow, and default policy.
namespace fd_failure_test;

import slice_pool;

import goosetest;
import native.linux;
import src.core.dispatch;
import src.core.state;
import src.io.fd_queue;
import src.runtime.event_loop;
import src.runtime.scheduler;
import src.wire.client;
import src.wire.codec;
import src.wire.server;
import tests.common.proto.wayland_client;
import tests.common.socket_peer;
import tests.linux.fd_dispatch_test;

// Opens 33 nonblocking pipes into `read_fds` and `write_fds` for truncation and overflow tests.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `read_fds` — Destination array receiving the 33 read ends.
// - `write_fds` — Destination array receiving the 33 write ends.
fn make_pipe_batch(t: goosetest::Test&, read_fds: i32[:], write_fds: i32[:]) {
  for i in read_fds.len {
    let read_fd, write_fd = fd_dispatch_test::make_pipe(t);
    read_fds[i] = read_fd;
    write_fds[i] = write_fd;
  }
}

fn test_eof_missing_rights_skips_later_requests(t: goosetest::Test&) {
  var srv = wire::Server {};
  fd_dispatch_test::init_test_server(t, srv, true);
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var rt = runtime::Loop {};
  var rec = fd_dispatch_test::ShmRecorder {};

  var eof_peer = socket_peer::Peer {};
  var healthy = socket_peer::Peer {};
  t.assert_true(socket_peer::attach(srv, eof_peer));
  t.assert_true(socket_peer::attach(srv, healthy));
  defer {
    socket_peer::close_fd(eof_peer);
    socket_peer::close_fd(healthy);
    core::disconnect_client(srv, rx, tx, state, eof_peer.slot);
    core::disconnect_client(srv, rx, tx, state, healthy.slot);
    linux::close_fd(srv.epfd);
  }

  let first_sync = socket_peer::alloc_id(eof_peer);
  let trailing_sync = socket_peer::alloc_id(eof_peer);
  var batch: u8[>..] = [];
  t.assert_true(wl_req::req_display_sync(batch, wire::DISPLAY_ID, first_sync));
  t.assert_true(fd_dispatch_test::append_create_pool_bytes(batch, 60, 4096));
  t.assert_true(wl_req::req_display_sync(batch, wire::DISPLAY_ID, trailing_sync));

  t.assert_true(linux::socket_write(eof_peer.peer_fd, batch));
  t.assert_true(linux::shut_write(eof_peer.peer_fd));

  // half-close flushes first_sync, skips suspended create_pool and trailing_sync, and disconnects
  t.assert_true(fd_dispatch_test::step_shm(srv, rx, tx, state, rt, rec));
  t.assert_true(socket_peer::drain(eof_peer) > 0);
  t.assert_eq(1, eof_peer.done_ids.len);
  t.assert_eq(first_sync, eof_peer.done_ids[0]);
  t.assert_eq(0, rec.pool_ids.len);
  t.assert_false(srv.clients[eof_peer.slot].active);

  // healthy peer continues cleanly
  let sync_id, sent = socket_peer::send_sync(healthy);
  t.assert_true(sent);
  t.assert_true(fd_dispatch_test::step_shm(srv, rx, tx, state, rt, rec));
  t.assert_true(socket_peer::drain(healthy) > 0);
  t.assert_eq(sync_id, healthy.done_ids[0]);
}

fn test_disconnect_closes_queued_fds(t: goosetest::Test&) {
  var srv = wire::Server {};
  fd_dispatch_test::init_test_server(t, srv, true);
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var rt = runtime::Loop {};
  var rec = fd_dispatch_test::ShmRecorder {};

  var drop_peer = socket_peer::Peer {};
  var healthy = socket_peer::Peer {};
  t.assert_true(socket_peer::attach(srv, drop_peer));
  t.assert_true(socket_peer::attach(srv, healthy));
  defer {
    socket_peer::close_fd(drop_peer);
    socket_peer::close_fd(healthy);
    core::disconnect_client(srv, rx, tx, state, drop_peer.slot);
    core::disconnect_client(srv, rx, tx, state, healthy.slot);
    linux::close_fd(srv.epfd);
  }

  let read_a, write_a = fd_dispatch_test::make_pipe(t);
  let read_b, write_b = fd_dispatch_test::make_pipe(t);
  defer linux::close_fd(read_a);
  defer linux::close_fd(read_b);

  // queue two FDs alongside an incomplete header, then drop the peer socket
  var partial: u8[4] = [1, 0, 0, 0];
  t.assert_eq(4, linux::send_msg(drop_peer.peer_fd, partial, [write_a, write_b]));
  linux::close_fd(write_a);
  linux::close_fd(write_b);

  t.assert_true(fd_dispatch_test::step_shm(srv, rx, tx, state, rt, rec));
  t.assert_eq(2, io::fd_count(srv.clients[drop_peer.slot].recv_fds));
  t.assert_false(fd_dispatch_test::is_pipe_eof(read_a));
  t.assert_false(fd_dispatch_test::is_pipe_eof(read_b));

  socket_peer::close_fd(drop_peer);
  t.assert_true(fd_dispatch_test::step_shm(srv, rx, tx, state, rt, rec));
  t.assert_false(srv.clients[drop_peer.slot].active);
  t.assert_true(fd_dispatch_test::is_pipe_eof(read_a));
  t.assert_true(fd_dispatch_test::is_pipe_eof(read_b));

  // healthy peer continues cleanly
  let sync_id, sent = socket_peer::send_sync(healthy);
  t.assert_true(sent);
  t.assert_true(fd_dispatch_test::step_shm(srv, rx, tx, state, rt, rec));
  t.assert_true(socket_peer::drain(healthy) > 0);
  t.assert_eq(sync_id, healthy.done_ids[0]);
}

fn test_truncation_closes_all_fds(t: goosetest::Test&) {
  var srv = wire::Server {};
  fd_dispatch_test::init_test_server(t, srv, true);
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var rt = runtime::Loop {};
  var rec = fd_dispatch_test::ShmRecorder {};

  var trunc_peer = socket_peer::Peer {};
  var healthy = socket_peer::Peer {};
  t.assert_true(socket_peer::attach(srv, trunc_peer));
  t.assert_true(socket_peer::attach(srv, healthy));
  defer {
    socket_peer::close_fd(trunc_peer);
    socket_peer::close_fd(healthy);
    core::disconnect_client(srv, rx, tx, state, trunc_peer.slot);
    core::disconnect_client(srv, rx, tx, state, healthy.slot);
    linux::close_fd(srv.epfd);
  }

  var read_fds: i32[33] = [-1; 33];
  var write_fds: i32[33] = [-1; 33];
  defer io::close_fds(read_fds);
  make_pipe_batch(t, read_fds, write_fds);

  // sending 33 FDs in one sendmsg exceeds MAX_CMSG_FDS (32) and triggers MSG_CTRUNC
  var one_byte: u8[1] = [1];
  t.assert_eq(
    1,
    linux::send_rights(trunc_peer.peer_fd, one_byte[0], 1, write_fds[0], 33, linux::MSG_DONTWAIT | linux::MSG_NOSIGNAL),
  );
  io::close_fds(write_fds);

  t.assert_true(fd_dispatch_test::step_shm(srv, rx, tx, state, rt, rec));
  t.assert_false(srv.clients[trunc_peer.slot].active);
  for i in 33 { t.assert_true(fd_dispatch_test::is_pipe_eof(read_fds[i])); }

  // healthy peer continues cleanly
  let sync_id, sent = socket_peer::send_sync(healthy);
  t.assert_true(sent);
  t.assert_true(fd_dispatch_test::step_shm(srv, rx, tx, state, rt, rec));
  t.assert_true(socket_peer::drain(healthy) > 0);
  t.assert_eq(sync_id, healthy.done_ids[0]);
  t.assert_eq(1, srv.live_clients);
}

fn test_fd_queue_overflow_closes_all_fds(t: goosetest::Test&) {
  var srv = wire::Server {};
  fd_dispatch_test::init_test_server(t, srv, true);
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var rt = runtime::Loop {};
  var rec = fd_dispatch_test::ShmRecorder {};

  var over_peer = socket_peer::Peer {};
  var healthy = socket_peer::Peer {};
  t.assert_true(socket_peer::attach(srv, over_peer));
  t.assert_true(socket_peer::attach(srv, healthy));
  defer {
    socket_peer::close_fd(over_peer);
    socket_peer::close_fd(healthy);
    core::disconnect_client(srv, rx, tx, state, over_peer.slot);
    core::disconnect_client(srv, rx, tx, state, healthy.slot);
    linux::close_fd(srv.epfd);
  }

  var read_fds: i32[33] = [-1; 33];
  var write_fds: i32[33] = [-1; 33];
  defer io::close_fds(read_fds);
  make_pipe_batch(t, read_fds, write_fds);

  // fill recv_fds to FD_QUEUE_CAP (32), then send one more FD to overflow
  var one_byte: u8[1] = [1];
  t.assert_eq(1, linux::send_msg(over_peer.peer_fd, one_byte, write_fds[..16]));
  t.assert_eq(1, linux::send_msg(over_peer.peer_fd, one_byte, write_fds[16..32]));
  t.assert_true(fd_dispatch_test::step_shm(srv, rx, tx, state, rt, rec));
  t.assert_eq(32, io::fd_count(srv.clients[over_peer.slot].recv_fds));

  t.assert_eq(1, linux::send_msg(over_peer.peer_fd, one_byte, write_fds[32..33]));
  io::close_fds(write_fds);

  t.assert_true(fd_dispatch_test::step_shm(srv, rx, tx, state, rt, rec));
  t.assert_false(srv.clients[over_peer.slot].active);
  for i in 33 { t.assert_true(fd_dispatch_test::is_pipe_eof(read_fds[i])); }

  // healthy peer continues cleanly
  let sync_id, sent = socket_peer::send_sync(healthy);
  t.assert_true(sent);
  t.assert_true(fd_dispatch_test::step_shm(srv, rx, tx, state, rt, rec));
  t.assert_true(socket_peer::drain(healthy) > 0);
  t.assert_eq(sync_id, healthy.done_ids[0]);
  t.assert_eq(1, srv.live_clients);
}

fn test_default_fd_rejection_keeps_healthy_peer(t: goosetest::Test&) {
  var srv = wire::Server {};
  fd_dispatch_test::init_test_server(t, srv, wire::ALLOW_CLIENT_FDS);
  t.assert_false(srv.allow_client_fds);

  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var rt = runtime::Loop {};
  var bad_peer = socket_peer::Peer {};
  var healthy = socket_peer::Peer {};
  t.assert_true(socket_peer::attach(srv, bad_peer));
  t.assert_true(socket_peer::attach(srv, healthy));
  defer {
    socket_peer::close_fd(bad_peer);
    socket_peer::close_fd(healthy);
    core::disconnect_client(srv, rx, tx, state, bad_peer.slot);
    core::disconnect_client(srv, rx, tx, state, healthy.slot);
    linux::close_fd(srv.epfd);
  }

  let read_fd, write_fd = fd_dispatch_test::make_pipe(t);
  defer linux::close_fd(read_fd);

  var one_byte: u8[1] = [1];
  t.assert_eq(1, linux::send_msg(bad_peer.peer_fd, one_byte, [write_fd]));
  linux::close_fd(write_fd);

  var events: linux::PollEvent[32] = [linux::PollEvent {
    tag: 0,
    events: 0
  }; 32];

  t.assert_true(runtime::step(srv, rx, tx, state, rt, events, core::drain_requests));
  t.assert_false(srv.clients[bad_peer.slot].active);
  t.assert_true(fd_dispatch_test::is_pipe_eof(read_fd));

  // healthy peer continues cleanly under the default FD-rejection policy
  let sync_id, sent = socket_peer::send_sync(healthy);
  t.assert_true(sent);
  t.assert_true(runtime::step(srv, rx, tx, state, rt, events, core::drain_requests));
  t.assert_true(socket_peer::drain(healthy) > 0);
  t.assert_eq(sync_id, healthy.done_ids[0]);
  t.assert_eq(1, srv.live_clients);
}
