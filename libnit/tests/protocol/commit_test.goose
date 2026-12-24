// Wire-level surface transactions, configure ordering and lifetime checks.
namespace commit_test;

import slice_pool;

import goosetest;
import src.geom.geom;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.harness.harness;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

fn test_region_snapshots_and_damage_delta(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  let surf = s.alloc_id();
  let reg = s.alloc_id();
  wl_req::req_compositor_create_surface(s.req, s.compositor, surf);
  wl_req::req_compositor_create_region(s.req, s.compositor, reg);

  // capture two different shapes from one object, then remove the object
  wl_req::req_region_add(s.req, reg, -12, -12, 100, 100);
  wl_req::req_region_subtract(s.req, reg, 8, 8, 16, 16);
  wl_req::req_surface_set_input_region(s.req, surf, reg);
  wl_req::req_region_add(s.req, reg, 8, 8, 16, 16);
  wl_req::req_surface_set_opaque_region(s.req, surf, reg);
  wl_req::req_region_subtract(s.req, reg, -12, -12, 100, 100);
  wl_req::req_region_destroy(s.req, reg);

  wl_req::req_surface_damage(s.req, surf, 0, 0, 8, 8);
  wl_req::req_surface_damage(s.req, surf, 32, 32, 2147483647, 2147483647);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(0, state.regions.live);
  t.assert_eq(0, state.surfaces.items[0].commit_seq);
  t.assert_true(state.surfaces.items[0].current.default_input);
  t.assert_eq(0, state.surfaces.items[0].current.opaque.rect_count);
  t.assert_eq(0, state.surfaces.items[0].current.damage.rect_count);

  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(1, state.surfaces.items[0].commit_seq);
  t.assert_false(state.surfaces.items[0].current.default_input);
  t.assert_true(state.surfaces.items[0].current.input.region_contains(-1, -1));
  t.assert_false(state.surfaces.items[0].current.input.region_contains(10, 10));
  t.assert_true(state.surfaces.items[0].current.opaque.region_contains(10, 10));
  t.assert_true(state.surfaces.items[0].current.damage.region_contains(7, 7));
  t.assert_false(state.surfaces.items[0].current.damage.region_contains(20, 20));
  t.assert_true(state.surfaces.items[0].current.damage.region_contains(2147483646, 32));
  t.assert_eq(0, state.surfaces.items[0].pending.damage.rect_count);

  // a state-only commit preserves both snapshots but has no damage of its own
  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(2, state.surfaces.items[0].commit_seq);
  t.assert_eq(0, state.surfaces.items[0].current.damage.rect_count);
  t.assert_true(state.surfaces.items[0].current.input.region_contains(1, 1));
  t.assert_true(state.surfaces.items[0].current.opaque.region_contains(10, 10));

  // a recycled region starts empty, distinct from null input
  wl_req::req_compositor_create_region(s.req, s.compositor, reg);
  wl_req::req_surface_set_input_region(s.req, surf, reg);
  wl_req::req_surface_set_opaque_region(s.req, surf, 0);
  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_false(state.surfaces.items[0].current.default_input);
  t.assert_eq(0, state.surfaces.items[0].current.input.rect_count);
  t.assert_eq(0, state.surfaces.items[0].current.opaque.rect_count);

  wl_req::req_surface_set_input_region(s.req, surf, 0);
  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_true(state.surfaces.items[0].current.default_input);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_delayed_response_across_serial_wrap(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  state.next_serial = 0xFFFFFFFE;
  let top, first = harness::create_configured_toplevel(t, srv, rx, tx, state, s);
  xdg_req::req_surface_ack_configure(s.req, top.xdg_id, first);
  xdg_req::req_surface_set_window_geometry(s.req, top.xdg_id, 0, 0, 640, 480);
  xdg_req::req_toplevel_set_max_size(s.req, top.role_id, 640, 0);
  wl_req::req_surface_commit(s.req, top.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(first, state.xdg_surfaces.items[0].current_configure.serial);

  // the third event changes the requested flags again while the client is still deciding
  s.clear_events();
  xdg_req::req_toplevel_set_maximized(s.req, top.role_id);
  xdg_req::req_toplevel_set_fullscreen(s.req, top.role_id, 0);
  xdg_req::req_toplevel_unset_maximized(s.req, top.role_id);
  xdg_req::req_surface_set_window_geometry(s.req, top.xdg_id, -4, 6, 960, 720);
  xdg_req::req_toplevel_set_min_size(s.req, top.role_id, 800, 600);
  xdg_req::req_toplevel_set_max_size(s.req, top.role_id, 0, 720);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(3, s.xdg_configures.len);
  let skipped = s.xdg_configures[0].serial;
  let selected = s.xdg_configures[1].serial;
  let newest = s.xdg_configures[2].serial;
  t.assert_eq(0xFFFFFFFF, skipped);
  t.assert_eq(1, selected);
  t.assert_eq(640, state.xdg_surfaces.items[0].current_geometry.width);
  t.assert_eq(0, state.toplevels.items[0].current_limits.minimum.width);

  xdg_req::req_surface_ack_configure(s.req, top.xdg_id, selected);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(2, state.surfaces.items[0].commit_seq);
  t.assert_eq(first, state.xdg_surfaces.items[0].current_configure.serial);
  t.assert_eq(640, state.xdg_surfaces.items[0].current_geometry.width);
  t.assert_eq(640, state.toplevels.items[0].current_limits.maximum.width);

  wl_req::req_surface_commit(s.req, top.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(3, state.surfaces.items[0].commit_seq);
  t.assert_eq(selected, state.xdg_surfaces.items[0].current_configure.serial);
  t.assert_true(state.xdg_surfaces.items[0].current_configure.maximized);
  t.assert_true(state.xdg_surfaces.items[0].current_configure.fullscreen);
  t.assert_eq(-4, state.xdg_surfaces.items[0].current_geometry.x);
  t.assert_eq(960, state.xdg_surfaces.items[0].current_geometry.width);
  t.assert_eq(800, state.toplevels.items[0].current_limits.minimum.width);
  t.assert_eq(0, state.toplevels.items[0].current_limits.maximum.width);
  t.assert_eq(720, state.toplevels.items[0].current_limits.maximum.height);

  xdg_req::req_surface_ack_configure(s.req, top.xdg_id, newest);
  wl_req::req_surface_commit(s.req, top.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_false(state.xdg_surfaces.items[0].current_configure.maximized);
  t.assert_eq(960, state.xdg_surfaces.items[0].current_geometry.width);

  xdg_req::req_surface_ack_configure(s.req, top.xdg_id, skipped);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  harness::assert_error(t, srv, s, top.xdg_id, xdg::SURFACE_ERROR_INVALID_SERIAL);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_invalid_limits_abort_entire_commit(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  let top, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, s);
  xdg_req::req_surface_ack_configure(s.req, top.xdg_id, serial);
  xdg_req::req_surface_set_window_geometry(s.req, top.xdg_id, 0, 0, 100, 100);
  xdg_req::req_toplevel_set_min_size(s.req, top.role_id, 0, 100);
  xdg_req::req_toplevel_set_max_size(s.req, top.role_id, 0, 99);
  wl_req::req_surface_damage(s.req, top.wl_id, 0, 0, 100, 100);
  let callback = s.alloc_id();
  wl_req::req_surface_frame(s.req, top.wl_id, callback);
  wl_req::req_surface_commit(s.req, top.wl_id);

  t.assert_true(harness::flush(srv, rx, tx, state, s));
  harness::assert_error(t, srv, s, top.role_id, xdg::TOPLEVEL_ERROR_INVALID_SIZE);
  t.assert_eq(1, state.surfaces.items[0].commit_seq);
  t.assert_eq(0, state.surfaces.items[0].current.damage.rect_count);
  t.assert_eq(0, state.xdg_surfaces.items[0].current_geometry.width);
  t.assert_eq(0, state.xdg_surfaces.items[0].current_configure.serial);
  t.assert_eq(0, state.toplevels.items[0].current_limits.minimum.height);
  t.assert_eq(0, state.frame_batches.live);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_surface_and_region_slot_reuse(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var s = harness::Session {};

  for i in 32 {
    harness::open_session(t, srv, rx, tx, state, s);
    defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

    let top, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, s);
    let reg = s.alloc_id();
    wl_req::req_compositor_create_region(s.req, s.compositor, reg);
    t.assert_true(harness::flush(srv, rx, tx, state, s));
    t.assert_eq(1, state.surfaces.items.len);
    t.assert_eq(1, state.regions.items.len);
    t.assert_eq(1, state.xdg_surfaces.items.len);
    t.assert_eq(1, state.surfaces.items[0].commit_seq);
    t.assert_true(state.surfaces.items[0].visible);
    t.assert_true(state.surfaces.items[0].pending.default_input);
    t.assert_true(state.surfaces.items[0].current.default_input);
    t.assert_false(state.surfaces.items[0].input_changed);
    t.assert_false(state.surfaces.items[0].opaque_changed);
    t.assert_eq(0, state.surfaces.items[0].batch_count);
    t.assert_eq(0, state.surfaces.items[0].pending_frame_cbs.len);
    t.assert_eq(0, state.xdg_surfaces.items[0].current_configure.serial);
    t.assert_eq(0, state.xdg_surfaces.items[0].current_geometry.width);
    t.assert_eq(0, state.regions.items[0].value.rect_count);

    // dirty mutable flags on the surface slot before teardown so slot reuse must reset them
    state.surfaces.items[0].visible = false;

    xdg_req::req_surface_ack_configure(s.req, top.xdg_id, serial);
    xdg_req::req_surface_set_window_geometry(s.req, top.xdg_id, 0, 0, 64, 64);
    wl_req::req_region_add(s.req, reg, 0, 0, 64, 64);
    wl_req::req_region_subtract(s.req, reg, 8, 8, 16, 16);

    // leave heap-backed values on both sides of the commit boundary
    for stage in 2 {
      wl_req::req_surface_set_input_region(s.req, top.wl_id, reg);
      wl_req::req_surface_set_opaque_region(s.req, top.wl_id, reg);
      wl_req::req_surface_damage(s.req, top.wl_id, 0, 0, 1, 1);
      wl_req::req_surface_damage(s.req, top.wl_id, 8, 8, 1, 1);
      if stage == 0 { wl_req::req_surface_commit(s.req, top.wl_id); }
    }

    t.assert_true(harness::sync(srv, rx, tx, state, s));
    t.assert_eq(4, state.surfaces.items[0].current.input.rect_count);
    t.assert_eq(4, state.surfaces.items[0].pending.opaque.rect_count);

    if (i & 1) == 0 {
      wl_req::req_region_destroy(s.req, reg);
      xdg_req::req_toplevel_destroy(s.req, top.role_id);
      xdg_req::req_surface_destroy(s.req, top.xdg_id);
      wl_req::req_surface_destroy(s.req, top.wl_id);
      t.assert_true(harness::sync(srv, rx, tx, state, s));
      t.assert_eq(0, state.surfaces.live);
      t.assert_eq(0, state.regions.live);
    }

    harness::close_session(t, srv, rx, tx, state, s);
    t.assert_eq(0, state.regions.items[0].value.rect_count);
    t.assert_eq(0, state.surfaces.items[0].pending.input.rect_count);
    t.assert_eq(0, state.surfaces.items[0].current.opaque.rect_count);
    t.assert_eq(0, state.surfaces.items[0].pending.damage.rect_count);
    t.assert_eq(0, state.surfaces.items[0].current.damage.rect_count);
  }
}

fn test_region_limit_rejects_later_commit(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  let surf = s.alloc_id();
  let reg = s.alloc_id();
  wl_req::req_compositor_create_surface(s.req, s.compositor, surf);
  wl_req::req_compositor_create_region(s.req, s.compositor, reg);
  wl_req::req_region_add(s.req, reg, 0, 0, 1, 1);
  wl_req::req_surface_set_input_region(s.req, surf, reg);
  wl_req::req_surface_set_opaque_region(s.req, surf, reg);
  wl_req::req_surface_commit(s.req, surf);

  for i in geom::MAX_REGION_RECTS {
    wl_req::req_region_add(s.req, reg, 2 + i * 2, 0, 1, 1);
  }

  wl_req::req_surface_set_input_region(s.req, surf, 0);
  wl_req::req_surface_set_opaque_region(s.req, surf, reg);
  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  harness::assert_error(t, srv, s, reg, wl::DISPLAY_ERROR_NO_MEMORY);

  t.assert_eq(1, state.surfaces.items[0].commit_seq);
  t.assert_false(state.surfaces.items[0].current.default_input);
  t.assert_false(state.surfaces.items[0].current.input.region_contains(2, 0));
  t.assert_false(state.surfaces.items[0].current.opaque.region_contains(2, 0));
  harness::close_session(t, srv, rx, tx, state, s);
}
