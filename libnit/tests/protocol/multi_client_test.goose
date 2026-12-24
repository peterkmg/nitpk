// Multi-client protocol isolation, pacing fairness, slot reuse, and popup stack lifecycle tests.
namespace multi_client_test;

import slice_pool;

import goosetest;
import native.linux;
import src.geom.geom;
import src.platform.os;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.reactor.event_loop;
import src.reactor.scheduler;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.harness.harness;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

// Stages a 2x2 XRGB8888 buffer filled with `fill` into `s` and returns the buffer ID.
fn stage_filled_buffer(t: goosetest::Test&, srv: server::Server&, s: harness::Session&, fill: u8) -> u32 {
  let fd, _ = os_fd::make_backing_file(t, 64, false);
  defer platform::close_fd(fd);
  var pattern: u8[16] = [fill; 16];
  t.assert_true(platform::pwrite_all(fd, pattern, 0));

  let pool = harness::stage_shm_pool(t, srv, s, fd);
  return s.stage_shm_buffer(pool, wl::SHM_FORMAT_XRGB8888);
}

// Maps a configured toplevel for `s` using `buf` and asserts no protocol error occurred.
fn map_with_buffer(
  t: goosetest::Test&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  s: harness::Session&,
) -> harness::SurfaceIds {
  let buf = stage_filled_buffer(t, srv, s, if s.slot == 0 { 0x2A } else { 0x7B });
  let ids, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, s);
  xdg_req::req_surface_ack_configure(s.req, ids.xdg_id, serial);
  wl_req::req_surface_attach(s.req, ids.wl_id, buf, 0, 0);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_false(s.has_error);
  return ids;
}

fn test_multi_client_object_and_error_isolation(t: goosetest::Test&) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;

  var a = harness::Session {};
  var b = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, a);
  harness::open_session(t, srv, rx, tx, state, b);
  defer {
    wayland::disconnect_client(srv, rx, tx, state, a.slot);
    wayland::disconnect_client(srv, rx, tx, state, b.slot);
  }

  // both clients allocate identical wire IDs for pools, buffers, surfaces, and regions
  let top_a = map_with_buffer(t, srv, rx, tx, state, a);
  let top_b = map_with_buffer(t, srv, rx, tx, state, b);
  t.assert_eq(top_a.wl_id, top_b.wl_id);
  t.assert_eq(top_a.xdg_id, top_b.xdg_id);
  t.assert_eq(top_a.role_id, top_b.role_id);

  let reg_a = a.alloc_id();
  let reg_b = b.alloc_id();
  wl_req::req_compositor_create_region(a.req, a.compositor, reg_a);
  wl_req::req_region_add(a.req, reg_a, 0, 0, 4, 4);
  wl_req::req_surface_set_opaque_region(a.req, top_a.wl_id, reg_a);
  let cb_a = a.commit_frame(top_a.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, a));

  wl_req::req_compositor_create_region(b.req, b.compositor, reg_b);
  wl_req::req_region_add(b.req, reg_b, 0, 0, 2, 2);
  wl_req::req_surface_set_opaque_region(b.req, top_b.wl_id, reg_b);
  let cb_b = b.commit_frame(top_b.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, b));
  b.clear_events();

  // client A triggers a fatal protocol error and disconnects
  xdg_req::req_surface_set_window_geometry(a.req, top_a.xdg_id, 0, 0, 0, 10);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  harness::assert_error(t, srv, a, top_a.xdg_id, xdg::SURFACE_ERROR_INVALID_SIZE);
  wayland::disconnect_client(srv, rx, tx, state, a.slot);

  // client B's image bytes, opaque region, and committed frame callback remain intact
  t.assert_eq(1, srv.live_clients);
  t.assert_eq(1, state.shm_images.live);
  t.assert_eq(1, state.frame_batches.live);
  t.assert_eq(1, state.regions.live);

  let surf_b = harness::resolve_surface(t, srv, state, b.slot, top_b.wl_id);
  var expected_b: u8[16] = [0x7B; 16];
  t.assert_true(state.view_shm_image(state.surfaces.items[surf_b.slot].image).bytes == expected_b);
  t.assert_true(state.surfaces.items[surf_b.slot].current.opaque.region_contains(1, 1));
  t.assert_false(state.surfaces.items[surf_b.slot].current.opaque.region_contains(3, 3));

  t.assert_eq(1, wayland::deliver_repaint_batches(srv, tx, state, 77));
  t.assert_true(harness::drain_outbound(srv, tx, b));
  t.assert_eq(1, b.done_callbacks.len);
  t.assert_eq(cb_b, b.done_callbacks[0]);
  t.assert_ne(cb_a, 0);
  t.assert_true(harness::sync(srv, rx, tx, state, b));

  harness::close_session(t, srv, rx, tx, state, b);
}

// Verifies client C reuses disconnected client A's slot and surface slot with fresh visibility.
fn assert_reused_client_slot_visible(
  t: goosetest::Test&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: reactor::Loop&,
) -> i32, ds::Handle {
  var c = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, c);
  defer wayland::disconnect_client(srv, rx, tx, state, c.slot);

  let surf_c = c.create_surface();
  let cb_c = c.commit_frame(surf_c);
  t.assert_true(harness::flush(srv, rx, tx, state, c));
  let hc = harness::resolve_surface(t, srv, state, c.slot, surf_c);
  t.assert_true(state.is_surface_visible(hc));

  t.assert_eq(10, reactor::poll_timeout_ms(srv, state, rt));
  srv.advance_clock(10_000_000);
  t.assert_true(reactor::tick(srv, rx, tx, state, rt));
  t.assert_true(harness::drain_outbound(srv, tx, c));
  t.assert_eq(1, c.done_callbacks.len);
  t.assert_eq(cb_c, c.done_callbacks[0]);
  t.assert_eq(0, state.frame_batches.live);
  return c.slot, hc;
}

fn test_multi_client_pacing_and_slot_reuse(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var state = wayland::State {};
  var rt = reactor::Loop { frame_interval_ns: 10_000_000, .. };
  srv.set_manual_clock(1_000_000_000);

  var a = harness::Session {};
  var b = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, a);
  harness::open_session(t, srv, rx, tx, state, b);
  defer {
    wayland::disconnect_client(srv, rx, tx, state, a.slot);
    wayland::disconnect_client(srv, rx, tx, state, b.slot);
  }

  let surf_a = a.create_surface();
  let surf_b = b.create_surface();
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  t.assert_true(harness::flush(srv, rx, tx, state, b));

  // hide client A's surface while client B stays visible
  let ha = harness::resolve_surface(t, srv, state, a.slot, surf_a);
  t.assert_true(state.set_surface_visible(ha, false));

  let _ = a.commit_frame(surf_a);
  let cb_b = b.commit_frame(surf_b);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  t.assert_true(harness::flush(srv, rx, tx, state, b));
  a.clear_events();
  b.clear_events();

  t.assert_eq(10, reactor::poll_timeout_ms(srv, state, rt));
  srv.advance_clock(10_000_000);
  t.assert_true(reactor::tick(srv, rx, tx, state, rt));
  t.assert_true(harness::drain_outbound(srv, tx, a));
  t.assert_true(harness::drain_outbound(srv, tx, b));

  // only visible client B receives its callback; hidden client A stays held
  t.assert_eq(0, a.done_callbacks.len);
  t.assert_eq(1, b.done_callbacks.len);
  t.assert_eq(cb_b, b.done_callbacks[0]);
  t.assert_eq(1, state.frame_batches.live);

  let slot_a = a.slot;
  let gen_a = srv.clients[slot_a].gen;
  wayland::disconnect_client(srv, rx, tx, state, slot_a);
  t.assert_eq(0, state.frame_batches.live);

  let slot_c, hc = assert_reused_client_slot_visible(t, srv, rx, tx, state, rt);
  t.assert_eq(slot_a, slot_c);
  t.assert_ne(gen_a, srv.clients[slot_c].gen);
  t.assert_eq(ha.slot, hc.slot);
  t.assert_ne(ha.gen, hc.gen);
}

fn test_multi_client_serials_and_popup_stack(t: goosetest::Test&) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;

  var a = harness::Session {};
  var b = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, a);
  harness::open_session(t, srv, rx, tx, state, b);
  defer {
    wayland::disconnect_client(srv, rx, tx, state, a.slot);
    wayland::disconnect_client(srv, rx, tx, state, b.slot);
  }

  let top_a, ser_a = harness::create_configured_toplevel(t, srv, rx, tx, state, a);
  let top_b, ser_b = harness::create_configured_toplevel(t, srv, rx, tx, state, b);
  t.assert_ne(ser_a, ser_b);

  // client A cannot ack client B's configure serial
  xdg_req::req_surface_ack_configure(a.req, top_a.xdg_id, ser_b);
  t.assert_true(harness::flush(srv, rx, tx, state, a));
  harness::assert_error(t, srv, a, top_a.xdg_id, xdg::SURFACE_ERROR_INVALID_SERIAL);
  wayland::disconnect_client(srv, rx, tx, state, a.slot);

  // client B acks its own serial, builds a 2-level popup stack, and tears it down topmost-first
  b.clear_events();
  xdg_req::req_surface_ack_configure(b.req, top_b.xdg_id, ser_b);
  wl_req::req_surface_commit(b.req, top_b.wl_id);

  var pop1 = b.create_xdg_surface();
  var pop2 = b.create_xdg_surface();
  b.attach_popup(pop1, top_b.xdg_id, harness::PopupSpec { width: 60, height: 40, .. });
  b.attach_popup(pop2, pop1.xdg_id, harness::PopupSpec { width: 30, height: 20, .. });
  wl_req::req_surface_commit(b.req, pop1.wl_id);
  wl_req::req_surface_commit(b.req, pop2.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, b));
  t.assert_eq(2, state.popups.live);
  t.assert_eq(2, b.popup_configures.len);

  // destroy topmost popup2 first, then parent popup1
  b.clear_events();
  xdg_req::req_popup_destroy(b.req, pop2.role_id);
  xdg_req::req_surface_destroy(b.req, pop2.xdg_id);
  wl_req::req_surface_destroy(b.req, pop2.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, b));
  t.assert_eq(1, state.popups.live);

  xdg_req::req_popup_destroy(b.req, pop1.role_id);
  xdg_req::req_surface_destroy(b.req, pop1.xdg_id);
  wl_req::req_surface_destroy(b.req, pop1.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, b));
  t.assert_eq(0, state.popups.live);

  harness::close_session(t, srv, rx, tx, state, b);
}
