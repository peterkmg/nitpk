// Wire transactions for private SHM content and xdg toplevel mapping.
namespace mapping_test;

import slice_pool;

import goosetest;
import native.linux;
import src.platform.os;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.server.lifecycle;
import src.server.objects;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.harness.harness;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

fn test_replace_pending_and_committed_content(t: goosetest::Test&) {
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

  let fd, _ = os_fd::make_backing_file(t, 64, false);
  defer platform::close_fd(fd);
  let pool = harness::stage_shm_pool(t, srv, s, fd);
  let argb = s.stage_shm_buffer(pool, wl::SHM_FORMAT_ARGB8888);
  let xrgb = s.stage_shm_buffer(pool, wl::SHM_FORMAT_XRGB8888);
  let top, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, s);
  t.assert_false(state.surfaces.items[0].image.is_set());
  t.assert_eq(1, state.surfaces.items[0].commit_seq);

  xdg_req::req_surface_ack_configure(s.req, top.xdg_id, serial);
  xdg_req::req_surface_set_window_geometry(s.req, top.xdg_id, -1, 1, 6, 8);
  wl_req::req_surface_attach(s.req, top.wl_id, argb, 5, 6);
  wl_req::req_surface_attach(s.req, top.wl_id, xrgb, -1, 2);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(0, state.shm_images.live);
  t.assert_eq(0, s.released_buffers.len);

  var source: u8[16] = [0x55; 16];
  t.assert_true(platform::pwrite_all(fd, source, 0));
  wl_req::req_surface_commit(s.req, top.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  let first = state.surfaces.items[0].image;
  t.assert_eq(wayland::ShmFormat.Xrgb8888, state.view_shm_image(first).format);
  t.assert_eq(1, s.released_buffers.len);
  t.assert_eq(xrgb, s.released_buffers[0]);
  t.assert_eq(-1, state.surfaces.items[0].offset_x);
  t.assert_eq(2, state.surfaces.items[0].offset_y);
  t.assert_eq(2, state.xdg_surfaces.items[0].current_geometry.width);
  t.assert_eq(1, state.xdg_surfaces.items[0].current_geometry.height);
  t.assert_eq(serial, state.xdg_surfaces.items[0].current_configure.serial);

  var overwrite: u8[16] = [0x88; 16];
  t.assert_true(platform::pwrite_all(fd, overwrite, 0));
  wl_req::req_buffer_destroy(s.req, xrgb);
  wl_req::req_surface_commit(s.req, top.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_true(first.same_handle(state.surfaces.items[0].image));
  t.assert_true(state.view_shm_image(first).bytes == source);
  t.assert_eq(-1, state.surfaces.items[0].offset_x);
  t.assert_eq(2, state.surfaces.items[0].offset_y);
  t.assert_eq(1, s.released_buffers.len);
  t.assert_eq(16, state.shm.total_copied_bytes);

  wl_req::req_surface_attach(s.req, top.wl_id, argb, 0, 0);
  wl_req::req_surface_commit(s.req, top.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  let view = state.view_shm_image(state.surfaces.items[0].image);
  t.assert_eq(wayland::ShmFormat.Argb8888, view.format);
  t.assert_true(view.bytes == overwrite);
  t.assert_false(state.view_shm_image(first).valid);
  t.assert_eq(4, state.surfaces.items[0].commit_seq);
  t.assert_eq(2, s.released_buffers.len);
  t.assert_eq(argb, s.released_buffers[1]);
  t.assert_eq(16, state.shm.total_copy_bytes);
  t.assert_eq(32, state.shm.total_copied_bytes);
  harness::close_session(t, srv, rx, tx, state, s);
}

// Checks the middle role after its children were reparented.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `state` — Protocol state for the three mapped toplevels after unmapping the middle one.
fn assert_role_reset(t: goosetest::Test&, state: wayland::State&) {
  t.assert_false(state.toplevels.items[1].parent.is_set());
  t.assert_eq(0, state.toplevels.items[1].current_limits.minimum.width);
  t.assert_eq(0, state.toplevels.items[1].pending_limits.minimum.width);
  t.assert_eq(0, state.xdg_surfaces.items[1].acked_configure.serial);
  t.assert_eq(0, state.xdg_surfaces.items[1].pending_configures.len);
  t.assert_eq(0, state.xdg_surfaces.items[1].current_geometry.width);
  t.assert_eq(2, state.shm_images.live);
}

fn test_unmap_resets_role_and_reparents_children(t: goosetest::Test&) {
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

  let root_top = harness::map_toplevel(t, srv, rx, tx, state, s);
  let parent = harness::map_toplevel(t, srv, rx, tx, state, s);
  let child = harness::map_toplevel(t, srv, rx, tx, state, s);
  let buffer = s.released_buffers[1];
  let role, ok = wayland::resolve_object(srv, state, s.slot, parent.role_id, wayland::ObjectKind.XdgToplevel);
  t.assert_true(ok);
  xdg_req::req_toplevel_set_parent(s.req, parent.role_id, root_top.role_id);
  xdg_req::req_toplevel_set_parent(s.req, child.role_id, parent.role_id);
  xdg_req::req_toplevel_set_min_size(s.req, parent.role_id, 1, 1);
  xdg_req::req_toplevel_set_fullscreen(s.req, parent.role_id, 0);
  xdg_req::req_toplevel_set_maximized(s.req, parent.role_id);
  wl_req::req_surface_commit(s.req, parent.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  let ancestor = state.toplevels.items[1].parent;
  t.assert_true(ancestor.is_set());
  t.assert_true(role.same_handle(state.toplevels.items[2].parent));
  let stale, found = s.latest_configure_serial(parent.xdg_id);
  t.assert_true(found);

  s.clear_events();
  wl_req::req_surface_attach(s.req, parent.wl_id, 0, 0, 0);
  wl_req::req_surface_commit(s.req, parent.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(0, s.xdg_configures.len);
  t.assert_false(state.is_toplevel_mapped(role));
  t.assert_true(ancestor.same_handle(state.toplevels.items[2].parent));
  assert_role_reset(t, state);

  xdg_req::req_toplevel_set_parent(s.req, child.role_id, parent.role_id);
  wl_req::req_surface_commit(s.req, parent.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_false(state.toplevels.items[2].parent.is_set());
  t.assert_eq(1, s.xdg_configures.len);
  let fresh = s.xdg_configures[0].serial;
  t.assert_ne(stale, fresh);
  t.assert_false(s.toplevel_configures[0].maximized);
  t.assert_false(s.toplevel_configures[0].fullscreen);

  xdg_req::req_surface_ack_configure(s.req, parent.xdg_id, fresh);
  wl_req::req_surface_attach(s.req, parent.wl_id, buffer, 0, 0);
  wl_req::req_surface_commit(s.req, parent.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_true(state.is_toplevel_mapped(role));
  t.assert_false(state.toplevels.items[2].parent.is_set());
  t.assert_eq(3, state.shm_images.live);

  xdg_req::req_surface_ack_configure(s.req, parent.xdg_id, stale);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  harness::assert_error(t, srv, s, parent.xdg_id, xdg::SURFACE_ERROR_INVALID_SERIAL);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_dead_pending_buffer_cannot_target_reused_id(t: goosetest::Test&) {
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

  let top = harness::map_toplevel(t, srv, rx, tx, state, s);
  let image = state.surfaces.items[0].image;
  let fd, _ = os_fd::make_backing_file(t, 64, false);
  defer platform::close_fd(fd);
  let pool = harness::stage_shm_pool(t, srv, s, fd);
  let dead = s.stage_shm_buffer(pool, wl::SHM_FORMAT_ARGB8888);
  s.clear_events();
  wl_req::req_surface_attach(s.req, top.wl_id, dead, 0, 0);
  wl_req::req_buffer_destroy(s.req, dead);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(dead, s.deleted_ids[0]);

  let _ = s.stage_shm_buffer(pool, wl::SHM_FORMAT_XRGB8888, dead);
  wl_req::req_surface_commit(s.req, top.wl_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_eq(0, s.released_buffers.len);
  t.assert_true(image.same_handle(state.surfaces.items[0].image));
  t.assert_eq(16, state.shm.total_copied_bytes);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_remap_leaves_child_unparented(t: goosetest::Test&) {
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

  let parent = harness::map_toplevel(t, srv, rx, tx, state, s);
  let child = harness::map_toplevel(t, srv, rx, tx, state, s);
  let buffer = s.released_buffers[0];
  xdg_req::req_toplevel_set_parent(s.req, child.role_id, parent.role_id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  t.assert_true(state.toplevels.items[1].parent.is_set());

  s.clear_events();
  let cb = s.alloc_id();
  s.track(cb, harness::TrackKind.Callback);
  wl_req::req_surface_frame(s.req, parent.wl_id, cb);
  wl_req::req_surface_attach(s.req, parent.wl_id, buffer, 0, 0);
  wl_req::req_surface_attach(s.req, parent.wl_id, 0, 0, 0);
  wl_req::req_surface_commit(s.req, parent.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_false(state.toplevels.items[1].parent.is_set());
  t.assert_eq(0, s.released_buffers.len);
  t.assert_false(wayland::has_repaint_batches(srv, state));
  t.assert_eq(0, wayland::deliver_repaint_batches(srv, tx, state, 10));

  wl_req::req_surface_commit(s.req, parent.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_eq(1, s.xdg_configures.len);
  xdg_req::req_surface_ack_configure(s.req, parent.xdg_id, s.xdg_configures[0].serial);
  wl_req::req_surface_attach(s.req, parent.wl_id, buffer, 0, 0);
  wl_req::req_surface_commit(s.req, parent.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  t.assert_false(state.toplevels.items[1].parent.is_set());
  t.assert_eq(1, s.released_buffers.len);
  t.assert_eq(1, wayland::deliver_repaint_batches(srv, tx, state, 20));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(1, s.done_callbacks.len);
  t.assert_eq(cb, s.done_callbacks[0]);
  harness::close_session(t, srv, rx, tx, state, s);
}
