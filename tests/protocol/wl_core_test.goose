// In-process protocol tests for wl_display, wl_registry, wl_compositor, wl_surface, and wl_region.
namespace wl_core_test;

import binary;
import slice_pool;

import goosetest;
import src.core.dispatch;
import src.core.state;
import src.geom.geom;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.wire.codec;
import src.wire.objects;
import src.wire.server;
import tests.common.harness.harness;
import tests.common.proto.wayland_client;

fn test_display_sync_and_registry_globals(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var s = harness::Session {};
  harness::attach_client(srv, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  s.registry = harness::alloc_id(s);
  wl_req::req_display_get_registry(s.req, wire::DISPLAY_ID, s.registry);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(5, s.globals.len);

  var saw_compositor = false;
  var saw_wm_base = false;
  var saw_fixes = false;
  var saw_subcompositor = false;
  var saw_data_device_manager = false;
  for g in s.globals {
    if g.is_compositor {
      t.assert_eq(core::GLOBAL_COMPOSITOR, g.name);
      t.assert_eq(core::ADVERTISED_COMPOSITOR_VERSION, g.version);
      saw_compositor = true;
    } else if g.is_wm_base {
      t.assert_eq(core::GLOBAL_XDG_WM_BASE, g.name);
      t.assert_eq(xdg::WM_BASE_VERSION, g.version);
      saw_wm_base = true;
    } else if g.is_fixes {
      t.assert_eq(core::GLOBAL_FIXES, g.name);
      t.assert_eq(wl::FIXES_VERSION, g.version);
      saw_fixes = true;
    } else if g.is_subcompositor {
      t.assert_eq(core::GLOBAL_SUBCOMPOSITOR, g.name);
      t.assert_eq(wl::SUBCOMPOSITOR_VERSION, g.version);
      saw_subcompositor = true;
    } else if g.is_data_device_manager {
      t.assert_eq(core::GLOBAL_DATA_DEVICE_MANAGER, g.name);
      t.assert_eq(wl::DATA_DEVICE_MANAGER_VERSION, g.version);
      saw_data_device_manager = true;
    }
  }
  t.assert_true(saw_compositor);
  t.assert_true(saw_wm_base);
  t.assert_true(saw_fixes);
  t.assert_true(saw_subcompositor);
  t.assert_true(saw_data_device_manager);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_registry_bind_rejects_unknown_global(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let bad_id = harness::alloc_id(s);
  wl_req::req_registry_bind(s.req, s.registry, 999, wl::COMPOSITOR_INTERFACE, 1, bad_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  harness::assert_error(t, srv, s, s.registry, wl::DISPLAY_ERROR_INVALID_OBJECT);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_registry_bind_rejects_interface_mismatch(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let bad_id = harness::alloc_id(s);
  wl_req::req_registry_bind(s.req, s.registry, core::GLOBAL_COMPOSITOR, xdg::WM_BASE_INTERFACE, 1, bad_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  harness::assert_error(t, srv, s, s.registry, wl::DISPLAY_ERROR_INVALID_OBJECT);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_registry_bind_rejects_invalid_versions(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};

  // version 0 is invalid per Wayland spec
  var s0 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s0);
  let id0 = harness::alloc_id(s0);
  wl_req::req_registry_bind(s0.req, s0.registry, core::GLOBAL_COMPOSITOR, wl::COMPOSITOR_INTERFACE, 0, id0);
  t.assert_true(harness::flush(srv, rx, tx, state, s0));
  harness::assert_error(t, srv, s0, s0.registry, wl::DISPLAY_ERROR_INVALID_OBJECT);
  harness::close_session(t, srv, rx, tx, state, s0);

  // version above advertised version is invalid
  var s1 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s1);
  let id1 = harness::alloc_id(s1);
  wl_req::req_registry_bind(s1.req, s1.registry, core::GLOBAL_XDG_WM_BASE, xdg::WM_BASE_INTERFACE, 99, id1);
  t.assert_true(harness::flush(srv, rx, tx, state, s1));
  harness::assert_error(t, srv, s1, s1.registry, wl::DISPLAY_ERROR_INVALID_OBJECT);
  harness::close_session(t, srv, rx, tx, state, s1);
}

fn test_unknown_object_and_bad_opcodes(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};

  // message targeting an unbound object ID
  var s0 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s0);
  let start0 = wire::begin_msg(s0.req, 7777, 0);
  t.assert_true(wire::finish_msg(s0.req, start0));
  t.assert_true(harness::flush(srv, rx, tx, state, s0));
  harness::assert_error(t, srv, s0, wire::DISPLAY_ID, wl::DISPLAY_ERROR_INVALID_OBJECT);
  harness::close_session(t, srv, rx, tx, state, s0);

  // invalid opcode on wl_display
  var s1 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s1);
  let start1 = wire::begin_msg(s1.req, wire::DISPLAY_ID, 99);
  t.assert_true(wire::finish_msg(s1.req, start1));
  t.assert_true(harness::flush(srv, rx, tx, state, s1));
  harness::assert_error(t, srv, s1, wire::DISPLAY_ID, wl::DISPLAY_ERROR_INVALID_METHOD);
  harness::close_session(t, srv, rx, tx, state, s1);

  // invalid opcode on wl_surface
  var s2 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s2);
  let surf = harness::alloc_id(s2);
  wl_req::req_compositor_create_surface(s2.req, s2.compositor, surf);
  let start2 = wire::begin_msg(s2.req, surf, 99);
  t.assert_true(wire::finish_msg(s2.req, start2));
  t.assert_true(harness::flush(srv, rx, tx, state, s2));
  harness::assert_error(t, srv, s2, surf, wl::DISPLAY_ERROR_INVALID_METHOD);
  harness::close_session(t, srv, rx, tx, state, s2);

  // truncated request arguments (wl_display.sync with empty payload) -> invalid_method
  var s3 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s3);
  let start3 = wire::begin_msg(s3.req, wire::DISPLAY_ID, wl::DISPLAY_REQ_SYNC);
  t.assert_true(wire::finish_msg(s3.req, start3));
  t.assert_true(harness::flush(srv, rx, tx, state, s3));
  harness::assert_error(t, srv, s3, wire::DISPLAY_ID, wl::DISPLAY_ERROR_INVALID_METHOD);
  harness::close_session(t, srv, rx, tx, state, s3);
}

fn test_surface_attach_validation(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let surf = harness::alloc_id(s);
  wl_req::req_compositor_create_surface(s.req, s.compositor, surf);
  wl_req::req_surface_attach(s.req, surf, 0, 0, 0);
  wl_req::req_surface_damage(s.req, surf, 0, 0, 100, 100);
  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::sync(srv, rx, tx, state, s));

  // non-null buffer ID is rejected while no wl_buffer interface is supported
  wl_req::req_surface_attach(s.req, surf, s.compositor, 0, 0);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  harness::assert_error(t, srv, s, surf, wl::DISPLAY_ERROR_INVALID_OBJECT);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_surface_regions_valid_and_invalid(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let surf = harness::alloc_id(s);
  let reg = harness::alloc_id(s);
  wl_req::req_compositor_create_surface(s.req, s.compositor, surf);
  wl_req::req_compositor_create_region(s.req, s.compositor, reg);
  wl_req::req_region_add(s.req, reg, 0, 0, 64, 64);
  wl_req::req_region_subtract(s.req, reg, 16, 16, 16, 16);
  wl_req::req_surface_set_opaque_region(s.req, surf, reg);
  wl_req::req_surface_set_input_region(s.req, surf, 0);
  wl_req::req_region_destroy(s.req, reg);
  t.assert_true(harness::sync(srv, rx, tx, state, s));

  // passing a non-region object ID to set_input_region fails with invalid_object
  wl_req::req_surface_set_input_region(s.req, surf, s.compositor);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  harness::assert_error(t, srv, s, surf, wl::DISPLAY_ERROR_INVALID_OBJECT);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_malformed_region_requests_preserve_shape(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var s = harness::Session {};

  let opcodes = [wl::REGION_REQ_ADD, wl::REGION_REQ_SUBTRACT, wl::REGION_REQ_DESTROY];
  for opcode in opcodes {
    harness::open_session(t, srv, rx, tx, state, s);
    defer core::disconnect_client(srv, rx, tx, state, s.slot);

    let region = harness::alloc_id(s);
    wl_req::req_compositor_create_region(s.req, s.compositor, region);
    wl_req::req_region_add(s.req, region, 0, 0, 8, 8);

    // one argument is too few for either edit and too many for destroy
    let start = wire::begin_msg(s.req, region, opcode);
    binary::write_i32le(s.req, 1);
    t.assert_true(wire::finish_msg(s.req, start));
    t.assert_true(harness::flush(srv, rx, tx, state, s));
    harness::assert_error(t, srv, s, region, wl::DISPLAY_ERROR_INVALID_METHOD);

    t.assert_eq(1, state.live_regions);
    t.assert_true(geom::region_contains(state.regions[0].value, 7, 7));
    t.assert_false(geom::region_contains(state.regions[0].value, 8, 8));
    harness::close_session(t, srv, rx, tx, state, s);
  }
}

fn test_frame_callbacks_lifecycle(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let surf = harness::create_surface(s);
  let cb = harness::alloc_callback(s);
  wl_req::req_surface_frame(s.req, surf, cb);
  t.assert_true(harness::sync(srv, rx, tx, state, s));

  // frame callback must not fire before commit
  t.assert_false(harness::has_done_callback(s, cb));

  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::sync(srv, rx, tx, state, s));

  // commit alone does not grant a frame; wl_display.sync completes independently first
  t.assert_false(harness::has_done_callback(s, cb));
  t.assert_eq(1, state.live_frame_batches);

  harness::clear_events(s);
  t.assert_eq(1, core::deliver_repaint_batches(srv, tx, state, 42));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(1, s.done_callbacks.len);
  t.assert_eq(cb, s.done_callbacks[0]);
  t.assert_eq(42, s.done_timestamps[0]);
  t.assert_eq(1, s.deleted_ids.len);
  t.assert_eq(cb, s.deleted_ids[0]);
  t.assert_eq(0, state.live_frame_batches);
  wl_req::req_surface_destroy(s.req, surf);

  // destroying a surface must retire both uncommitted and committed callbacks (> MAX_CLIENT_OBJS cycles)
  for i in 1100 {
    let tmp_surf = harness::alloc_id(s);
    let tmp_cb = harness::alloc_id(s);
    wl_req::req_compositor_create_surface(s.req, s.compositor, tmp_surf);
    wl_req::req_surface_frame(s.req, tmp_surf, tmp_cb);
    if (i & 1) == 1 {
      wl_req::req_surface_commit(s.req, tmp_surf);
    }
    wl_req::req_surface_destroy(s.req, tmp_surf);
    t.assert_true(harness::flush(srv, rx, tx, state, s));
    t.assert_false(s.has_error);
    harness::clear_events(s);
  }
  t.assert_eq(0, state.live_frame_batches);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_frame_callback_overflow_rejected(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let surf = harness::alloc_id(s);
  wl_req::req_compositor_create_surface(s.req, s.compositor, surf);
  for _ in 16 {
    let cb = harness::alloc_id(s);
    wl_req::req_surface_frame(s.req, surf, cb);
  }
  t.assert_true(harness::sync(srv, rx, tx, state, s));

  // 17th uncommitted frame callback on one surface exceeds inline cap
  let extra = harness::alloc_id(s);
  wl_req::req_surface_frame(s.req, surf, extra);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  harness::assert_error(t, srv, s, surf, wl::DISPLAY_ERROR_NO_MEMORY);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_bound_version_gate_rejects_unsupported_op(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let surf = harness::alloc_id(s);
  wl_req::req_compositor_create_surface(s.req, s.compositor, surf);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  harness::clear_events(s);

  // lower bound version below request since (v1) to verify core::dispatch_request enforces request_spec
  let entry = srv.objects.get(wire::object_key(s.slot, surf));
  t.assert_true(entry != null);
  if entry { entry.version = 0; }

  wl_req::req_surface_commit(s.req, surf);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  harness::assert_error(t, srv, s, surf, wl::DISPLAY_ERROR_INVALID_METHOD);
  harness::close_session(t, srv, rx, tx, state, s);
}
