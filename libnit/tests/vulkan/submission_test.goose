// Queue rejection, shared texture readers and delayed completion across target reuse.
namespace submission_test;

import slice_pool;

import goosetest;
import native.linux;
import native.vulkan;
import src.log.log;
import src.platform.os;
import src.proto.wayland;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.harness.harness;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;
import tests.common.submissions;
import tests.common.vulkan;

namespace vk = vulkan;

// Rejects the recorded command buffer before the queue can consume it.
//
// **Parameters**
//
// - `t` — Test assertions.
// - `device` — Open device.
// - `state` — Current surface state.
// - `out` — Output to keep available for retry.
// - `surface` — Selected generation.
fn reject_frame(
  t: goosetest::Test&,
  device: const render::Device&,
  state: wayland::State&,
  out: vk_fixture::Offscreen&,
  surface: ds::Handle,
) {
  let rejected = {
    let level = log::get_level();
    defer log::set_level(level);
    log::set_level(log::Level.Off);
    vk_fixture::redraw(device, state, out, surface) {
      queue,
      cmd,
      fence,
      signal => -1 as i32
    }
  };

  t.assert_eq(vk_fixture::Redraw.Failed, rejected);
}

fn test_rejected_submission_keeps_content(t: goosetest::Test&) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  var session = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, session);
  defer wayland::disconnect_client(srv, rx, tx, state, session.slot);
  let _ = harness::map_toplevel(t, srv, rx, tx, state, session);
  let surface = ds::Handle { slot: 0, gen: state.surfaces.items[0].gen };
  let image = state.surfaces.items[0].image;

  var device = render::Device {};
  t.assert_true(device.open_device_with());
  defer device.close_device();
  var out = vk_fixture::Offscreen {};
  t.assert_false(vk_fixture::open_offscreen(device, out, 0, 2));
  t.assert_eq(0, out.pipeline.handle);
  t.assert_true(vk_fixture::open_offscreen(device, out, 2, 2));
  defer vk_fixture::close_offscreen(device, state, out);

  reject_frame(t, device, state, out, surface);
  t.assert_eq(1, out.latched);
  t.assert_eq(0, out.submitted);
  t.assert_eq(0, out.last.commit);
  t.assert_eq(1, state.shm_images.items[image.slot].ref_count);
  for &sample in out.samples {
    t.assert_eq(0, sample.readers);
    t.assert_eq(0, sample.texture.image);
  }

  t.assert_eq(vk_fixture::Redraw.Submitted, vk_fixture::redraw(device, state, out, surface, vk::submit));
  t.assert_eq(2, out.slots[0].pending.latch);
  t.assert_eq(1, out.slots[0].pending.id);
  t.assert_eq(vk_fixture::Redraw.Unchanged, vk_fixture::redraw(device, state, out, surface, vk::submit));
  t.assert_eq(2, state.shm_images.items[image.slot].ref_count);
  t.assert_true(vk_fixture::close_offscreen(device, state, out));
  t.assert_eq(1, state.shm_images.items[image.slot].ref_count);
  t.assert_eq(1, out.retired);
  t.assert_eq(0, out.slots[0].target.image);
}

fn test_shared_readers_and_late_completion(t: goosetest::Test&) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  var session = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, session);
  defer wayland::disconnect_client(srv, rx, tx, state, session.slot);
  let ids = harness::map_toplevel(t, srv, rx, tx, state, session);
  let surface = ds::Handle { slot: 0, gen: state.surfaces.items[0].gen };
  let image = state.surfaces.items[0].image;

  var device = render::Device {};
  t.assert_true(device.open_device_with());
  defer device.close_device();
  var out = vk_fixture::Offscreen {};
  t.assert_true(vk_fixture::open_offscreen(device, out, 2, 2));
  defer vk_fixture::close_offscreen(device, state, out);

  t.assert_eq(vk_fixture::Redraw.Submitted, vk_fixture::redraw(device, state, out, surface, vk::submit));
  let sample = out.slots[0].pending.sample;
  let target = out.slots[0].target.image;
  t.assert_ne(0, out.slots[0].pending.upload.buffer);
  for turn in 3 {
    wl_req::req_surface_commit(session.req, ids.wl_id);
    t.assert_true(harness::flush(srv, rx, tx, state, session));
    let result = vk_fixture::redraw(device, state, out, surface, vk::submit);
    t.assert_eq(if turn == 0 { vk_fixture::Redraw.Submitted } else { vk_fixture::Redraw.Busy }, result);
  }

  t.assert_eq(2, out.latched);
  t.assert_eq(3, out.last.commit);
  t.assert_eq(sample, out.slots[1].pending.sample);
  t.assert_eq(0, out.slots[1].pending.upload.buffer);
  t.assert_eq(2, out.samples[sample].readers);
  t.assert_eq(3, state.shm_images.items[image.slot].ref_count);

  let first = vk_fixture::retire_submission(device, state, out, 1, vk::WAIT_FOREVER);
  t.assert_eq(vk_fixture::Retirement.Retired, first);
  t.assert_ne(0, out.samples[sample].texture.image);
  t.assert_eq(0, out.slots[0].pending.upload.buffer);
  t.assert_eq(vk_fixture::Redraw.Submitted, vk_fixture::redraw(device, state, out, surface, vk::submit));
  t.assert_eq(target, out.slots[0].target.image);
  t.assert_eq(5, out.slots[0].pending.snapshot.commit);

  t.assert_eq(vk_fixture::Retirement.Stale, vk_fixture::retire_submission(device, state, out, 1, 0));
  t.assert_eq(3, out.slots[0].pending.id);
  t.assert_eq(2, out.samples[sample].readers);
  t.assert_eq(3, state.shm_images.items[image.slot].ref_count);
  let third = vk_fixture::retire_submission(device, state, out, 3, vk::WAIT_FOREVER);
  t.assert_eq(vk_fixture::Retirement.Retired, third);
  t.assert_eq(vk_fixture::Retirement.Stale, vk_fixture::retire_submission(device, state, out, 3, 0));
  t.assert_eq(1, out.samples[sample].readers);
  t.assert_eq(2, state.shm_images.items[image.slot].ref_count);
  t.assert_true(vk_fixture::close_offscreen(device, state, out));
  t.assert_eq(1, state.shm_images.items[image.slot].ref_count);
  t.assert_eq(3, out.retired);
}

fn test_partial_retry_retains_both_deltas(t: goosetest::Test&) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  var session = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, session);
  defer wayland::disconnect_client(srv, rx, tx, state, session.slot);

  let fd, _ = os_fd::make_backing_file(t, 64, false);
  defer platform::close_fd(fd);
  let pool = harness::stage_shm_pool(t, srv, session, fd);
  let buffer = session.stage_shm_buffer(pool, wl::SHM_FORMAT_XRGB8888);
  let ids, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, session);
  xdg_req::req_surface_ack_configure(session.req, ids.xdg_id, serial);
  let surface = ds::Handle { slot: 0, gen: state.surfaces.items[0].gen };

  var device = render::Device {};
  t.assert_true(device.open_device_with());
  defer device.close_device();
  var out = vk_fixture::Offscreen {};
  t.assert_true(vk_fixture::open_offscreen(device, out, 2, 2));
  defer vk_fixture::close_offscreen(device, state, out);

  var bytes: u8[16] = [17; 16];
  for turn in 3 {
    if turn > 0 {
      let pos = (turn - 1) as i32;
      bytes[12 * pos] = (turn * 50) as u8;
      wl_req::req_surface_damage(session.req, ids.wl_id, pos, pos, 1, 1);
    }
    t.assert_true(platform::pwrite_all(fd, bytes, 0));
    wl_req::req_surface_attach(session.req, ids.wl_id, buffer, 0, 0);
    wl_req::req_surface_commit(session.req, ids.wl_id);
    t.assert_true(harness::flush(srv, rx, tx, state, session));
    t.assert_eq(turn + 1, session.released_buffers.len);

    if turn == 2 {
      reject_frame(t, device, state, out, surface);
      t.assert_eq(1, out.slots[0].target.history.revision);
      t.assert_eq(2, out.slots[0].target.history.dirty.rect_count);
      t.assert_eq(1, out.slots[1].target.history.dirty.rect_count);
    }

    t.assert_eq(vk_fixture::Redraw.Submitted, vk_fixture::redraw(device, state, out, surface, vk::submit));
    let result = vk_fixture::retire_submission(device, state, out, out.submitted, vk::WAIT_FOREVER);
    t.assert_eq(vk_fixture::Retirement.Retired, result);
  }

  t.assert_eq(48, state.shm.total_copied_bytes);
  t.assert_eq(3, out.slots[0].target.history.revision);
  t.assert_eq(0, out.slots[0].target.history.dirty.rect_count);
  var actual = default<u8[16]>();
  let existing = vk_harness::Control.Existing;
  vk_harness::draw_and_read(t, device, out.slots[0].target, existing, actual);
  let expected: u8[16] = [17, 17, 50, 255, 17, 17, 17, 255, 17, 17, 17, 255, 17, 17, 100, 255];
  for byte, i in expected { t.assert_eq(byte, actual[i]); }
}

// Submits `surface` to `out`, retires submission `serial`, and compares the rendered 2x2 target against `expected`.
fn assert_offscreen_2x2(
  t: goosetest::Test&,
  device: const render::Device&,
  state: wayland::State&,
  out: vk_fixture::Offscreen&,
  surface: ds::Handle,
  expected: u8[16],
) {
  let slot_idx = out.next_slot;
  t.assert_eq(vk_fixture::Redraw.Submitted, vk_fixture::redraw(device, state, out, surface, vk::submit));
  let retired = vk_fixture::retire_submission(device, state, out, out.submitted, vk::WAIT_FOREVER);
  t.assert_eq(vk_fixture::Retirement.Retired, retired);

  var actual = default<u8[16]>();
  let existing = vk_harness::Control.Existing;
  vk_harness::draw_and_read(t, device, out.slots[slot_idx].target, existing, actual);
  for b, i in expected { t.assert_eq(b, actual[i]); }
}

fn test_offscreen_argb_format_switch_oracle(t: goosetest::Test&) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  var session = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, session);
  defer wayland::disconnect_client(srv, rx, tx, state, session.slot);

  let fd, _ = os_fd::make_backing_file(t, 64, false);
  defer platform::close_fd(fd);
  let pool = harness::stage_shm_pool(t, srv, session, fd);
  let xrgb_buf = session.stage_shm_buffer(pool, wl::SHM_FORMAT_XRGB8888);
  let argb_buf = session.stage_shm_buffer(pool, wl::SHM_FORMAT_ARGB8888);
  let ids, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, session);
  xdg_req::req_surface_ack_configure(session.req, ids.xdg_id, serial);
  let surface = ds::Handle { slot: 0, gen: state.surfaces.items[0].gen };

  var device = render::Device {};
  t.assert_true(device.open_device_with());
  defer device.close_device();
  var out = vk_fixture::Offscreen {};
  t.assert_true(vk_fixture::open_offscreen(device, out, 2, 2));
  defer vk_fixture::close_offscreen(device, state, out);

  // 1) XRGB8888 with non-255 X byte forces alpha to 255
  let xrgb_src: u8[16] = [10, 20, 30, 0, 40, 50, 60, 17, 70, 80, 90, 128, 100, 110, 120, 200];
  let xrgb_exp: u8[16] = [30, 20, 10, 255, 60, 50, 40, 255, 90, 80, 70, 255, 120, 110, 100, 255];
  t.assert_true(platform::pwrite_all(fd, xrgb_src, 0));
  wl_req::req_surface_attach(session.req, ids.wl_id, xrgb_buf, 0, 0);
  wl_req::req_surface_commit(session.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, session));
  assert_offscreen_2x2(t, device, state, out, surface, xrgb_exp);

  // 2) Switch same surface to premultiplied ARGB8888 over opaque black clear
  let argb_src: u8[16] = [0, 0, 0, 0, 0, 0, 128, 128, 64, 32, 16, 64, 10, 20, 30, 255];
  let argb_exp: u8[16] = [0, 0, 0, 255, 128, 0, 0, 255, 16, 32, 64, 255, 30, 20, 10, 255];
  t.assert_true(platform::pwrite_all(fd, argb_src, 0));
  wl_req::req_surface_attach(session.req, ids.wl_id, argb_buf, 0, 0);
  wl_req::req_surface_damage(session.req, ids.wl_id, 0, 0, 2, 2);
  wl_req::req_surface_commit(session.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, session));
  assert_offscreen_2x2(t, device, state, out, surface, argb_exp);

  // 3) Switch back to XRGB8888 reusing slot 0
  let xrgb2: u8[16] = [5, 15, 25, 42, 5, 15, 25, 42, 5, 15, 25, 42, 5, 15, 25, 42];
  let xrgb2_exp: u8[16] = [25, 15, 5, 255, 25, 15, 5, 255, 25, 15, 5, 255, 25, 15, 5, 255];
  t.assert_true(platform::pwrite_all(fd, xrgb2, 0));
  wl_req::req_surface_attach(session.req, ids.wl_id, xrgb_buf, 0, 0);
  wl_req::req_surface_damage(session.req, ids.wl_id, 0, 0, 2, 2);
  wl_req::req_surface_commit(session.req, ids.wl_id);
  t.assert_true(harness::flush(srv, rx, tx, state, session));
  assert_offscreen_2x2(t, device, state, out, surface, xrgb2_exp);
}
