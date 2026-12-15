// Live socketpair and epoll tests for FD-gated Wayland dispatch using generated wl_shm.create_pool.
namespace fd_dispatch_test;

import binary;
import slice_pool;

import goosetest;
import native.linux;
import src.core.dispatch;
import src.core.state;
import src.io.fd_queue;
import src.proto.wayland;
import src.runtime.event_loop;
import src.runtime.scheduler;
import src.wire.client;
import src.wire.codec;
import src.wire.objects;
import src.wire.server;
import tests.common.proto.wayland_client;
import tests.common.socket_peer;

const TEST_SHM_ID: u32 = 900;

// Records decoded `wl_shm.create_pool` requests and bound version state for socketpair tests.
root struct ShmRecorder {
  shm_version: u32 = 1,
  client_slot: i32 = -1,
  pool_ids: u32[>..] = [],
  pool_sizes: i32[>..] = [],
}

// Creates a nonblocking close-on-exec pipe pair for FD ownership verification.
//
// **Parameters**
//
// - `t` — Test context for assertions.
//
// **Returns**
//
// Read and write descriptors for the new pipe.
fn make_pipe(t: goosetest::Test&) -> i32, i32 {
  var ends: i32[2] = [-1; 2];
  t.assert_eq(0, linux::pipe2(ends[0], linux::SOCK_NONBLOCK | linux::SOCK_CLOEXEC));
  return ends[0], ends[1];
}

// Reports whether reading from `read_fd` returns `0` (all write ends closed).
//
// **Parameters**
//
// - `read_fd` — Nonblocking pipe read descriptor.
//
// **Returns**
//
// `true` when the pipe has reached EOF.
fn is_pipe_eof(read_fd: i32) -> bool {
  var byte_buf: u8[1] = [0; 1];
  return linux::read(read_fd, byte_buf[0], 1) == 0;
}

// Initializes an epoll-backed `wire::Server` with the requested client FD policy.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Server to initialize with a fresh epoll descriptor.
// - `allow_fds` — Whether incoming `SCM_RIGHTS` descriptors are accepted.
fn init_test_server(t: goosetest::Test&, srv: wire::Server&, allow_fds: bool) {
  srv.epfd = linux::epoll_create();
  t.assert_true(srv.epfd >= 0);
  srv.running = true;
  srv.allow_client_fds = allow_fds;
}

// Dispatches a `wl_shm` test object using generated `wl::shm_request_spec` and `wl::decode_shm_create_pool`,
// falling back to `core::dispatch_request` for all other objects.
//
// **Parameters**
//
// - `srv` — Wire server owning client receive FD queues and error delivery.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `rec` — Test SHM recorder carrying `client_slot` and `shm_version`.
// - `hdr` — Decoded Wayland message header.
// - `payload` — Zero-copy request payload bytes.
//
// **Returns**
//
// `wire::FrameDispatch.NeedFds` if bytes are valid but the FD has not arrived, or `Consumed`.
fn dispatch_with_shm(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: core::State&,
  rec: ShmRecorder&,
  hdr: wire::Header,
  payload: const u8[:],
) -> wire::FrameDispatch {
  if hdr.object_id != TEST_SHM_ID {
    return core::dispatch_request(srv, tx, state, rec.client_slot, hdr, payload);
  }

  // validate bound version and signature before touching bytes or FDs
  let spec = wl::shm_request_spec(hdr.opcode, rec.shm_version);
  guard spec.valid else {
    wire::post_error(
      srv,
      tx,
      rec.client_slot,
      hdr.object_id,
      wl::DISPLAY_ERROR_INVALID_METHOD,
      "unknown opcode for interface",
    );
    return wire::FrameDispatch.Consumed;
  }

  var reader = binary::reader(payload);
  let req, status = wl::decode_shm_create_pool(reader, srv.clients[rec.client_slot].recv_fds);
  match status {
    NeedFds => wire::FrameDispatch.NeedFds,
    BadPayload => {
      wire::post_error(
        srv,
        tx,
        rec.client_slot,
        hdr.object_id,
        wl::DISPLAY_ERROR_INVALID_METHOD,
        "malformed request payload",
      );
      wire::FrameDispatch.Consumed
    },
    Ok => {
      // stamp the pool ID into the received pipe write-end and close it immediately
      var tag: u8[1] = [req.id as! u8];
      let _ = linux::write_fd(req.fd, tag);
      linux::close_fd(req.fd);
      rec.pool_ids.push(req.id);
      rec.pool_sizes.push(req.size);
      wire::FrameDispatch.Consumed
    },
  }
}

// Executes one `runtime::step` using `wire::drain_frames` and `dispatch_with_shm`.
//
// **Parameters**
//
// - `srv` — Wire server.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol state.
// - `rt` — Runtime scheduler.
// - `rec` — Test SHM recorder.
//
// **Returns**
//
// `true` if `runtime::step` succeeded.
fn step_shm(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  rt: runtime::Loop&,
  rec: ShmRecorder&,
) -> bool {
  var events: linux::PollEvent[32] = [linux::PollEvent {
    tag: 0,
    events: 0
  }; 32];

  return runtime::step(srv, rx, tx, state, rt, events) {
    wire_srv,
    wire_rx,
    wire_tx,
    proto_state,
    slot =>
      let drained = wire::drain_frames(wire_srv, wire_rx, wire_tx, slot, core::MAX_REQUESTS_PER_DRAIN) {
        frame_srv, frame_tx, frame_slot, hdr, payload =>
          rec.client_slot = frame_slot;
        dispatch_with_shm(frame_srv, frame_tx, proto_state, rec, hdr, payload)
    };

    drained == wire::DrainResult.MoreBuffered
  };
}

// Appends raw `wl_shm.create_pool` frame bytes without attaching an FD.
//
// **Parameters**
//
// - `out` — Destination byte buffer.
// - `pool_id` — Pool object ID argument.
// - `pool_size` — Pool byte size argument.
//
// **Returns**
//
// `true` if the frame finalized cleanly.
fn append_create_pool_bytes(out: u8[>..]&, pool_id: u32, pool_size: i32) -> bool {
  let start = wire::begin_msg(out, TEST_SHM_ID, wl::SHM_REQ_CREATE_POOL);
  binary::write_u32le(out, pool_id);
  binary::write_i32le(out, pool_size);
  return wire::finish_msg(out, start);
}

// Asserts that `read_fd` yields the expected single-byte pool tag followed immediately by EOF.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `read_fd` — Pipe read end paired with a sent pool FD.
// - `expected` — Expected pool ID tag byte.
fn assert_pipe_tag_and_eof(t: goosetest::Test&, read_fd: i32, expected: u8) {
  var tag: u8[1] = [0; 1];
  t.assert_eq(1, linux::read(read_fd, tag[0], 1));
  t.assert_eq(expected, tag[0]);
  t.assert_true(is_pipe_eof(read_fd));
}

fn test_split_frames_and_early_rights_fifo(t: goosetest::Test&) {
  var srv = wire::Server {};
  init_test_server(t, srv, true);
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var rt = runtime::Loop {};
  var rec = ShmRecorder {};
  var peer = socket_peer::Peer {};
  t.assert_true(socket_peer::attach(srv, peer));
  defer {
    socket_peer::close_fd(peer);
    core::disconnect_client(srv, rx, tx, state, peer.slot);
    linux::close_fd(srv.epfd);
  }

  let read_a, write_a = make_pipe(t);
  let read_b, write_b = make_pipe(t);
  defer linux::close_fd(read_a);
  defer linux::close_fd(read_b);

  let sync_id = socket_peer::alloc_id(peer);
  var stream: u8[>..] = [];
  var staged_fds = io::FdQueue {};
  defer io::close_fd_queue(staged_fds);

  t.assert_true(wl_req::req_display_sync(stream, wire::DISPLAY_ID, sync_id));
  t.assert_true(wl_req::req_shm_create_pool(stream, staged_fds, TEST_SHM_ID, 41, write_a, 4096));
  t.assert_true(wl_req::req_shm_create_pool(stream, staged_fds, TEST_SHM_ID, 42, write_b, 8192));

  let fd_a, ok_a = io::pop_fd(staged_fds);
  let fd_b, ok_b = io::pop_fd(staged_fds);
  t.assert_true(ok_a && ok_b);

  // deliver sync + first 4 header bytes of pool 41 carrying both FDs early
  t.assert_eq(16, linux::send_msg(peer.peer_fd, stream[..16], [fd_a, fd_b]));
  linux::close_fd(fd_a);
  linux::close_fd(fd_b);

  t.assert_true(step_shm(srv, rx, tx, state, rt, rec));
  t.assert_true(socket_peer::drain(peer) > 0);
  t.assert_eq(sync_id, peer.done_ids[0]);
  t.assert_eq(0, rec.pool_ids.len);
  t.assert_eq(2, io::fd_count(srv.clients[peer.slot].recv_fds));

  // split header and payload across two writes, then deliver the rest of pool 41 and pool 42
  t.assert_true(linux::socket_write(peer.peer_fd, stream[16..24]));
  t.assert_true(step_shm(srv, rx, tx, state, rt, rec));
  t.assert_eq(0, rec.pool_ids.len);

  t.assert_true(linux::socket_write(peer.peer_fd, stream[24..44]));
  t.assert_true(step_shm(srv, rx, tx, state, rt, rec));

  t.assert_eq(2, rec.pool_ids.len);
  t.assert_eq(41, rec.pool_ids[0]);
  t.assert_eq(42, rec.pool_ids[1]);
  t.assert_eq(4096, rec.pool_sizes[0]);
  t.assert_eq(8192, rec.pool_sizes[1]);
  t.assert_eq(0, io::fd_count(srv.clients[peer.slot].recv_fds));
  assert_pipe_tag_and_eof(t, read_a, 41);
  assert_pipe_tag_and_eof(t, read_b, 42);
}

fn test_missing_rights_no_spin_and_late_rights(t: goosetest::Test&) {
  var srv = wire::Server {};
  init_test_server(t, srv, true);
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var rt = runtime::Loop {};
  var rec = ShmRecorder {};
  var peer = socket_peer::Peer {};
  t.assert_true(socket_peer::attach(srv, peer));
  defer {
    socket_peer::close_fd(peer);
    core::disconnect_client(srv, rx, tx, state, peer.slot);
    linux::close_fd(srv.epfd);
  }

  let read_fd, write_fd = make_pipe(t);
  defer linux::close_fd(read_fd);

  // send complete create_pool bytes (no FD yet) followed immediately by a zero-FD sync
  let first_sync = socket_peer::alloc_id(peer);
  var batch: u8[>..] = [];
  t.assert_true(append_create_pool_bytes(batch, 43, 16384));
  t.assert_true(wl_req::req_display_sync(batch, wire::DISPLAY_ID, first_sync));
  t.assert_true(linux::socket_write(peer.peer_fd, batch));

  // missing rights must neither spin nor dispatch first_sync ahead of suspended pool 43
  t.assert_true(step_shm(srv, rx, tx, state, rt, rec));
  t.assert_eq(0, rec.pool_ids.len);
  t.assert_eq(0, socket_peer::drain(peer));
  t.assert_eq(28, io::pending_bytes(srv.clients[peer.slot].recv));
  t.assert_eq(0, srv.buffered_mask);
  t.assert_eq(-1, runtime::poll_timeout_ms(srv, state, rt));
  t.assert_eq(0, rt.stats.idle_wakeups);

  // deliver write_fd late on a trailing sync; pool 43, first_sync and second_sync dispatch in FIFO order
  let second_sync = socket_peer::alloc_id(peer);
  var late: u8[>..] = [];
  t.assert_true(wl_req::req_display_sync(late, wire::DISPLAY_ID, second_sync));
  t.assert_eq(12, linux::send_msg(peer.peer_fd, late, [write_fd]));
  linux::close_fd(write_fd);

  t.assert_true(step_shm(srv, rx, tx, state, rt, rec));
  t.assert_eq(1, rec.pool_ids.len);
  t.assert_eq(43, rec.pool_ids[0]);
  t.assert_eq(16384, rec.pool_sizes[0]);
  t.assert_eq(0, io::pending_bytes(srv.clients[peer.slot].recv));

  t.assert_true(socket_peer::drain(peer) > 0);
  t.assert_eq(2, peer.done_ids.len);
  t.assert_eq(first_sync, peer.done_ids[0]);
  t.assert_eq(second_sync, peer.done_ids[1]);
  assert_pipe_tag_and_eof(t, read_fd, 43);
}

fn test_malformed_payload_preserves_fds(t: goosetest::Test&) {
  var srv = wire::Server {};
  init_test_server(t, srv, true);
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var rt = runtime::Loop {};
  var rec = ShmRecorder {};
  var healthy = socket_peer::Peer {};
  t.assert_true(socket_peer::attach(srv, healthy));
  defer {
    socket_peer::close_fd(healthy);
    core::disconnect_client(srv, rx, tx, state, healthy.slot);
    linux::close_fd(srv.epfd);
  }

  // malformed truncated payload (12 B) with 0 FDs fails immediately instead of waiting for FDs
  var bad_short = socket_peer::Peer {};
  t.assert_true(socket_peer::attach(srv, bad_short));

  var short_msg: u8[>..] = [];
  let short_start = wire::begin_msg(short_msg, TEST_SHM_ID, wl::SHM_REQ_CREATE_POOL);
  binary::write_u32le(short_msg, 50);
  t.assert_true(wire::finish_msg(short_msg, short_start));
  t.assert_true(linux::socket_write(bad_short.peer_fd, short_msg));

  t.assert_true(step_shm(srv, rx, tx, state, rt, rec));
  t.assert_true(socket_peer::drain(bad_short) > 0);
  t.assert_true(bad_short.has_error);
  socket_peer::close_fd(bad_short);

  // malformed trailing payload (20 B) with 1 FD rejects without dispatching and closes the FD
  var bad_trail = socket_peer::Peer {};
  t.assert_true(socket_peer::attach(srv, bad_trail));
  let read_fd, write_fd = make_pipe(t);
  defer linux::close_fd(read_fd);

  var trail_msg: u8[>..] = [];
  let trail_start = wire::begin_msg(trail_msg, TEST_SHM_ID, wl::SHM_REQ_CREATE_POOL);
  binary::write_u32le(trail_msg, 51);
  binary::write_i32le(trail_msg, 4096);
  binary::write_u32le(trail_msg, 0xCAFEBABE);
  t.assert_true(wire::finish_msg(trail_msg, trail_start));

  t.assert_eq(20, linux::send_msg(bad_trail.peer_fd, trail_msg, [write_fd]));
  linux::close_fd(write_fd);
  t.assert_true(step_shm(srv, rx, tx, state, rt, rec));
  t.assert_true(socket_peer::drain(bad_trail) > 0);
  t.assert_true(bad_trail.has_error);
  t.assert_eq(0, rec.pool_ids.len);
  t.assert_true(is_pipe_eof(read_fd));
  socket_peer::close_fd(bad_trail);

  // healthy peer continues cleanly after both failing peers
  let sync_id, sent = socket_peer::send_sync(healthy);
  t.assert_true(sent);
  t.assert_true(step_shm(srv, rx, tx, state, rt, rec));
  t.assert_true(socket_peer::drain(healthy) > 0);
  t.assert_eq(sync_id, healthy.done_ids[0]);
}

fn test_bound_version_mismatch_preserves_fds(t: goosetest::Test&) {
  var srv = wire::Server {};
  init_test_server(t, srv, true);
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var rt = runtime::Loop {};
  var rec = ShmRecorder {
    shm_version: 0,
    ..
  };

  var bad_ver = socket_peer::Peer {};
  var healthy = socket_peer::Peer {};
  t.assert_true(socket_peer::attach(srv, bad_ver));
  t.assert_true(socket_peer::attach(srv, healthy));
  defer {
    socket_peer::close_fd(bad_ver);
    socket_peer::close_fd(healthy);
    core::disconnect_client(srv, rx, tx, state, bad_ver.slot);
    core::disconnect_client(srv, rx, tx, state, healthy.slot);
    linux::close_fd(srv.epfd);
  }

  let read_fd, write_fd = make_pipe(t);
  defer linux::close_fd(read_fd);

  var msg: u8[>..] = [];
  t.assert_true(append_create_pool_bytes(msg, 52, 4096));
  t.assert_eq(16, linux::send_msg(bad_ver.peer_fd, msg, [write_fd]));
  linux::close_fd(write_fd);

  // bound version 0 rejects create_pool before decoding and closes the queued FD on disconnect
  t.assert_true(step_shm(srv, rx, tx, state, rt, rec));
  t.assert_true(socket_peer::drain(bad_ver) > 0);
  t.assert_true(bad_ver.has_error);
  t.assert_eq(0, rec.pool_ids.len);
  t.assert_false(srv.clients[bad_ver.slot].active);
  t.assert_true(is_pipe_eof(read_fd));

  // healthy peer remains unaffected
  let sync_id, sent = socket_peer::send_sync(healthy);
  t.assert_true(sent);
  t.assert_true(step_shm(srv, rx, tx, state, rt, rec));
  t.assert_true(socket_peer::drain(healthy) > 0);
  t.assert_eq(sync_id, healthy.done_ids[0]);
}
