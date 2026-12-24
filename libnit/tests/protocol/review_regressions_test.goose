// Regression tests for configure, unmap, fullscreen, resize cancellation, and batched tiling.
namespace review_regressions_test;

import slice_pool;

import goosetest;
import src.io.span;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.server.client;
import src.server.lifecycle;
import src.wayland.desktop;
import src.wayland.dispatch;
import src.wayland.state;
import src.wayland.wl.output;
import src.wayland.xdg.toplevel;
import src.wire.codec;
import tests.common.harness.harness;
import tests.common.harness.interactive;
import tests.common.live.peer;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

fn find_toplevel(srv: server::Server&, slot: i32, role_id: u32) -> ds::Handle {
  let entry = srv.lookup_object(slot, role_id);
  guard entry else { return ds::Handle {}; }
  return match entry.obj {
    XdgToplevel x => ds::Handle { slot: x.slot, gen: x.gen },
    _ => ds::Handle {},
  };
}

// Verifies unmap callbacks cannot emit configure serials for a retired handshake.
fn test_unmap_callback_no_invalid_serial(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  t.assert_true(wayland::enable_shm(srv, state, pixels));
  defer live::teardown_server(srv, rx, tx, state);

  var a = harness::Session {};
  let _ = harness::bind_pointer(t, srv, rx, tx, state, a);
  let ids = harness::map_toplevel(t, srv, rx, tx, state, a);
  a.clear_events();

  var unmap_calls: i32 = 0;

  fn try_configure_on_unmap(
    s: server::Server&,
    out_tx: slice_pool<u8>&,
    st: wayland::State&,
    ev: wayland::WindowEvent,
  ) {
    match ev {
      Unmapped u => {
        unmap_calls += 1;
        let _ = wayland::configure_toplevel_size(s, out_tx, st, u.toplevel, 300, 200);
      },
      _ => {},
    }
  }

  // buffer-detach unmap resets xdg_surface before Unmapped fires, so no configure is emitted
  wl_req::req_surface_attach(a.req, ids.wl_id, 0, 0, 0);
  wl_req::req_surface_commit(a.req, ids.wl_id);
  t.assert_true(io::append_bytes(rx, srv.clients[a.slot].recv, a.req, server::RECV_BUF_CAP, server::RECV_BUF_CAP));
  a.req.clear();
  t.assert_false(wayland::drain_requests(srv, rx, tx, state, a.slot, 0, try_configure_on_unmap));
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_eq(1, unmap_calls);
  t.assert_eq(0, a.xdg_configures.len);

  // remapping and destroying the toplevel also releases the role before Unmapped fires
  wl_req::req_surface_commit(a.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  t.assert_eq(1, a.xdg_configures.len);
  let buf = harness::sized_buffer(t, srv, a, 4, 4);
  xdg_req::req_surface_ack_configure(a.req, ids.xdg_id, a.xdg_configures[0].serial);
  wl_req::req_surface_attach(a.req, ids.wl_id, buf, 0, 0);
  wl_req::req_surface_commit(a.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  a.clear_events();

  xdg_req::req_toplevel_destroy(a.req, ids.role_id);
  t.assert_true(io::append_bytes(rx, srv.clients[a.slot].recv, a.req, server::RECV_BUF_CAP, server::RECV_BUF_CAP));
  a.req.clear();
  t.assert_false(wayland::drain_requests(srv, rx, tx, state, a.slot, 0, try_configure_on_unmap));
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_eq(2, unmap_calls);
  t.assert_eq(0, a.xdg_configures.len);
}

// Verifies explicit resize cancellation before compositor sizing and maximize.
fn test_size_and_maximize_during_active_resize(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  t.assert_true(wayland::enable_shm(srv, state, pixels));
  defer live::teardown_server(srv, rx, tx, state);

  var a = harness::Session {};
  let seat = harness::bind_pointer(t, srv, rx, tx, state, a);
  let ids = harness::map_toplevel(t, srv, rx, tx, state, a);
  let top_h = srv.find_toplevel(a.slot, ids.role_id);

  harness::motion(srv, tx, state, 0, 0);
  wayland::pointer_button(srv, tx, state, 2, 272, 1);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  xdg_req::req_toplevel_resize(a.req, ids.role_id, seat, a.press_serial, xdg::TOPLEVEL_RESIZE_EDGE_BOTTOM_RIGHT);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  t.assert_true(state.seat.drag.surface.is_set());

  // explicit cancel_toplevel_resize ends the grab so configure_toplevel_size emits the exact size
  a.clear_events();
  state.cancel_toplevel_resize(top_h);
  t.assert_true(wayland::configure_toplevel_size(srv, tx, state, top_h, 500, 400));
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_false(state.seat.drag.surface.is_set());
  t.assert_eq(1, a.toplevel_configures.len);
  t.assert_eq(500, a.toplevel_configures[0].width);
  t.assert_eq(400, a.toplevel_configures[0].height);
  t.assert_false(a.toplevel_configures[0].resizing);

  // start another resize: set_toplevel_maximized alone does not silently cancel without explicit opt-in
  wayland::pointer_button(srv, tx, state, 3, 272, 1);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  xdg_req::req_toplevel_resize(a.req, ids.role_id, seat, a.press_serial, xdg::TOPLEVEL_RESIZE_EDGE_BOTTOM_RIGHT);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  t.assert_true(state.seat.drag.surface.is_set());

  state.set_toplevel_maximized(top_h, true);
  t.assert_true(state.seat.drag.surface.is_set());
  state.cancel_toplevel_resize(top_h);
  t.assert_false(state.seat.drag.surface.is_set());
}

// Verifies deferred sizing preserves the latest requested size when the 64-entry configure ring fills.
fn test_deferred_size_after_64_configures(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  t.assert_true(wayland::enable_shm(srv, state, pixels));
  defer live::teardown_server(srv, rx, tx, state);

  var a = harness::Session {};
  let _ = harness::bind_pointer(t, srv, rx, tx, state, a);
  let ids = harness::map_toplevel(t, srv, rx, tx, state, a);
  let top_h = srv.find_toplevel(a.slot, ids.role_id);
  a.clear_events();

  // saturate the 64-entry pending configure queue without acking
  for i in 64 {
    t.assert_true(wayland::configure_toplevel_size(srv, tx, state, top_h, 100 + (i as i32), 200));
  }
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_eq(64, a.toplevel_configures.len);
  let first_serial = a.xdg_configures[0].serial;

  // 65th configure is deferred; acking one serial must flush the stored 777x555 size
  a.clear_events();
  t.assert_true(wayland::configure_toplevel_size(srv, tx, state, top_h, 777, 555));
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_eq(0, a.toplevel_configures.len);

  xdg_req::req_surface_ack_configure(a.req, ids.xdg_id, first_serial);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  t.assert_eq(1, a.toplevel_configures.len);
  t.assert_eq(777, a.toplevel_configures[0].width);
  t.assert_eq(555, a.toplevel_configures[0].height);
}

// Verifies approving maximize + sizing inside MaximizeRequest emits only one configure pair.
fn test_maximize_with_size_no_duplicate_cfg(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  t.assert_true(wayland::enable_shm(srv, state, pixels));
  defer live::teardown_server(srv, rx, tx, state);

  var a = harness::Session {};
  let _ = harness::bind_pointer(t, srv, rx, tx, state, a);
  let ids = harness::map_toplevel(t, srv, rx, tx, state, a);
  a.clear_events();

  fn approve_max_and_size(
    s: server::Server&,
    out_tx: slice_pool<u8>&,
    st: wayland::State&,
    ev: wayland::WindowEvent,
  ) {
    match ev {
      MaximizeRequest m => {
        st.set_toplevel_maximized(m.toplevel, m.want);
        let _ = wayland::configure_toplevel_size(s, out_tx, st, m.toplevel, 800, 600);
      },
      _ => {},
    }
  }

  xdg_req::req_toplevel_set_maximized(a.req, ids.role_id);
  t.assert_true(io::append_bytes(rx, srv.clients[a.slot].recv, a.req, server::RECV_BUF_CAP, server::RECV_BUF_CAP));
  a.req.clear();
  t.assert_false(wayland::drain_requests(srv, rx, tx, state, a.slot, 0, approve_max_and_size));
  t.assert_true(harness::drain_outbound(srv, tx, a));

  t.assert_eq(1, a.toplevel_configures.len);
  t.assert_true(a.toplevel_configures[0].maximized);
  t.assert_eq(800, a.toplevel_configures[0].width);
  t.assert_eq(600, a.toplevel_configures[0].height);
}

// Verifies fullscreen output validation targets wl_display on invalid IDs and normalizes retired outputs.
fn test_fullscreen_output_errors_and_retired(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  t.assert_true(wayland::enable_shm(srv, state, pixels));
  defer live::teardown_server(srv, rx, tx, state);

  // case 1: unknown output ID posts wl_display.invalid_object against object 1 (wl_display)
  var a = harness::Session {};
  let _ = harness::bind_pointer(t, srv, rx, tx, state, a);
  let ids_a = harness::map_toplevel(t, srv, rx, tx, state, a);
  a.clear_events();
  xdg_req::req_toplevel_set_fullscreen(a.req, ids_a.role_id, 9999);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  t.assert_true(a.has_error);
  t.assert_eq(wire::DISPLAY_ID, a.error_id);
  t.assert_eq(wl::DISPLAY_ERROR_INVALID_OBJECT, a.error_code);

  // case 2: retired output binding is valid and normalizes preferred output to 0
  var b = harness::Session {};
  let _ = harness::bind_pointer(t, srv, rx, tx, state, b);
  let ids_b = harness::map_toplevel(t, srv, rx, tx, state, b);
  wayland::report_output(srv, tx, state, wayland::FIRST_OUTPUT, 800, 600);
  let out_id = b.alloc_id();
  wl_req::req_registry_bind(b.req, b.registry, wayland::FIRST_OUTPUT, wl::OUTPUT_INTERFACE, wl::OUTPUT_VERSION, out_id);
  t.assert_true(io::append_bytes(rx, srv.clients[b.slot].recv, b.req, server::RECV_BUF_CAP, server::RECV_BUF_CAP));
  b.req.clear();
  t.assert_false(wayland::drain_requests(srv, rx, tx, state, b.slot));
  wayland::report_output(srv, tx, state, wayland::FIRST_OUTPUT, 0, 0);
  // discard wl_output geometry/leave/global_remove events not tracked by harness::drain_outbound
  srv.clients[b.slot].send.consume_span(srv.clients[b.slot].send.pending_bytes());
  b.clear_events();

  var seen_output: u32 = 999;

  fn capture_fullscreen(
    s: server::Server&,
    out_tx: slice_pool<u8>&,
    st: wayland::State&,
    ev: wayland::WindowEvent,
  ) {
    match ev {
      FullscreenRequest f => { seen_output = f.output; },
      _ => {},
    }
  }

  xdg_req::req_toplevel_set_fullscreen(b.req, ids_b.role_id, out_id);
  t.assert_true(io::append_bytes(rx, srv.clients[b.slot].recv, b.req, server::RECV_BUF_CAP, server::RECV_BUF_CAP));
  b.req.clear();
  t.assert_false(wayland::drain_requests(srv, rx, tx, state, b.slot, 0, capture_fullscreen));
  t.assert_true(harness::drain_outbound(srv, tx, b));
  t.assert_false(b.has_error);
  t.assert_eq(0, seen_output);
}

// Configures every tracked toplevel as an equal-width vertical strip across `state.output`.
fn configure_batch_strip(
  t: goosetest::Test&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  tracked: const ds::Handle[:],
) -> i32 {
  let slot_w = max(1, state.output.width / (tracked.len as i32));
  var x: i32 = 0;
  for win, i in tracked {
    let w = if i == tracked.len - 1 { max(1, state.output.width - x) } else { slot_w };
    t.assert_true(wayland::configure_toplevel_size(srv, tx, state, win, w, state.output.height));
    x += w;
  }
  return slot_w;
}

// Verifies batched tiling stays within send limits across a 66-window burst and handles output resize.
fn test_batched_tiling_66_burst_and_resize(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  t.assert_true(wayland::enable_shm(srv, state, pixels));
  defer live::teardown_server(srv, rx, tx, state);

  wayland::report_output(srv, tx, state, wayland::FIRST_OUTPUT, 800, 600);
  var a = harness::Session {};
  let _ = harness::bind_pointer(t, srv, rx, tx, state, a);

  let buf = harness::sized_buffer(t, srv, a, 2, 2);
  var tracked: ds::Handle[>..] = [];
  var dirty = false;

  fn record_map(s: server::Server&, out_tx: slice_pool<u8>&, st: wayland::State&, ev: wayland::WindowEvent) {
    match ev {
      Mapped m => {
        tracked.push(m.toplevel);
        dirty = true;
        st.desktop.focus = m.toplevel;
      },
      _ => {},
    }
  }

  var wl_ids: u32[>..] = [];
  for _ in 66 {
    let ids = a.create_toplevel();
    wl_req::req_surface_commit(a.req, ids.wl_id);
    t.assert_true(harness::flush(srv, rx, tx, state, a));
    let serial = a.xdg_configures[a.xdg_configures.len - 1].serial;
    xdg_req::req_surface_ack_configure(a.req, ids.xdg_id, serial);
    wl_ids.push(ids.wl_id);
  }
  a.clear_events();

  for wl_id in wl_ids {
    wl_req::req_surface_attach(a.req, wl_id, buf, 0, 0);
    wl_req::req_surface_commit(a.req, wl_id);
  }
  t.assert_true(io::append_bytes(rx, srv.clients[a.slot].recv, a.req, server::RECV_BUF_CAP, server::RECV_BUF_CAP));
  a.req.clear();
  while wayland::drain_requests(srv, rx, tx, state, a.slot, 0, record_map) {}

  t.assert_true(dirty);
  t.assert_eq(66, tracked.len);
  t.assert_false(srv.clients[a.slot].closing);

  let _ = configure_batch_strip(t, srv, tx, state, tracked);
  t.assert_false(srv.clients[a.slot].closing);
  t.assert_true(srv.clients[a.slot].send.pending_bytes() < server::SEND_LIMIT);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_eq(66, a.toplevel_configures.len);
  t.assert_eq(600, a.toplevel_configures[0].height);

  // resize output to 1200x900 and verify a second batched pass re-configures all 66 windows cleanly
  a.clear_events();
  wayland::report_output(srv, tx, state, wayland::FIRST_OUTPUT, 1200, 900);
  let next_w = configure_batch_strip(t, srv, tx, state, tracked);
  t.assert_false(srv.clients[a.slot].closing);
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_eq(66, a.toplevel_configures.len);
  t.assert_eq(900, a.toplevel_configures[0].height);
  t.assert_eq(next_w, a.toplevel_configures[0].width);
}
