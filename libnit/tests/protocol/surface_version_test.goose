// Bound child versions, commit-time mapping and atomic failure cases.
namespace surface_version_test;

import slice_pool;

import goosetest;
import native.linux;
import src.geom.geom;
import src.platform.os;
import src.proto.wayland;
import src.server.lifecycle;
import src.server.objects;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.harness.harness;
import tests.common.os_fd;
import tests.common.proto.wayland_client;

fn test_surface_child_versions(t: goosetest::Test&) {
  t.assert_eq(6, wayland::ADVERTISED_COMPOSITOR_VERSION);
  t.assert_true(wayland::ADVERTISED_COMPOSITOR_VERSION <= wl::COMPOSITOR_VERSION);
  t.assert_true(wayland::ADVERTISED_COMPOSITOR_VERSION <= wl::SURFACE_VERSION);
  t.assert_true(wayland::ADVERTISED_COMPOSITOR_VERSION <= wl::REGION_VERSION);

  for i in 6 {
    var srv = server::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var state = wayland::State {};
    var s = harness::Session {};
    let version = (i + 1) as u32;
    s.compositor_version = version;
    harness::open_session(t, srv, rx, tx, state, s);
    defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

    let id = s.create_surface();
    let region = s.alloc_id();
    wl_req::req_compositor_create_region(s.req, s.compositor, region);
    if version >= 2 { wl_req::req_surface_set_buffer_transform(s.req, id, 7); }
    if version >= 3 { wl_req::req_surface_set_buffer_scale(s.req, id, 2); }
    if version >= 4 { wl_req::req_surface_damage_buffer(s.req, id, 0, 0, 1, 1); }
    t.assert_true(harness::sync(srv, rx, tx, state, s));

    for obj in [s.compositor, id, region] {
      let entry = srv.lookup_object(s.slot, obj);
      if entry { t.assert_eq(version, entry.version); } else { t.assert_true(false); }
    }
    t.assert_eq(0, state.surfaces.items[0].mapping.transform);
    t.assert_eq(1, state.surfaces.items[0].mapping.scale);

    if version >= 5 {
      let newer = s.alloc_id();
      wl_req::req_registry_bind(s.req, s.registry, wayland::GLOBAL_COMPOSITOR, wl::COMPOSITOR_INTERFACE, 7, newer);
    } else {
      match version {
        1 => { wl_req::req_surface_set_buffer_transform(s.req, id, 0); },
        2 => { wl_req::req_surface_set_buffer_scale(s.req, id, 1); },
        3 => { wl_req::req_surface_damage_buffer(s.req, id, 0, 0, 1, 1); },
        _ => { wl_req::req_surface_offset(s.req, id, 1, 0); },
      }
    }

    t.assert_true(harness::flush(srv, rx, tx, state, s));
    if version >= 5 {
      harness::assert_error(t, srv, s, s.registry, wl::DISPLAY_ERROR_INVALID_OBJECT);
    } else {
      harness::assert_error(t, srv, s, id, wl::DISPLAY_ERROR_INVALID_METHOD);
    }
    harness::close_session(t, srv, rx, tx, state, s);
  }
}

fn test_surface_offset_version_errors(t: goosetest::Test&) {
  for i in 6 {
    var srv = server::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var state = wayland::State {};
    var s = harness::Session {};
    s.compositor_version = (i + 1) as u32;
    harness::open_session(t, srv, rx, tx, state, s);
    defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

    let id = s.create_surface();
    if i < 4 {
      wl_req::req_surface_offset(s.req, id, 1, 0);
    } else {
      wl_req::req_surface_attach(s.req, id, 0, if i == 4 { 1 } else { 0 }, if i == 5 { -1 } else { 0 });
    }

    t.assert_true(harness::flush(srv, rx, tx, state, s));
    let code = if i < 4 { wl::DISPLAY_ERROR_INVALID_METHOD } else { wl::SURFACE_ERROR_INVALID_OFFSET };
    harness::assert_error(t, srv, s, id, code);
    t.assert_eq(0, state.surfaces.items[0].commit_seq);
    harness::close_session(t, srv, rx, tx, state, s);
  }
}

fn test_surface_offset_commit(t: goosetest::Test&) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  var s = harness::Session {};
  s.compositor_version = 5;
  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  let ids = harness::map_toplevel(t, srv, rx, tx, state, s);
  let id = ids.wl_id;
  let buffer = s.released_buffers[0];
  wl_req::req_surface_offset(s.req, id, 99, 99);
  wl_req::req_surface_offset(s.req, id, 2, -1);
  wl_req::req_surface_attach(s.req, id, 0, 0, 0);
  wl_req::req_surface_attach(s.req, id, buffer, 0, 0);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(0, state.surfaces.items[0].offset_x);
  t.assert_eq(0, state.surfaces.items[0].offset_y);

  wl_req::req_surface_commit(s.req, id);
  wl_req::req_surface_commit(s.req, id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(2, state.surfaces.items[0].offset_x);
  t.assert_eq(-1, state.surfaces.items[0].offset_y);

  wl_req::req_surface_offset(s.req, id, -1, 1);
  wl_req::req_surface_commit(s.req, id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(1, state.surfaces.items[0].offset_x);
  t.assert_eq(0, state.surfaces.items[0].offset_y);

  wl_req::req_surface_offset(s.req, id, 42, 42);
  wl_req::req_surface_set_buffer_scale(s.req, id, 3);
  wl_req::req_surface_commit(s.req, id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  harness::assert_error(t, srv, s, id, wl::SURFACE_ERROR_INVALID_SIZE);
  t.assert_eq(1, state.surfaces.items[0].offset_x);
  t.assert_eq(0, state.surfaces.items[0].offset_y);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_invalid_transform_and_scale(t: goosetest::Test&) {
  for i in 4 {
    var srv = server::Server {};
    var rx = slice_pool<u8> {};
    var tx = slice_pool<u8> {};
    var state = wayland::State {};
    var s = harness::Session {};
    s.compositor_version = 4;
    harness::open_session(t, srv, rx, tx, state, s);
    defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

    let id = s.create_surface();
    if i < 2 {
      wl_req::req_surface_set_buffer_transform(s.req, id, if i == 0 { -1 } else { 8 });
    } else {
      wl_req::req_surface_set_buffer_scale(s.req, id, if i == 2 { -1 } else { 0 });
    }
    t.assert_true(harness::flush(srv, rx, tx, state, s));
    let code = if i < 2 { wl::SURFACE_ERROR_INVALID_TRANSFORM } else { wl::SURFACE_ERROR_INVALID_SCALE };
    harness::assert_error(t, srv, s, id, code);
    t.assert_eq(0, state.surfaces.items[0].commit_seq);
    harness::close_session(t, srv, rx, tx, state, s);
  }
}

fn test_mixed_damage_and_invalid_state_only_resize(t: goosetest::Test&) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  var s = harness::Session {};
  s.compositor_version = 4;
  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  let fd, _ = os_fd::make_backing_file(t, 96, false);
  defer platform::close_fd(fd);
  let pool = harness::stage_shm_pool(t, srv, s, fd, 96);
  let buffer = s.alloc_id();
  s.track(buffer, harness::TrackKind.Buffer);
  wl_req::req_shm_pool_create_buffer(s.req, pool, buffer, 0, 6, 4, 24, wl::SHM_FORMAT_XRGB8888);
  let id = s.create_surface();

  // requests precede the final transform, scale and attachment
  wl_req::req_surface_damage_buffer(s.req, id, 1, -1, 2, 2);
  wl_req::req_surface_damage(s.req, id, -1, 2, 2, 2147483647);
  wl_req::req_surface_set_buffer_scale(s.req, id, 2);
  wl_req::req_surface_set_buffer_transform(s.req, id, 1);
  wl_req::req_surface_attach(s.req, id, buffer, 2, -1);
  wl_req::req_surface_commit(s.req, id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));

  let damage .= state.surfaces.items[0].current.damage;
  t.assert_eq(2, damage.rect_count);
  t.assert_true(damage.region_contains(1, 0));
  t.assert_true(damage.region_contains(1, 1));
  t.assert_true(damage.region_contains(0, 2));
  t.assert_false(damage.region_contains(0, 3));
  t.assert_false(damage.region_contains(0, 0));
  t.assert_eq(0, state.surfaces.items[0].buffer_damage.rect_count);

  let image = state.surfaces.items[0].image;
  wl_req::req_surface_set_buffer_scale(s.req, id, 3);
  wl_req::req_surface_commit(s.req, id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  harness::assert_error(t, srv, s, id, wl::SURFACE_ERROR_INVALID_SIZE);
  t.assert_eq(1, state.surfaces.items[0].commit_seq);
  t.assert_eq(2, state.surfaces.items[0].mapping.scale);
  t.assert_true(image.same_handle(state.surfaces.items[0].image));
  harness::close_session(t, srv, rx, tx, state, s);
}
