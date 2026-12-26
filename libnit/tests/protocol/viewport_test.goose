// Viewporter and fractional-scale requests use real wire IDs and committed surface coordinates.
namespace viewport_test;

import slice_pool;

import goosetest;
import src.geom.geom;
import src.proto.fractional;
import src.proto.viewport;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.harness.harness;
import tests.common.proto.fractional_client;
import tests.common.proto.viewport_client;
import tests.common.proto.wayland_client;

fn viewport(s: harness::Session&, surface: u32) -> u32 {
  let manager = s.alloc_id();
  let id = s.alloc_id();
  wl_req::req_registry_bind(s.req, s.registry, wayland::GLOBAL_VIEWPORTER, view::VIEWPORTER_INTERFACE, 1, manager);
  view_req::req_viewporter_get_viewport(s.req, manager, id, surface);
  view_req::req_viewporter_destroy(s.req, manager);
  return id;
}

fn fractional(s: harness::Session&, surface: u32) -> u32 {
  let manager = s.alloc_id();
  let id = s.alloc_id();
  s.track(id, harness::TrackKind.FractionalScale);
  wl_req::req_registry_bind(
    s.req,
    s.registry,
    wayland::GLOBAL_FRACTIONAL,
    frac::FRACTIONAL_SCALE_MANAGER_V1_INTERFACE,
    1,
    manager
  );
  frac_req::req_fractional_scale_manager_v1_get_fractional_scale(s.req, manager, id, surface);
  frac_req::req_fractional_scale_manager_v1_destroy(s.req, manager);
  return id;
}

fn test_viewport_errors(t: goosetest::Test&) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;

  for i in 7 {
    var s = harness::Session {};
    harness::open_session(t, srv, rx, tx, state, s);
    let id = if i == 3 { harness::map_toplevel(t, srv, rx, tx, state, s).wl_id } else { s.create_surface() };
    let vp = s.viewport(id);
    var object = vp;
    var error = view::VIEWPORT_ERROR_BAD_VALUE;
    match i {
      0 => { view_req::req_viewport_set_source(s.req, vp, -1, 0, 256, 256); },
      1 => { view_req::req_viewport_set_destination(s.req, vp, -1, 3); },
      2 => {
        view_req::req_viewport_set_source(s.req, vp, 0, 0, 257, 256);
        wl_req::req_surface_commit(s.req, id);
        error = view::VIEWPORT_ERROR_BAD_SIZE;
      },
      3 => {
        view_req::req_viewport_set_source(s.req, vp, 1, 0, 512, 512);
        wl_req::req_surface_commit(s.req, id);
        error = view::VIEWPORT_ERROR_OUT_OF_BUFFER;
      },
      4 => {
        wl_req::req_surface_destroy(s.req, id);
        let _ = s.create_surface();
        view_req::req_viewport_set_destination(s.req, vp, 2, 1);
        error = view::VIEWPORT_ERROR_NO_SURFACE;
      },
      5 => {
        object = s.viewport(id) - 1;
        error = view::VIEWPORTER_ERROR_VIEWPORT_EXISTS;
      },
      _ => {
        let _ = s.fractional(id);
        object = s.fractional(id) - 1;
        error = frac::FRACTIONAL_SCALE_MANAGER_V1_ERROR_FRACTIONAL_SCALE_EXISTS;
      },
    }
    t.assert_true(harness::flush(srv, rx, tx, state, s));
    harness::assert_error(t, srv, s, object, error);
    harness::close_session(t, srv, rx, tx, state, s);
  }
}

fn test_preference_and_committed_hits(t: goosetest::Test&) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  let ids = harness::map_toplevel(t, srv, rx, tx, state, s);
  let vp = s.viewport(ids.wl_id);
  let scale = s.fractional(ids.wl_id);
  view_req::req_viewport_set_source(s.req, vp, 128, 0, 384, 512);
  view_req::req_viewport_set_destination(s.req, vp, 10, 7);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_false(wayland::hit_test(srv, state, 9, 6).surface.is_set());
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));

  for value, i in [120, 150, 180] {
    wayland::set_output_scale(srv, tx, state, value as u32);
    wayland::set_output_scale(srv, tx, state, value as u32);
    t.assert_true(harness::sync(srv, rx, tx, state, s));
    t.assert_eq(i + 1, s.scales.len);
    t.assert_eq(value, s.scales[i]);
    let edge = (10 * value * 256 / 120) as i32;
    let x = state.output.to_logical(edge - 1) >> 8;
    let hit = wayland::hit_test(srv, state, x, 6);
    t.assert_true(hit.surface.is_set());
    t.assert_eq(9, hit.x);
    t.assert_eq(6, hit.y);
    t.assert_false(wayland::hit_test(srv, state, state.output.to_logical(edge) >> 8, 6).surface.is_set());
  }

  frac_req::req_fractional_scale_v1_destroy(s.req, scale);
  view_req::req_viewport_destroy(s.req, vp);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_true(wayland::hit_test(srv, state, 9, 6).surface.is_set());
  wl_req::req_surface_commit(s.req, ids.wl_id);
  wayland::set_output_scale(srv, tx, state, 120);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(3, s.scales.len);
  t.assert_false(wayland::hit_test(srv, state, 9, 6).surface.is_set());
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_rotated_fixed_crop_damage(t: goosetest::Test&) {
  let mapping = geom::BufferMapping {
    transform: 1,
    scale: 2,
    source: geom::Rect { x: 128, y: 256, width: 512, height: 768 },
    destination: geom::Size { width: 5, height: 7 },
  };
  let pixels = geom::Size { width: 12, height: 8 };
  let outside = mapping.buffer_damage_rect(pixels, geom::Rect { x: 0, y: 0, width: 2, height: 2 });
  t.assert_eq(0, outside.width);
  let damage = mapping.buffer_damage_rect(pixels, geom::Rect { x: 3, y: 5, width: 1, height: 1 });
  t.assert_eq(1, damage.x);
  t.assert_eq(1, damage.y);
  t.assert_eq(2, damage.width);
  t.assert_eq(2, damage.height);
}
