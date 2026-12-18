// In-process protocol tests for wl_data_device_manager, wl_data_device, and wl_data_source (v1-v2).
namespace data_device_test;

import binary;
import slice_pool;

import goosetest;
import src.core.dispatch;
import src.core.state;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.wire.codec;
import src.wire.objects;
import src.wire.server;
import tests.common.harness.harness;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

fn has_deleted(s: harness::Session&, id: u32) -> bool {
  for deleted in s.deleted_ids {
    if deleted == id { return true; }
  }
  return false;
}

fn queue_manager_bind(s: harness::Session&, version: u32) -> u32 {
  let mgr = harness::alloc_id(s);
  wl_req::req_registry_bind(
    s.req,
    s.registry,
    core::GLOBAL_DATA_DEVICE_MANAGER,
    wl::DATA_DEVICE_MANAGER_INTERFACE,
    version,
    mgr,
  );
  return mgr;
}

fn queue_seat_bind(s: harness::Session&, version: u32) -> u32 {
  let seat = harness::alloc_id(s);
  harness::track(s, seat, harness::TrackKind.Seat);
  wl_req::req_registry_bind(s.req, s.registry, core::GLOBAL_SEAT, wl::SEAT_INTERFACE, version, seat);
  return seat;
}

fn test_data_device_manager_bind_versions(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};

  // v1 and v2 binds succeed in all modes (even without seat or SHM)
  for ver in[1 as u32, 2] {
    var s = harness::Session {};
    harness::open_session(t, srv, rx, tx, state, s);
    let mgr = queue_manager_bind(s, ver);
    t.assert_true(harness::sync(srv, rx, tx, state, s));
    harness::clear_events(s);

    // v4 wl_data_device_manager.release (opcode 2) is rejected on v1 and v2
    let start = wire::begin_msg(s.req, mgr, 2);
    t.assert_true(wire::finish_msg(s.req, start));
    t.assert_true(harness::flush(srv, rx, tx, state, s));
    harness::assert_error(t, srv, s, mgr, wl::DISPLAY_ERROR_INVALID_METHOD);
    harness::close_session(t, srv, rx, tx, state, s);
  }

  // v0, v3, and v4 binds are rejected with invalid_object
  for bad_ver in[0 as u32, 3, 4] {
    var s = harness::Session {};
    harness::open_session(t, srv, rx, tx, state, s);
    let _ = queue_manager_bind(s, bad_ver);
    t.assert_true(harness::flush(srv, rx, tx, state, s));
    harness::assert_error(t, srv, s, s.registry, wl::DISPLAY_ERROR_INVALID_OBJECT);
    harness::close_session(t, srv, rx, tx, state, s);
  }

  // interface name mismatch is rejected with invalid_object
  var mismatch = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, mismatch);
  let bad_id = harness::alloc_id(mismatch);
  wl_req::req_registry_bind(
    mismatch.req,
    mismatch.registry,
    core::GLOBAL_DATA_DEVICE_MANAGER,
    wl::COMPOSITOR_INTERFACE,
    1,
    bad_id,
  );
  t.assert_true(harness::flush(srv, rx, tx, state, mismatch));
  harness::assert_error(t, srv, mismatch, mismatch.registry, wl::DISPLAY_ERROR_INVALID_OBJECT);
  harness::close_session(t, srv, rx, tx, state, mismatch);
}

fn test_data_device_seat_and_release_order(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  state.seat.enabled = true;

  // valid seat binding, multiple data devices per seat, and wl_seat.release before data_device.release
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  let mgr = queue_manager_bind(s, 2);
  let seat = queue_seat_bind(s, 5);
  let dev1 = harness::alloc_id(s);
  let dev2 = harness::alloc_id(s);
  wl_req::req_data_device_manager_get_data_device(s.req, mgr, dev1, seat);
  wl_req::req_data_device_manager_get_data_device(s.req, mgr, dev2, seat);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(2, state.live_data_devices);
  harness::clear_events(s);

  // releasing wl_seat keeps existing wl_data_device objects live and usable
  wl_req::req_seat_release(s.req, seat);
  wl_req::req_data_device_set_selection(s.req, dev1, 0, 1);
  wl_req::req_data_device_release(s.req, dev1);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(1, state.live_data_devices);
  t.assert_true(has_deleted(s, seat));
  t.assert_true(has_deleted(s, dev1));
  harness::clear_events(s);

  // calling get_data_device with the already-released seat fails with invalid_object
  let dev3 = harness::alloc_id(s);
  wl_req::req_data_device_manager_get_data_device(s.req, mgr, dev3, seat);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  harness::assert_error(t, srv, s, mgr, wl::DISPLAY_ERROR_INVALID_OBJECT);
  t.assert_eq(1, state.live_data_devices);
  harness::close_session(t, srv, rx, tx, state, s);

  // invalid seat arguments (0, unknown ID, non-seat object) fail without allocating a core slot
  for kind in 3 {
    var bad = harness::Session {};
    harness::open_session(t, srv, rx, tx, state, bad);
    let m = queue_manager_bind(bad, 2);
    let bad_seat = if kind == 0 {
      0 as u32
    } else if kind == 1 {
      999 as u32
    } else {
      bad.compositor
    };
    let dev = harness::alloc_id(bad);
    wl_req::req_data_device_manager_get_data_device(bad.req, m, dev, bad_seat);
    t.assert_true(harness::flush(srv, rx, tx, state, bad));
    harness::assert_error(t, srv, bad, m, wl::DISPLAY_ERROR_INVALID_OBJECT);
    t.assert_eq(0, state.live_data_devices);
    harness::close_session(t, srv, rx, tx, state, bad);
  }

  // duplicate new_id in get_data_device fails via bind_object without leaking a DataDevice slot
  var dup = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, dup);
  let m = queue_manager_bind(dup, 2);
  let seat_dup = queue_seat_bind(dup, 1);
  wl_req::req_data_device_manager_get_data_device(dup.req, m, dup.compositor, seat_dup);
  t.assert_true(harness::flush(srv, rx, tx, state, dup));
  harness::assert_error(t, srv, dup, wire::DISPLAY_ID, wl::DISPLAY_ERROR_INVALID_OBJECT);
  t.assert_eq(0, state.live_data_devices);
  harness::close_session(t, srv, rx, tx, state, dup);
}

fn test_data_device_release_version_gating(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  state.seat.enabled = true;

  // v1 wl_data_device rejects release (opcode 2) with invalid_method
  var s1 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s1);
  let mgr1 = queue_manager_bind(s1, 1);
  let seat1 = queue_seat_bind(s1, 1);
  let dev1 = harness::alloc_id(s1);
  wl_req::req_data_device_manager_get_data_device(s1.req, mgr1, dev1, seat1);
  t.assert_true(harness::sync(srv, rx, tx, state, s1));
  t.assert_eq(1, state.live_data_devices);

  wl_req::req_data_device_release(s1.req, dev1);
  t.assert_true(harness::flush(srv, rx, tx, state, s1));
  harness::assert_error(t, srv, s1, dev1, wl::DISPLAY_ERROR_INVALID_METHOD);
  t.assert_eq(1, state.live_data_devices);
  harness::close_session(t, srv, rx, tx, state, s1);

  // v2 wl_data_device rejects malformed release payload and preserves slot until disconnect
  var s2 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s2);
  let mgr2 = queue_manager_bind(s2, 2);
  let seat2 = queue_seat_bind(s2, 1);
  let dev2 = harness::alloc_id(s2);
  wl_req::req_data_device_manager_get_data_device(s2.req, mgr2, dev2, seat2);
  t.assert_true(harness::sync(srv, rx, tx, state, s2));

  let start = wire::begin_msg(s2.req, dev2, wl::DATA_DEVICE_REQ_RELEASE);
  binary::write_u32le(s2.req, 7);
  t.assert_true(wire::finish_msg(s2.req, start));
  t.assert_true(harness::flush(srv, rx, tx, state, s2));
  harness::assert_error(t, srv, s2, dev2, wl::DISPLAY_ERROR_INVALID_METHOD);
  t.assert_eq(1, state.live_data_devices);
  harness::close_session(t, srv, rx, tx, state, s2);

  // v2 wl_data_device accepts empty release, deletes wire ID, and rejects subsequent use
  var s3 = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s3);
  let mgr3 = queue_manager_bind(s3, 2);
  let seat3 = queue_seat_bind(s3, 1);
  let dev3 = harness::alloc_id(s3);
  wl_req::req_data_device_manager_get_data_device(s3.req, mgr3, dev3, seat3);
  wl_req::req_data_device_release(s3.req, dev3);
  t.assert_true(harness::sync(srv, rx, tx, state, s3));
  t.assert_eq(0, state.live_data_devices);
  t.assert_true(has_deleted(s3, dev3));

  wl_req::req_data_device_set_selection(s3.req, dev3, 0, 1);
  t.assert_true(harness::flush(srv, rx, tx, state, s3));
  harness::assert_error(t, srv, s3, wire::DISPLAY_ID, wl::DISPLAY_ERROR_INVALID_OBJECT);
  harness::close_session(t, srv, rx, tx, state, s3);
}

fn test_data_source_lifecycle_and_recycling(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  state.seat.enabled = true;

  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  let mgr = queue_manager_bind(s, 2);
  let seat = queue_seat_bind(s, 1);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  harness::clear_events(s);

  // create, offer multiple MIME types, and destroy across > MAX_CLIENT_OBJS cycles
  for _ in 1100 {
    let src = harness::alloc_id(s);
    let dev = harness::alloc_id(s);
    wl_req::req_data_device_manager_create_data_source(s.req, mgr, src);
    wl_req::req_data_source_offer(s.req, src, "text/plain;charset=utf-8");
    wl_req::req_data_source_offer(s.req, src, "");
    wl_req::req_data_source_destroy(s.req, src);
    wl_req::req_data_device_manager_get_data_device(s.req, mgr, dev, seat);
    wl_req::req_data_device_release(s.req, dev);
    t.assert_true(harness::flush(srv, rx, tx, state, s));
    t.assert_false(s.has_error);
    harness::clear_events(s);
  }
  t.assert_eq(0, state.live_data_sources);
  t.assert_eq(0, state.live_data_devices);
  t.assert_eq(1, state.data_sources.len);
  t.assert_eq(1, state.data_devices.len);

  // v3 wl_data_source.set_actions (opcode 2) is rejected on v2 source
  let src = harness::alloc_id(s);
  wl_req::req_data_device_manager_create_data_source(s.req, mgr, src);
  let start = wire::begin_msg(s.req, src, 2);
  binary::write_u32le(s.req, 1);
  t.assert_true(wire::finish_msg(s.req, start));
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  harness::assert_error(t, srv, s, src, wl::DISPLAY_ERROR_INVALID_METHOD);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_data_device_set_selection(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  state.seat.enabled = true;

  // valid null and non-null set_selection; reusing source raises used_source
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  let mgr = queue_manager_bind(s, 2);
  let seat = queue_seat_bind(s, 1);
  let dev = harness::alloc_id(s);
  let src = harness::alloc_id(s);
  harness::track(s, src, harness::TrackKind.DataSource);
  wl_req::req_data_device_manager_get_data_device(s.req, mgr, dev, seat);
  wl_req::req_data_device_manager_create_data_source(s.req, mgr, src);
  wl_req::req_data_source_offer(s.req, src, "text/plain");
  wl_req::req_data_device_set_selection(s.req, dev, 0, 1);
  wl_req::req_data_device_set_selection(s.req, dev, src, 2);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(1, s.cancelled_sources.len);
  t.assert_eq(src, s.cancelled_sources[0]);
  t.assert_eq(1, state.live_data_sources);

  wl_req::req_data_device_set_selection(s.req, dev, src, 3);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  harness::assert_error(t, srv, s, dev, wl::DATA_DEVICE_ERROR_USED_SOURCE);
  harness::close_session(t, srv, rx, tx, state, s);

  // set_selection with destroyed source raises invalid_object
  var bad = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, bad);
  let m1 = queue_manager_bind(bad, 2);
  let seat1 = queue_seat_bind(bad, 1);
  let d1 = harness::alloc_id(bad);
  let gone = harness::alloc_id(bad);
  wl_req::req_data_device_manager_get_data_device(bad.req, m1, d1, seat1);
  wl_req::req_data_device_manager_create_data_source(bad.req, m1, gone);
  wl_req::req_data_source_destroy(bad.req, gone);
  wl_req::req_data_device_set_selection(bad.req, d1, gone, 1);
  t.assert_true(harness::flush(srv, rx, tx, state, bad));
  harness::assert_error(t, srv, bad, d1, wl::DISPLAY_ERROR_INVALID_OBJECT);
  harness::close_session(t, srv, rx, tx, state, bad);
}

fn test_data_device_start_drag(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  state.seat.enabled = true;

  // valid origin, null/non-null source, and fresh icon assign DragIcon role and cancel source
  var drag = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, drag);
  let m = queue_manager_bind(drag, 2);
  let seat = queue_seat_bind(drag, 1);
  let dev = harness::alloc_id(drag);
  wl_req::req_data_device_manager_get_data_device(drag.req, m, dev, seat);
  let origin = harness::create_surface(drag);
  let icon = harness::create_surface(drag);
  let drag_src = harness::alloc_id(drag);
  harness::track(drag, drag_src, harness::TrackKind.DataSource);
  wl_req::req_data_device_manager_create_data_source(drag.req, m, drag_src);
  wl_req::req_data_device_start_drag(drag.req, dev, 0, origin, 0, 1);
  wl_req::req_data_device_start_drag(drag.req, dev, drag_src, origin, icon, 2);
  t.assert_true(harness::sync(srv, rx, tx, state, drag));
  t.assert_eq(1, drag.cancelled_sources.len);
  t.assert_eq(drag_src, drag.cancelled_sources[0]);

  // icon surface now holds DragIcon role and rejects xdg_wm_base.get_xdg_surface
  let bad_xdg = harness::alloc_id(drag);
  xdg_req::req_wm_base_get_xdg_surface(drag.req, drag.wm_base, bad_xdg, icon);
  t.assert_true(harness::flush(srv, rx, tx, state, drag));
  harness::assert_error(t, srv, drag, drag.wm_base, xdg::WM_BASE_ERROR_ROLE);
  harness::close_session(t, srv, rx, tx, state, drag);

  // start_drag rejects null origin with invalid_object
  var bad_origin = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, bad_origin);
  let m2 = queue_manager_bind(bad_origin, 2);
  let seat2 = queue_seat_bind(bad_origin, 1);
  let d2 = harness::alloc_id(bad_origin);
  wl_req::req_data_device_manager_get_data_device(bad_origin.req, m2, d2, seat2);
  wl_req::req_data_device_start_drag(bad_origin.req, d2, 0, 0, 0, 1);
  t.assert_true(harness::flush(srv, rx, tx, state, bad_origin));
  harness::assert_error(t, srv, bad_origin, d2, wl::DISPLAY_ERROR_INVALID_OBJECT);
  harness::close_session(t, srv, rx, tx, state, bad_origin);

  // start_drag rejects an xdg toplevel passed as icon before consuming source
  var bad_icon = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, bad_icon);
  let m3 = queue_manager_bind(bad_icon, 2);
  let seat3 = queue_seat_bind(bad_icon, 1);
  let d3 = harness::alloc_id(bad_icon);
  wl_req::req_data_device_manager_get_data_device(bad_icon.req, m3, d3, seat3);
  let origin3 = harness::create_surface(bad_icon);
  let top = harness::create_toplevel(bad_icon);
  let src3 = harness::alloc_id(bad_icon);
  wl_req::req_data_device_manager_create_data_source(bad_icon.req, m3, src3);
  wl_req::req_data_device_start_drag(bad_icon.req, d3, src3, origin3, top.wl_id, 1);
  t.assert_true(harness::flush(srv, rx, tx, state, bad_icon));
  harness::assert_error(t, srv, bad_icon, d3, wl::DATA_DEVICE_ERROR_ROLE);
  t.assert_eq(0, bad_icon.cancelled_sources.len);
  harness::close_session(t, srv, rx, tx, state, bad_icon);
}

fn test_data_device_disconnect_teardown(t: goosetest::Test&) {
  let fd_before = os_fd::probe_lowest_fd(t);
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = core::State {};
  state.seat.enabled = true;

  var a = harness::Session {};
  var b = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, a);
  harness::open_session(t, srv, rx, tx, state, b);

  let mgr_a = queue_manager_bind(a, 1);
  let seat_a = queue_seat_bind(a, 5);
  let dev_a = harness::alloc_id(a);
  let src_a = harness::alloc_id(a);
  wl_req::req_data_device_manager_get_data_device(a.req, mgr_a, dev_a, seat_a);
  wl_req::req_data_device_manager_create_data_source(a.req, mgr_a, src_a);
  wl_req::req_data_source_offer(a.req, src_a, "text/plain");
  t.assert_true(harness::sync(srv, rx, tx, state, a));

  let mgr_b = queue_manager_bind(b, 2);
  let seat_b = queue_seat_bind(b, 5);
  let dev_b = harness::alloc_id(b);
  let src_b = harness::alloc_id(b);
  wl_req::req_data_device_manager_get_data_device(b.req, mgr_b, dev_b, seat_b);
  wl_req::req_data_device_manager_create_data_source(b.req, mgr_b, src_b);
  t.assert_true(harness::sync(srv, rx, tx, state, b));
  t.assert_eq(2, state.live_data_devices);
  t.assert_eq(2, state.live_data_sources);

  // disconnecting client A frees only A's entities without affecting B
  core::disconnect_client(srv, rx, tx, state, a.slot);
  t.assert_eq(1, state.live_data_devices);
  t.assert_eq(1, state.live_data_sources);
  t.assert_eq(1, srv.live_clients);

  // client B still operates cleanly and disconnects with zero leaks
  wl_req::req_data_source_offer(b.req, src_b, "UTF8_STRING");
  wl_req::req_data_device_set_selection(b.req, dev_b, 0, 1);
  t.assert_true(harness::sync(srv, rx, tx, state, b));
  harness::close_session(t, srv, rx, tx, state, b);
  t.assert_eq(fd_before, os_fd::probe_lowest_fd(t));
}
