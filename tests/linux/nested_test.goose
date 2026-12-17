// Snapshot isolation and callback authority across delayed output acknowledgements.
namespace nested_test;

import slice_pool;

import goosetest;
import native.linux;
import src.core.dispatch;
import src.core.state;
import src.geom.geom;
import src.runtime.handoff;
import src.scene.latch;
import src.wire.server;
import tests.common.harness.harness;
import tests.common.live.peer;
import tests.common.os_fd;
import tests.common.proto.wayland_client;

fn test_pending_scene_survives_slot_reuse(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  defer live::teardown_server(srv, rx, tx, state);

  let link_fd, worker_fd = os_fd::make_socketpair(t);
  defer linux::close_fd(link_fd);
  defer linux::close_fd(worker_fd);

  var link = runtime::Handoff {};
  link.control = link_fd;
  link.repaint.restricted = true;
  t.assert_true(qput(scene::Limits {
    width: 2,
    height: 2
  }));
  t.assert_true(linux::socket_write(worker_fd, [1 as u8]));
  t.assert_true(runtime::receive_parent(srv, tx, state, link));

  var first = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, first);
  let ids = harness::map_toplevel(t, srv, rx, tx, state, first);
  wl_req::req_surface_damage(first.req, ids.wl_id, 0, 0, 1, 1);
  wl_req::req_surface_commit(first.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, first));
  t.assert_true(runtime::send_scene(srv, tx, state, link));
  t.assert_false(link.ready);
  core::disconnect_client(srv, rx, tx, state, first.slot);
  t.assert_eq(0, state.live_shm_images);

  var next = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, next);
  let replacement = harness::map_toplevel(t, srv, rx, tx, state, next);
  let _ = harness::commit_frame(next, replacement.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, next));
  t.assert_true(runtime::send_scene(srv, tx, state, link));

  var signal: u8[2] = [0; 2];
  t.assert_eq(1, linux::socket_read(worker_fd, signal));
  var old, found = qpoll<scene::Update>();
  t.assert_true(found);
  defer geom::clear_region(old.damage);
  t.assert_eq(16, old.bytes.len);
  t.assert_true(geom::region_contains(old.damage, 0, 0));
  t.assert_eq(3, old.snapshot.commit);

  t.assert_true(linux::socket_write(worker_fd, [1 as u8]));
  t.assert_true(runtime::receive_parent(srv, tx, state, link));
  t.assert_false(core::has_repaint_batches(srv, state, link.repaint));
  t.assert_eq(0, core::deliver_repaint_batches(srv, tx, state, 10, link.repaint));

  t.assert_true(runtime::send_scene(srv, tx, state, link));
  let current, queued = qpoll<scene::Update>();
  t.assert_true(queued);
  t.assert_eq(old.snapshot.surface.slot, current.snapshot.surface.slot);
  t.assert_ne(old.snapshot.surface.gen, current.snapshot.surface.gen);
  t.assert_eq(old.snapshot.commit, current.snapshot.commit);
  t.assert_true(linux::socket_write(worker_fd, [1 as u8]));
  t.assert_true(runtime::receive_parent(srv, tx, state, link));
  t.assert_eq(1, core::deliver_repaint_batches(srv, tx, state, 20, link.repaint));
}

fn test_oversize_scene_rejects_only_its_client(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  defer live::teardown_server(srv, rx, tx, state);

  var link = runtime::Handoff {};
  link.ready = true;
  link.limits = scene::Limits {
    width: 1,
    height: 2
  };

  var owner = harness::Session {};
  var peer = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, owner);
  harness::open_session(t, srv, rx, tx, state, peer);
  let _ = harness::map_toplevel(t, srv, rx, tx, state, owner);

  t.assert_true(runtime::send_scene(srv, tx, state, link));
  t.assert_true(srv.clients[owner.slot].closing);
  t.assert_false(srv.clients[peer.slot].closing);
  t.assert_true(link.ready);
  t.assert_false(core::is_set(link.last.surface));
  t.assert_false(core::is_set(core::select_surface(srv, state, link.last.surface)));

  core::disconnect_client(srv, rx, tx, state, owner.slot);
  t.assert_eq(0, state.live_shm_images);
  t.assert_eq(0, state.shm.total_copy_bytes);
}

// Grants one worker credit on `worker_fd`, triggers `send_scene`, and drains the worker wake byte.
fn grant_and_send_scene(
  t: goosetest::Test&,
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: core::State&,
  link: runtime::Handoff&,
  worker_fd: i32,
) {
  t.assert_true(linux::socket_write(worker_fd, [1 as u8]));
  t.assert_true(runtime::receive_parent(srv, tx, state, link));
  t.assert_true(runtime::send_scene(srv, tx, state, link));
  var sig: u8[2] = [0; 2];
  t.assert_eq(1, linux::socket_read(worker_fd, sig));
}

fn test_nested_backpressure_coalesce_unmap(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  defer live::teardown_server(srv, rx, tx, state);

  let link_fd, worker_fd = os_fd::make_socketpair(t);
  defer linux::close_fd(link_fd);
  defer linux::close_fd(worker_fd);

  var link = runtime::Handoff {};
  link.control = link_fd;
  link.limits = scene::Limits {
    width: 2,
    height: 2
  };
  link.ready = false;

  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  let ids = harness::map_toplevel(t, srv, rx, tx, state, s);
  let buf_id = s.released_buffers[0];

  // two commits arrive while worker has no credit -> send_scene holds until credit returns
  wl_req::req_surface_attach(s.req, ids.wl_id, buf_id, 0, 0);
  wl_req::req_surface_damage(s.req, ids.wl_id, 0, 0, 1, 1);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_true(runtime::send_scene(srv, tx, state, link));
  let _, none_yet = qpoll<scene::Update>();
  t.assert_false(none_yet);

  wl_req::req_surface_attach(s.req, ids.wl_id, buf_id, 0, 0);
  wl_req::req_surface_damage(s.req, ids.wl_id, 1, 1, 1, 1);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  // returning credit latches the latest commit (commit 4) and notifies the worker
  grant_and_send_scene(t, srv, tx, state, link, worker_fd);
  var upd, has_upd = qpoll<scene::Update>();
  t.assert_true(has_upd);
  defer geom::clear_region(upd.damage);
  t.assert_eq(4, upd.snapshot.commit);
  t.assert_eq(16, upd.bytes.len);

  // unmapping the toplevel publishes an empty cleared scene once credit returns
  wl_req::req_surface_attach(s.req, ids.wl_id, 0, 0, 0);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(0, state.live_shm_images);

  grant_and_send_scene(t, srv, tx, state, link, worker_fd);
  var cleared, has_clear = qpoll<scene::Update>();
  t.assert_true(has_clear);
  defer geom::clear_region(cleared.damage);
  t.assert_false(core::is_set(cleared.snapshot.image));
  t.assert_eq(0, cleared.bytes.len);
}
