// Live socketpair and epoll tests for FD-gated Wayland dispatch using generated wl_shm.create_pool.
namespace fd_dispatch_test;

import binary;
import slice_pool;

import goosetest;
import native.linux;
import src.io.fd_queue;
import src.platform.os;
import src.proto.wayland;
import src.reactor.event_loop;
import src.reactor.scheduler;
import src.server.client;
import src.server.lifecycle;
import src.server.objects;
import src.wayland.dispatch;
import src.wayland.state;
import src.wire.codec;
import tests.common.live.peer;
import tests.common.os_fd;
import tests.common.proto.wayland_client;

const TEST_SHM_ID: u32 = 900;

// Records decoded `wl_shm.create_pool` requests and bound version state for socketpair tests.
root struct ShmRecorder {
  shm_version: u32 = 1,
  client_slot: i32 = -1,
  pool_ids: u32[>..] = [],
  pool_sizes: i32[>..] = [],
}

// Dispatches a `wl_shm` test object using generated `wl::shm_request_spec` and `wl::decode_shm_create_pool`,
// falling back to `wayland::dispatch_request` for all other objects.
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
// `server::FrameDispatch.NeedFds` if bytes are valid but the FD has not arrived, or `Consumed`.
fn dispatch_with_shm(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rec: ShmRecorder&,
  hdr: wire::Header,
  payload: const u8[:],
) -> server::FrameDispatch {
  if hdr.object_id != TEST_SHM_ID {
    return wayland::dispatch_request(srv, tx, state, rec.client_slot, hdr, payload);
  }

  // validate bound version and signature before touching bytes or FDs
  let spec = wl::shm_request_spec(hdr.opcode, rec.shm_version);
  guard spec.valid else {
    srv.post_error(
      tx,
      rec.client_slot,
      hdr.object_id,
      wl::DISPLAY_ERROR_INVALID_METHOD,
      "unknown opcode for interface",
    );
    return server::FrameDispatch.Consumed;
  }

  var reader = binary::reader(payload);
  let req, status = wl::decode_shm_create_pool(reader, srv.clients[rec.client_slot].recv_fds);
  match status {
    NeedFds => { server::FrameDispatch.NeedFds },
    BadPayload => {
      srv.post_error(
        tx,
        rec.client_slot,
        hdr.object_id,
        wl::DISPLAY_ERROR_INVALID_METHOD,
        "malformed request payload",
      );
      server::FrameDispatch.Consumed
    },
    Ok => {
      // stamp the pool ID into the received pipe write-end and close it immediately
      var tag: u8[1] = [req.id as! u8];
      let _ = platform::write_fd(req.fd, tag);
      platform::close_fd(req.fd);
      rec.pool_ids.push(req.id);
      rec.pool_sizes.push(req.size);
      server::FrameDispatch.Consumed
    },
  }
}

// Executes one `reactor::step` using `server::drain_frames` and `dispatch_with_shm`.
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
// `true` if `reactor::step` succeeded.
fn step_shm(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: reactor::Loop&,
  rec: ShmRecorder&,
) -> bool {
  return reactor::step(srv, rx, tx, state, rt) {
    wire_srv,
    wire_rx,
    wire_tx,
    proto_state,
    slot,
    _ =>
      let drained = wire_srv.drain_frames(wire_rx, wire_tx, slot, wayland::MAX_REQUESTS_PER_DRAIN) {
        frame_srv, frame_tx, frame_slot, hdr, payload =>
          rec.client_slot = frame_slot;
        frame_srv.dispatch_with_shm(frame_tx, proto_state, rec, hdr, payload)
    };

    drained == server::DrainResult.MoreBuffered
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
  var tag = default<u8[1]>();
  t.assert_eq(1, linux::read(read_fd, tag[0], 1));
  t.assert_eq(expected, tag[0]);
  t.assert_true(os_fd::is_pipe_eof(read_fd));
}

fn test_split_frames_and_early_rights_fifo(t: goosetest::Test&) {
  var srv = server::Server {};
  live::init_server(t, srv, true);
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var rt = reactor::Loop {};
  var rec = ShmRecorder {};
  var peer = live::Peer {};
  t.assert_true(live::attach(srv, peer));
  defer {
    peer.close_fd();
    live::teardown_server(srv, rx, tx, state);
  }

  let read_a, write_a = os_fd::make_pipe(t);
  let read_b, write_b = os_fd::make_pipe(t);
  defer platform::close_fd(read_a);
  defer platform::close_fd(read_b);

  let sync_id = peer.alloc_id();
  var stream: u8[>..] = [];
  var staged_fds = io::FdQueue {};
  defer staged_fds.close_fd_queue();

  t.assert_true(wl_req::req_display_sync(stream, wire::DISPLAY_ID, sync_id));
  t.assert_true(wl_req::req_shm_create_pool(stream, staged_fds, TEST_SHM_ID, 41, write_a, 4096));
  t.assert_true(wl_req::req_shm_create_pool(stream, staged_fds, TEST_SHM_ID, 42, write_b, 8192));

  let fd_a, ok_a = staged_fds.pop_fd();
  let fd_b, ok_b = staged_fds.pop_fd();
  t.assert_true(ok_a && ok_b);

  // deliver sync + first 4 header bytes of pool 41 carrying both FDs early
  t.assert_eq(16, platform::send_msg(peer.peer_fd, stream[..16], [fd_a, fd_b]));
  platform::close_fd(fd_a);
  platform::close_fd(fd_b);

  t.assert_true(srv.step_shm(rx, tx, state, rt, rec));
  t.assert_true(peer.drain() > 0);
  t.assert_eq(sync_id, peer.done_ids[0]);
  t.assert_eq(0, rec.pool_ids.len);
  t.assert_eq(2, srv.clients[peer.slot].recv_fds.fd_count());

  // split header and payload across two writes, then deliver the rest of pool 41 and pool 42
  t.assert_true(platform::socket_write(peer.peer_fd, stream[16..24]));
  t.assert_true(srv.step_shm(rx, tx, state, rt, rec));
  t.assert_eq(0, rec.pool_ids.len);

  t.assert_true(platform::socket_write(peer.peer_fd, stream[24..44]));
  t.assert_true(srv.step_shm(rx, tx, state, rt, rec));

  t.assert_eq(2, rec.pool_ids.len);
  t.assert_eq(41, rec.pool_ids[0]);
  t.assert_eq(42, rec.pool_ids[1]);
  t.assert_eq(4096, rec.pool_sizes[0]);
  t.assert_eq(8192, rec.pool_sizes[1]);
  t.assert_eq(0, srv.clients[peer.slot].recv_fds.fd_count());
  assert_pipe_tag_and_eof(t, read_a, 41);
  assert_pipe_tag_and_eof(t, read_b, 42);
}

fn test_missing_rights_no_spin_and_late_rights(t: goosetest::Test&) {
  var srv = server::Server {};
  live::init_server(t, srv, true);
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var rt = reactor::Loop {};
  var rec = ShmRecorder {};
  var peer = live::Peer {};
  t.assert_true(live::attach(srv, peer));
  defer {
    peer.close_fd();
    live::teardown_server(srv, rx, tx, state);
  }

  let read_fd, write_fd = os_fd::make_pipe(t);
  defer platform::close_fd(read_fd);

  // send complete create_pool bytes (no FD yet) followed immediately by a zero-FD sync
  let first_sync = peer.alloc_id();
  var batch: u8[>..] = [];
  t.assert_true(append_create_pool_bytes(batch, 43, 16384));
  t.assert_true(wl_req::req_display_sync(batch, wire::DISPLAY_ID, first_sync));
  t.assert_true(platform::socket_write(peer.peer_fd, batch));

  // missing rights must neither spin nor dispatch first_sync ahead of suspended pool 43
  t.assert_true(srv.step_shm(rx, tx, state, rt, rec));
  t.assert_eq(0, rec.pool_ids.len);
  t.assert_eq(0, peer.drain());
  t.assert_eq(28, srv.clients[peer.slot].recv.pending_bytes());
  t.assert_eq(0, srv.buffered_mask);
  t.assert_eq(-1, reactor::poll_timeout_ms(srv, state, rt));
  t.assert_eq(0, rt.stats.idle_wakeups);

  // deliver write_fd late on a trailing sync; pool 43, first_sync and second_sync dispatch in FIFO order
  let second_sync = peer.alloc_id();
  var late: u8[>..] = [];
  t.assert_true(wl_req::req_display_sync(late, wire::DISPLAY_ID, second_sync));
  t.assert_eq(12, platform::send_msg(peer.peer_fd, late, [write_fd]));
  platform::close_fd(write_fd);

  t.assert_true(srv.step_shm(rx, tx, state, rt, rec));
  t.assert_eq(1, rec.pool_ids.len);
  t.assert_eq(43, rec.pool_ids[0]);
  t.assert_eq(16384, rec.pool_sizes[0]);
  t.assert_eq(0, srv.clients[peer.slot].recv.pending_bytes());

  t.assert_true(peer.drain() > 0);
  t.assert_eq(2, peer.done_ids.len);
  t.assert_eq(first_sync, peer.done_ids[0]);
  t.assert_eq(second_sync, peer.done_ids[1]);
  assert_pipe_tag_and_eof(t, read_fd, 43);
}

fn test_malformed_payload_preserves_fds(t: goosetest::Test&) {
  var srv = server::Server {};
  live::init_server(t, srv, true);
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var rt = reactor::Loop {};
  var rec = ShmRecorder {};
  var healthy = live::Peer {};
  t.assert_true(live::attach(srv, healthy));
  defer {
    healthy.close_fd();
    live::teardown_server(srv, rx, tx, state);
  }

  // malformed truncated payload (12 B) with 0 FDs fails immediately instead of waiting for FDs
  var bad_short = live::Peer {};
  t.assert_true(live::attach(srv, bad_short));

  var short_msg: u8[>..] = [];
  let short_start = wire::begin_msg(short_msg, TEST_SHM_ID, wl::SHM_REQ_CREATE_POOL);
  binary::write_u32le(short_msg, 50);
  t.assert_true(wire::finish_msg(short_msg, short_start));
  t.assert_true(platform::socket_write(bad_short.peer_fd, short_msg));

  t.assert_true(srv.step_shm(rx, tx, state, rt, rec));
  t.assert_true(bad_short.drain() > 0);
  t.assert_true(bad_short.has_error);
  bad_short.close_fd();

  // malformed trailing payload (20 B) with 1 FD rejects without dispatching and closes the FD
  var bad_trail = live::Peer {};
  t.assert_true(live::attach(srv, bad_trail));
  let read_fd, write_fd = os_fd::make_pipe(t);
  defer platform::close_fd(read_fd);

  var trail_msg: u8[>..] = [];
  let trail_start = wire::begin_msg(trail_msg, TEST_SHM_ID, wl::SHM_REQ_CREATE_POOL);
  binary::write_u32le(trail_msg, 51);
  binary::write_i32le(trail_msg, 4096);
  binary::write_u32le(trail_msg, 0xCAFEBABE);
  t.assert_true(wire::finish_msg(trail_msg, trail_start));

  t.assert_eq(20, platform::send_msg(bad_trail.peer_fd, trail_msg, [write_fd]));
  platform::close_fd(write_fd);
  t.assert_true(srv.step_shm(rx, tx, state, rt, rec));
  t.assert_true(bad_trail.drain() > 0);
  t.assert_true(bad_trail.has_error);
  t.assert_eq(0, rec.pool_ids.len);
  t.assert_true(os_fd::is_pipe_eof(read_fd));
  bad_trail.close_fd();

  // healthy peer continues cleanly after both failing peers
  let sync_id, sent = healthy.send_sync();
  t.assert_true(sent);
  t.assert_true(srv.step_shm(rx, tx, state, rt, rec));
  t.assert_true(healthy.drain() > 0);
  live::assert_sync_done(t, healthy, sync_id);
}

fn test_bound_version_mismatch_preserves_fds(t: goosetest::Test&) {
  var srv = server::Server {};
  live::init_server(t, srv, true);
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var rt = reactor::Loop {};
  var rec = ShmRecorder { shm_version: 0, .. };

  var bad_ver = live::Peer {};
  var healthy = live::Peer {};
  t.assert_true(live::attach(srv, bad_ver));
  t.assert_true(live::attach(srv, healthy));
  defer {
    bad_ver.close_fd();
    healthy.close_fd();
    live::teardown_server(srv, rx, tx, state);
  }

  let read_fd, write_fd = os_fd::make_pipe(t);
  defer platform::close_fd(read_fd);

  var msg: u8[>..] = [];
  t.assert_true(append_create_pool_bytes(msg, 52, 4096));
  t.assert_eq(16, platform::send_msg(bad_ver.peer_fd, msg, [write_fd]));
  platform::close_fd(write_fd);

  // bound version 0 rejects create_pool before decoding and closes the queued FD on disconnect
  t.assert_true(srv.step_shm(rx, tx, state, rt, rec));
  t.assert_true(bad_ver.drain() > 0);
  t.assert_true(bad_ver.has_error);
  t.assert_eq(0, rec.pool_ids.len);
  t.assert_false(srv.clients[bad_ver.slot].active);
  t.assert_true(os_fd::is_pipe_eof(read_fd));

  // healthy peer remains unaffected
  let sync_id, sent = healthy.send_sync();
  t.assert_true(sent);
  t.assert_true(srv.step_shm(rx, tx, state, rt, rec));
  t.assert_true(healthy.drain() > 0);
  live::assert_sync_done(t, healthy, sync_id);
}
