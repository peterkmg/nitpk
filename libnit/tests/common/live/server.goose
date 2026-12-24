// Shared epoll server lifecycle, event-loop stepping, and assertion helpers for live socket tests.
namespace live;

import src.platform.os;
import tests.common.default_reactor;
import tests.common.default_wayland;

// Initializes an epoll-backed `server::Server` with the requested client FD policy.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Server to initialize with a fresh epoll descriptor.
// - `allow_fds` — Whether incoming `SCM_RIGHTS` descriptors are permitted.
fn init_server<C>(t: C&, srv: server::Server&, allow_fds: bool = false) {
  srv.epfd = platform::poll_create();
  t.assert_true(srv.epfd >= 0);
  srv.running = true;
  srv.allow_client_fds = allow_fds;
}

// Disconnects all active clients on `srv` and closes the server cleanly.
//
// **Parameters**
//
// - `srv` — Wire server to tear down.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol state.
fn teardown_server(srv: server::Server&, rx: slice_pool<u8>&, tx: slice_pool<u8>&, state: wayland::State&) {
  for &client, i in srv.clients {
    if client.active {
      wayland::disconnect_client(srv, rx, tx, state, i as i32);
    }
  }

  srv.close_server();
}

// Executes one `reactor::step` iteration with a reusable stack event array.
//
// **Parameters**
//
// - `srv` — Wire server.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol state.
// - `rt` — Runtime scheduler.
//
// **Returns**
//
// `true` if `reactor::step` succeeded.
fn step(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: reactor::Loop&,
) -> bool {
  return reactor::step(srv, rx, tx, state, rt, wayland::drain_requests);
}

// Drives `step` until `srv.buffered_mask` is cleared or the loop fails.
//
// **Parameters**
//
// - `srv` — Wire server.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol state.
// - `rt` — Runtime scheduler.
//
// **Returns**
//
// `true` if every step succeeded.
fn step_drain(
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: reactor::Loop&,
) -> bool {
  guard srv.step(rx, tx, state, rt) else { return false; }

  while srv.buffered_mask != 0 {
    guard srv.step(rx, tx, state, rt) else { return false; }
  }

  return true;
}

// Runs one `step` and continues while buffered input or deferred flushes remain pending.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Wire server.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol state.
fn pump<C>(
  t: C&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
) {
  var rt = reactor::Loop {};
  for i in 8 {
    t.assert_true(srv.step(rx, tx, state, rt));
    if srv.flush_mask == 0 && srv.buffered_mask == 0 {
      break;
    }

    t.assert_true(i < 7);
  }
}

// Asserts that `peer` received a fatal `wl_display.error` matching `expected_id` and `expected_code`.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `peer` — Socket peer whose decoded event state is checked.
// - `expected_id` — Expected offending object ID.
// - `expected_code` — Expected protocol error code.
fn assert_error<C>(t: C&, peer: Peer&, expected_id: u32, expected_code: u32) {
  t.assert_true(peer.has_error);
  t.assert_eq(expected_id, peer.error_id);
  t.assert_eq(expected_code, peer.error_code);
}

// Asserts that `peer` received a single `wl_callback.done` for `sync_id` without error, then clears events.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `peer` — Socket peer to check and reset.
// - `sync_id` — Expected sync callback object ID.
fn assert_sync_done<C>(t: C&, peer: Peer&, sync_id: u32) {
  t.assert_false(peer.has_error);
  t.assert_eq(1, peer.done_ids.len);
  t.assert_eq(sync_id, peer.done_ids[0]);
  peer.clear_events();
}

// Sends a `wl_display.sync` on `peer`, pumps the server, and verifies the sync completed cleanly.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Running wire server.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol state.
// - `peer` — Live socket peer expected to complete a round-trip.
fn assert_sync<C>(
  t: C&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  peer: Peer&,
) {
  peer.clear_events();
  let sync_id, sent = peer.send_sync();
  t.assert_true(sent);
  pump(t, srv, rx, tx, state);
  let _ = peer.drain();
  assert_sync_done(t, peer, sync_id);
}
