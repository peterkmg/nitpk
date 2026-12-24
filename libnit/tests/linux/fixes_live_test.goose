// Live Unix socketpair and epoll integration tests for wl_fixes v1-v2.
namespace fixes_live_test;

import slice_pool;

import goosetest;
import native.linux;
import src.platform.os;
import src.proto.wayland;
import src.server.lifecycle;
import src.server.objects;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.live.peer;
import tests.common.live.server;
import tests.common.proto.wayland_client;

// Attaches `peer` and writes `get_registry`, `wl_fixes` bind at `version`, and `sync`.
fn attach_fixes_peer(t: goosetest::Test&, srv: server::Server&, peer: live::Peer&, version: u32) -> u32, u32 {
  t.assert_true(live::attach(srv, peer));
  peer.registry_id = peer.alloc_id();
  let fixes = peer.alloc_id();
  let sync_cb = peer.alloc_id();

  var req: u8[>..] = [];
  wl_req::req_display_get_registry(req, wire::DISPLAY_ID, peer.registry_id);
  wl_req::req_registry_bind(req, peer.registry_id, wayland::GLOBAL_FIXES, wl::FIXES_INTERFACE, version, fixes);
  wl_req::req_display_sync(req, wire::DISPLAY_ID, sync_cb);
  t.assert_true(platform::socket_write(peer.peer_fd, req));

  return fixes, sync_cb;
}

// Drains a live peer, verifies `sync_cb` completed without error, and clears decoded events.
fn finish_sync(t: goosetest::Test&, peer: live::Peer&, sync_cb: u32) {
  let _ = peer.drain();
  t.assert_false(peer.has_error);
  live::assert_sync_done(t, peer, sync_cb);
  peer.clear_events();
}

fn test_live_fixes_v1_destroy_registry(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  live::init_server(t, srv, false);
  defer live::teardown_server(srv, rx, tx, state);

  var peer_a = live::Peer {};
  var peer_b = live::Peer {};
  defer peer_a.close_fd();
  defer peer_b.close_fd();

  let fixes_a, sync_a = attach_fixes_peer(t, srv, peer_a, 1);
  let _, sync_b = attach_fixes_peer(t, srv, peer_b, 1);
  live::pump(t, srv, rx, tx, state);
  finish_sync(t, peer_a, sync_a);
  finish_sync(t, peer_b, sync_b);

  // peer A destroys its registry and verifies delete_id arrives over the socket
  let destroyed_reg = peer_a.registry_id;
  var req: u8[>..] = [];
  wl_req::req_fixes_destroy_registry(req, fixes_a, destroyed_reg);
  let sync1 = peer_a.alloc_id();
  wl_req::req_display_sync(req, wire::DISPLAY_ID, sync1);
  t.assert_true(platform::socket_write(peer_a.peer_fd, req));

  live::pump(t, srv, rx, tx, state);
  let _ = peer_a.drain();
  t.assert_false(peer_a.has_error);
  t.assert_eq(2, peer_a.deleted_ids.len);
  t.assert_eq(destroyed_reg, peer_a.deleted_ids[0]);
  peer_a.clear_events();

  // dynamic output add/remove reaches peer B only, never peer A's destroyed registry
  let name = wayland::FIRST_OUTPUT;
  wayland::report_output(srv, tx, state, name, 1280, 720);
  wayland::report_output(srv, tx, state, name, 0, 0);
  live::pump(t, srv, rx, tx, state);

  let _ = peer_a.drain();
  t.assert_eq(0, peer_a.global_names.len);
  t.assert_eq(0, peer_a.removed_globals.len);

  let _ = peer_b.drain();
  t.assert_eq(1, peer_b.global_names.len);
  t.assert_eq(name, peer_b.global_names[0]);
  t.assert_eq(1, peer_b.removed_globals.len);
  t.assert_eq(name, peer_b.removed_globals[0]);

  // peer A reuses the deleted registry ID for a new wl_compositor bind and destroys wl_fixes
  let new_reg = peer_a.alloc_id();
  req.clear();
  wl_req::req_display_get_registry(req, wire::DISPLAY_ID, new_reg);
  wl_req::req_registry_bind(req, new_reg, wayland::GLOBAL_COMPOSITOR, wl::COMPOSITOR_INTERFACE, 1, destroyed_reg);
  wl_req::req_fixes_destroy(req, fixes_a);
  t.assert_true(platform::socket_write(peer_a.peer_fd, req));

  live::pump(t, srv, rx, tx, state);
  let _ = peer_a.drain();
  t.assert_false(peer_a.has_error);
  t.assert_eq(1, peer_a.deleted_ids.len);
  t.assert_eq(fixes_a, peer_a.deleted_ids[0]);
}

fn test_live_fixes_v2_ack_and_disconnect(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  live::init_server(t, srv, false);
  defer live::teardown_server(srv, rx, tx, state);

  var peer_a = live::Peer {};
  var peer_b = live::Peer {};
  defer peer_a.close_fd();
  defer peer_b.close_fd();

  let fixes_a, sync_a = attach_fixes_peer(t, srv, peer_a, 2);
  let _, sync_b = attach_fixes_peer(t, srv, peer_b, 2);
  live::pump(t, srv, rx, tx, state);
  finish_sync(t, peer_a, sync_a);
  finish_sync(t, peer_b, sync_b);

  let name = wayland::FIRST_OUTPUT;
  wayland::report_output(srv, tx, state, name, 1920, 1080);
  wayland::report_output(srv, tx, state, name, 0, 0);
  live::pump(t, srv, rx, tx, state);

  let _ = peer_a.drain();
  let _ = peer_b.drain();
  t.assert_eq(1, peer_a.removed_globals.len);
  t.assert_eq(name, peer_a.removed_globals[0]);
  t.assert_eq(1, state.removed_globals.live);
  t.assert_eq(2, state.registry_tombstones.live);
  peer_a.clear_events();

  // late bind before ack succeeds over the live socket, then peer A acknowledges removal
  let inert_out = peer_a.alloc_id();
  let sync1 = peer_a.alloc_id();
  var req: u8[>..] = [];
  wl_req::req_registry_bind(req, peer_a.registry_id, name, wl::OUTPUT_INTERFACE, 2, inert_out);
  wl_req::req_fixes_ack_global_remove(req, fixes_a, peer_a.registry_id, name);
  wl_req::req_display_sync(req, wire::DISPLAY_ID, sync1);
  t.assert_true(platform::socket_write(peer_a.peer_fd, req));

  live::pump(t, srv, rx, tx, state);
  finish_sync(t, peer_a, sync1);
  t.assert_eq(1, state.removed_globals.live);
  t.assert_eq(1, state.registry_tombstones.live);

  // peer B disconnects without acking; epoll teardown retires the remaining tombstone cleanly
  peer_b.close_fd();
  live::pump(t, srv, rx, tx, state);
  t.assert_eq(0, state.removed_globals.live);
  t.assert_eq(0, state.registry_tombstones.live);

  // duplicate ack after retirement delivers wl_fixes.invalid_ack_remove and disconnects peer A cleanly
  req.clear();
  wl_req::req_fixes_ack_global_remove(req, fixes_a, peer_a.registry_id, name);
  t.assert_true(platform::socket_write(peer_a.peer_fd, req));
  live::pump(t, srv, rx, tx, state);
  let _ = peer_a.drain();
  live::assert_error(t, peer_a, fixes_a, wl::FIXES_ERROR_INVALID_ACK_REMOVE);
  t.assert_eq(0, state.object_count());
  t.assert_eq(0, srv.object_count());
  t.assert_eq(0, srv.live_clients);
}
