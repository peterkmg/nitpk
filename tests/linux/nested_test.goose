// Snapshot isolation and callback authority across delayed output acknowledgements.
namespace nested_test;

import slice_pool;

import goosetest;
import native.linux;
import src.core.dispatch;
import src.core.state;
import src.render.nested.output;
import src.runtime.nested;
import src.scene.latch;
import src.wire.server;
import tests.common.harness;
import tests.common.proto.wayland_client;
import tests.common.shm;

fn test_pending_scene_survives_slot_reuse(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  defer shm_util::teardown_server(srv, rx, tx, state);

  var pair: i32[2] = [-1; 2];
  let flags = linux::SOCK_STREAM | linux::SOCK_CLOEXEC | linux::SOCK_NONBLOCK;
  t.assert_eq(0, linux::socketpair(linux::AF_UNIX, flags, 0, pair[0]));
  defer linux::close_fd(pair[0]);
  defer linux::close_fd(pair[1]);

  var link = runtime::Handoff {};
  link.control = pair[0];
  link.repaint.restricted = true;
  t.assert_true(qput(nested::Limits {
    width: 2,
    height: 2
  }));
  t.assert_true(linux::socket_write(pair[1], [1 as u8]));
  t.assert_true(runtime::accept_credit(link));

  var first = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, first);
  let ids = shm_util::map_toplevel(t, srv, rx, tx, state, first);
  wl_req::req_surface_damage(first.req, ids.wl_id, 0, 0, 1, 1);
  wl_req::req_surface_commit(first.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, first));
  t.assert_true(runtime::send_scene(srv, tx, state, link));
  t.assert_false(link.ready);
  core::disconnect_client(srv, rx, tx, state, first.slot);
  t.assert_eq(0, state.live_shm_images);

  var next = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, next);
  let replacement = shm_util::map_toplevel(t, srv, rx, tx, state, next);
  let callback = harness::alloc_id(next);
  wl_req::req_surface_frame(next.req, replacement.wl_id, callback);
  wl_req::req_surface_commit(next.req, replacement.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, next));
  t.assert_true(runtime::send_scene(srv, tx, state, link));

  var signal: u8[2] = [0; 2];
  t.assert_eq(1, linux::socket_read(pair[1], signal));
  var old, found = qpoll<scene::Update>();
  t.assert_true(found);
  defer core::clear_region(old.damage);
  t.assert_eq(16, old.bytes.len);
  t.assert_true(core::region_contains(old.damage, 0, 0));
  t.assert_eq(3, old.snapshot.commit);

  t.assert_true(linux::socket_write(pair[1], [1 as u8]));
  t.assert_true(runtime::accept_credit(link));
  t.assert_false(core::has_repaint_batches(srv, state, link.repaint));
  t.assert_eq(0, core::deliver_visible_batches(srv, tx, state, 10, link.repaint));

  t.assert_true(runtime::send_scene(srv, tx, state, link));
  let current, queued = qpoll<scene::Update>();
  t.assert_true(queued);
  t.assert_eq(old.snapshot.surface.slot, current.snapshot.surface.slot);
  t.assert_ne(old.snapshot.surface.gen, current.snapshot.surface.gen);
  t.assert_eq(old.snapshot.commit, current.snapshot.commit);
  t.assert_true(linux::socket_write(pair[1], [1 as u8]));
  t.assert_true(runtime::accept_credit(link));
  t.assert_eq(1, core::deliver_visible_batches(srv, tx, state, 20, link.repaint));
}

fn test_oversize_scene_rejects_only_its_client(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  defer shm_util::teardown_server(srv, rx, tx, state);

  var link = runtime::Handoff {};
  link.ready = true;
  link.limits = nested::Limits {
    width: 1,
    height: 2
  };

  var owner = harness::Session {};
  var peer = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, owner);
  harness::open_session(t, srv, rx, tx, state, peer);
  let _ = shm_util::map_toplevel(t, srv, rx, tx, state, owner);

  t.assert_true(runtime::send_scene(srv, tx, state, link));
  t.assert_true(srv.clients[owner.slot].closing);
  t.assert_false(srv.clients[peer.slot].closing);
  t.assert_true(link.ready);
  t.assert_false(core::is_set(link.last.surface));
  t.assert_false(core::is_set(runtime::select_surface(srv, state, link.last.surface)));

  core::disconnect_client(srv, rx, tx, state, owner.slot);
  t.assert_eq(0, state.live_shm_images);
  t.assert_eq(0, state.shm.total_copy_bytes);
}
