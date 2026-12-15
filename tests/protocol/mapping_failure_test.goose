// Error handling and late completion across xdg and SHM resource lifetimes.
namespace mapping_failure_test;

import slice_pool;

import goosetest;
import native.linux;
import src.core.dispatch;
import src.core.state;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.scene.latch;
import src.wire.objects;
import src.wire.server;
import tests.common.harness.harness;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

fn test_reject_buffer_before_configure_ack(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  let fd, _ = os_fd::make_backing_file(t, 64, false);
  defer linux::close_fd(fd);

  for phase in 3 {
    var s = harness::Session {};
    harness::open_session(t, srv, rx, tx, state, s);
    defer core::disconnect_client(srv, rx, tx, state, s.slot);
    let pool = harness::stage_shm_pool(t, srv, s, fd);
    let buffer = harness::stage_shm_buffer(s, pool, wl::SHM_FORMAT_XRGB8888);
    let top = harness::create_toplevel(s);
    if phase > 0 {
      wl_req::req_surface_commit(s.req, top.wl_id);
      t.assert_true(harness::flush(srv, rx, tx, state, s));
    }
    if phase == 2 {
      xdg_req::req_surface_ack_configure(s.req, top.xdg_id, s.xdg_configures[0].serial);
      wl_req::req_surface_attach(s.req, top.wl_id, buffer, 0, 0);
      wl_req::req_surface_commit(s.req, top.wl_id);
      wl_req::req_surface_attach(s.req, top.wl_id, 0, 0, 0);
      wl_req::req_surface_commit(s.req, top.wl_id);
      t.assert_true(harness::sync(srv, rx, tx, state, s));
      harness::clear_events(s);
    }

    wl_req::req_surface_attach(s.req, top.wl_id, buffer, 0, 0);
    t.assert_true(harness::flush(srv, rx, tx, state, s));
    harness::assert_error(t, srv, s, top.xdg_id, xdg::SURFACE_ERROR_UNCONFIGURED_BUFFER);
    t.assert_eq(0, state.live_shm_images);
    t.assert_eq(0, s.released_buffers.len);
    harness::close_session(t, srv, rx, tx, state, s);
  }
}

fn test_reject_xdg_on_buffered_surface(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  let fd, _ = os_fd::make_backing_file(t, 64, false);
  defer linux::close_fd(fd);

  for phase in 2 {
    var s = harness::Session {};
    harness::open_session(t, srv, rx, tx, state, s);
    defer core::disconnect_client(srv, rx, tx, state, s.slot);
    let pool = harness::stage_shm_pool(t, srv, s, fd);
    let buffer = harness::stage_shm_buffer(s, pool, wl::SHM_FORMAT_XRGB8888);
    let surface = harness::alloc_id(s);
    let shell = harness::alloc_id(s);
    wl_req::req_compositor_create_surface(s.req, s.compositor, surface);
    wl_req::req_surface_attach(s.req, surface, buffer, 0, 0);
    if phase == 1 { wl_req::req_surface_commit(s.req, surface); }

    xdg_req::req_wm_base_get_xdg_surface(s.req, s.wm_base, shell, surface);
    t.assert_true(harness::flush(srv, rx, tx, state, s));
    harness::assert_error(t, srv, s, s.wm_base, xdg::WM_BASE_ERROR_INVALID_SURFACE_STATE);
    t.assert_eq(0, state.live_xdg_surfaces);
    t.assert_eq(phase, s.released_buffers.len);
    harness::close_session(t, srv, rx, tx, state, s);
  }
}

fn test_failed_replacement_preserves_revision(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;

  for phase in 3 {
    var s = harness::Session {};
    harness::open_session(t, srv, rx, tx, state, s);
    defer core::disconnect_client(srv, rx, tx, state, s.slot);
    let top = harness::map_toplevel(t, srv, rx, tx, state, s);
    let copied = state.shm.total_copied_bytes;
    let image = state.surfaces[0].image;
    let fd, _ = os_fd::make_backing_file(t, 64, false);
    defer linux::close_fd(fd);
    let pool = harness::stage_shm_pool(t, srv, s, fd);
    let next_buffer = harness::stage_shm_buffer(s, pool, wl::SHM_FORMAT_ARGB8888);
    xdg_req::req_toplevel_set_maximized(s.req, top.role_id);
    wl_req::req_surface_attach(s.req, top.wl_id, next_buffer, 3, 5);
    t.assert_true(harness::sync(srv, rx, tx, state, s));
    let serial, ok = harness::latest_configure_serial(s, top.xdg_id);
    t.assert_true(ok);
    harness::clear_events(s);

    if phase == 0 { t.assert_eq(0, linux::ftruncate(fd, 4)); }
    if phase == 1 { state.shm.limits.max_images = 1; }
    let left: i32 = if phase == 2 { 10 } else { 0 };
    xdg_req::req_surface_ack_configure(s.req, top.xdg_id, serial);
    xdg_req::req_surface_set_window_geometry(s.req, top.xdg_id, left, 0, 1, 1);
    wl_req::req_surface_damage(s.req, top.wl_id, 0, 0, 1, 1);
    let cb = harness::alloc_id(s);
    harness::track(s, cb, harness::TrackKind.Callback);
    wl_req::req_surface_frame(s.req, top.wl_id, cb);
    wl_req::req_surface_commit(s.req, top.wl_id);
    t.assert_true(harness::flush(srv, rx, tx, state, s));

    if phase == 0 {
      harness::assert_error(t, srv, s, next_buffer, wl::SHM_ERROR_INVALID_FD);
    } else if phase == 1 {
      harness::assert_error(t, srv, s, wire::DISPLAY_ID, wl::DISPLAY_ERROR_NO_MEMORY);
      state.shm.limits = core::ShmLimits {};
    } else {
      harness::assert_error(t, srv, s, top.xdg_id, xdg::SURFACE_ERROR_INVALID_SIZE);
    }
    t.assert_eq(0, s.released_buffers.len);
    t.assert_eq(copied, state.shm.total_copied_bytes);
    t.assert_eq(2, state.surfaces[0].commit_seq);
    t.assert_true(core::same_handle(image, state.surfaces[0].image));
    t.assert_true(core::view_shm_image(state, image).valid);
    t.assert_eq(0, state.surfaces[0].current.damage.rect_count);
    t.assert_eq(0, state.surfaces[0].offset_x);
    t.assert_eq(2, state.xdg_surfaces[0].current_geometry.width);
    t.assert_ne(serial, state.xdg_surfaces[0].current_configure.serial);
    t.assert_eq(0, state.live_frame_batches);
    t.assert_eq(1, state.live_shm_images);
    t.assert_eq(16, state.shm.total_copy_bytes);
    harness::close_session(t, srv, rx, tx, state, s);
    t.assert_eq(0, state.shm.live_fds);
    t.assert_eq(0, state.shm.total_copy_bytes);
  }
}

fn test_delayed_reader_after_surface_destroy(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let top = harness::map_toplevel(t, srv, rx, tx, state, s);
  let buffer = s.released_buffers[0];
  let source, live = core::resolve_object(srv, state, s.slot, buffer, core::ObjectKind.Buffer);
  t.assert_true(live);
  let surface = core::make_handle(0, state.surfaces[0].gen);
  let empty = scene::Snapshot {};
  t.assert_true(core::set_surface_visible(state, surface, false));
  t.assert_false(core::is_set(scene::latch(state, surface, empty).image));
  t.assert_true(core::set_surface_visible(state, surface, true));

  let snapshot = scene::latch(state, surface, empty);
  let image = snapshot.image;
  t.assert_true(core::same_handle(image, state.surfaces[0].image));
  t.assert_eq(2, snapshot.commit);
  t.assert_false(core::is_set(scene::latch(state, surface, snapshot).image));

  let callback = harness::alloc_id(s);
  harness::track(s, callback, harness::TrackKind.Callback);
  wl_req::req_surface_frame(s.req, top.wl_id, callback);
  wl_req::req_surface_commit(s.req, top.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  let batch = state.surfaces[0].first_batch;
  t.assert_true(core::detach_frame_batch(state, batch));

  harness::clear_events(s);
  wl_req::req_buffer_destroy(s.req, buffer);
  xdg_req::req_toplevel_destroy(s.req, top.role_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));
  t.assert_false(core::is_set(state.surfaces[0].image));
  t.assert_false(core::has_repaint_batches(srv, state));
  t.assert_eq(1, state.shm_images[image.slot].ref_count);
  xdg_req::req_surface_destroy(s.req, top.xdg_id);
  wl_req::req_surface_destroy(s.req, top.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  t.assert_eq(2, snapshot.commit);
  t.assert_false(core::is_set(scene::latch(state, surface, empty).image));
  t.assert_false(core::send_shm_buffer_release(srv, tx, state, source));
  t.assert_eq(core::FrameDelivery.Stale, core::complete_frame_batch(srv, tx, state, batch, 17));
  t.assert_true(harness::drain_outbound(srv, tx, s));
  t.assert_eq(0, s.done_callbacks.len);
  t.assert_eq(0, s.released_buffers.len);
  t.assert_true(core::view_shm_image(state, image).valid);
  t.assert_true(core::release_shm_image(state, image));
  t.assert_eq(0, state.shm.total_copy_bytes);
  harness::close_session(t, srv, rx, tx, state, s);
}

fn test_callback_limit_rolls_back_private_copy(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  var s = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let top = harness::map_toplevel(t, srv, rx, tx, state, s);
  let buffer = s.released_buffers[0];
  let image = state.surfaces[0].image;
  for _ in core::MAX_SURFACE_FRAME_BATCHES {
    wl_req::req_surface_frame(s.req, top.wl_id, harness::alloc_id(s));
    wl_req::req_surface_commit(s.req, top.wl_id);
  }
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  let revision = state.surfaces[0].commit_seq;
  harness::clear_events(s);

  wl_req::req_surface_frame(s.req, top.wl_id, harness::alloc_id(s));
  wl_req::req_surface_attach(s.req, top.wl_id, buffer, 0, 0);
  wl_req::req_surface_commit(s.req, top.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, s));

  harness::assert_error(t, srv, s, top.wl_id, wl::DISPLAY_ERROR_NO_MEMORY);
  t.assert_eq(revision, state.surfaces[0].commit_seq);
  t.assert_true(core::same_handle(image, state.surfaces[0].image));
  t.assert_eq(core::MAX_SURFACE_FRAME_BATCHES, state.live_frame_batches);
  t.assert_eq(0, s.released_buffers.len);
  t.assert_eq(1, state.live_shm_images);
  t.assert_eq(32, state.shm.total_copied_bytes);
  t.assert_eq(16, state.shm.total_copy_bytes);
  harness::close_session(t, srv, rx, tx, state, s);
}
