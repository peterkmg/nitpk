// SHM factory destruction and independent child lifetimes.
namespace shm_version_test;

import slice_pool;

import goosetest;
import native.linux;
import src.proto.wayland;
import src.server.lifecycle;
import src.server.objects;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.harness.harness;
import tests.common.os_fd;
import tests.common.proto.wayland_client;

fn test_shm_release_preserves_children(t: goosetest::Test&) {
  t.assert_eq(3, wl::SHM_VERSION);
  for i in 2 {
    let version = (i + 2) as u32;
    var srv = server::Server {};
    srv.allow_client_fds = true;
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var pixels = slice_pool<u8> {};
    var state = wayland::State {};
    state.pixels .= pixels;
    var s = harness::Session {};
    harness::open_session(t, srv, rx, tx, state, s);
    defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

    let shm = s.alloc_id();
    let pool = s.alloc_id();
    s.track(shm, harness::TrackKind.Shm);
    wl_req::req_registry_bind(s.req, s.registry, wayland::GLOBAL_SHM, wl::SHM_INTERFACE, version, shm);
    let fd, _ = os_fd::make_backing_file(t, 64, false);
    t.assert_true(wl_req::req_shm_create_pool(s.req, srv.clients[s.slot].recv_fds, shm, pool, fd, 64));
    let first = s.stage_shm_buffer(pool, wl::SHM_FORMAT_XRGB8888);
    wl_req::req_shm_release(s.req, shm);
    t.assert_true(harness::flush(srv, rx, tx, state, s));
    t.assert_eq(1, s.deleted_ids.len);
    t.assert_eq(shm, s.deleted_ids[0]);
    let child = srv.lookup_object(s.slot, pool);
    if child { t.assert_eq(version, child.version); } else { t.assert_true(false); }

    wl_req::req_registry_bind(s.req, s.registry, wayland::GLOBAL_SHM, wl::SHM_INTERFACE, 1, shm);
    let second = s.stage_shm_buffer(pool, wl::SHM_FORMAT_ARGB8888);
    let id = s.create_surface();
    for buffer in [first, second] {
      wl_req::req_surface_attach(s.req, id, buffer, 0, 0);
      wl_req::req_surface_commit(s.req, id);
      t.assert_true(harness::sync(srv, rx, tx, state, s));
      let entry = srv.lookup_object(s.slot, buffer);
      if entry { t.assert_eq(1, entry.version); } else { t.assert_true(false); }
    }

    t.assert_eq(2, state.surfaces.items[0].commit_seq);
    t.assert_eq(2, s.released_buffers.len);
    harness::close_session(t, srv, rx, tx, state, s);
  }
}
