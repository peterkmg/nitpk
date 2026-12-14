// Queue rejection, shared texture readers and delayed completion across target reuse.
namespace submission_test;

import slice_pool;

import goosetest;
import native.linux;
import native.vulkan.vulkan;
import src.core.dispatch;
import src.core.state;
import src.log.log;
import src.proto.wayland;
import src.render.offscreen;
import src.wire.server;
import tests.common.harness;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;
import tests.common.shm;
import tests.vulkan.target_test;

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
  t: goosetest::Test&, device: const render::Device&, state: core::State&,
  out: render::Offscreen&, surface: core::Handle,
) {
  let rejected = {
    let level = log::get_level();
    defer log::set_level(level);
    log::set_level(log::Level.Off);
    render::redraw(device, state, out, surface) {
      queue,
      cmd,
      fence,
      signal => -1 as i32
    }
  };

  t.assert_eq(render::Redraw.Failed, rejected);
}

fn test_rejected_submission_keeps_content(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  var session = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, session);
  defer core::disconnect_client(srv, rx, tx, state, session.slot);
  let _ = shm_util::map_toplevel(t, srv, rx, tx, state, session);
  let surface = core::make_handle(0, state.surfaces[0].gen);
  let image = state.surfaces[0].image;

  var device = render::Device {};
  t.assert_true(render::open_device(device));
  defer render::close_device(device);
  var out = render::Offscreen {};
  t.assert_false(render::open_offscreen(device, out, 0, 2));
  t.assert_eq(0, out.pipeline.handle);
  t.assert_true(render::open_offscreen(device, out, 2, 2));
  defer render::close_offscreen(device, state, out);

  reject_frame(t, device, state, out, surface);
  t.assert_eq(1, out.latched);
  t.assert_eq(0, out.submitted);
  t.assert_eq(0, out.last.commit);
  t.assert_eq(1, state.shm_images[image.slot].ref_count);
  for &sample in out.samples {
    t.assert_eq(0, sample.readers);
    t.assert_eq(0, sample.texture.image);
  }

  t.assert_eq(render::Redraw.Submitted, render::redraw(device, state, out, surface, vk::submit));
  t.assert_eq(2, out.slots[0].pending.latch);
  t.assert_eq(1, out.slots[0].pending.id);
  t.assert_eq(render::Redraw.Unchanged, render::redraw(device, state, out, surface, vk::submit));
  t.assert_eq(2, state.shm_images[image.slot].ref_count);
  t.assert_true(render::close_offscreen(device, state, out));
  t.assert_eq(1, state.shm_images[image.slot].ref_count);
  t.assert_eq(1, out.retired);
  t.assert_eq(0, out.slots[0].target.image);
}

fn test_shared_readers_and_late_completion(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  var session = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, session);
  defer core::disconnect_client(srv, rx, tx, state, session.slot);
  let ids = shm_util::map_toplevel(t, srv, rx, tx, state, session);
  let surface = core::make_handle(0, state.surfaces[0].gen);
  let image = state.surfaces[0].image;

  var device = render::Device {};
  t.assert_true(render::open_device(device));
  defer render::close_device(device);
  var out = render::Offscreen {};
  t.assert_true(render::open_offscreen(device, out, 2, 2));
  defer render::close_offscreen(device, state, out);

  t.assert_eq(render::Redraw.Submitted, render::redraw(device, state, out, surface, vk::submit));
  let sample = out.slots[0].pending.sample;
  let target = out.slots[0].target.image;
  t.assert_ne(0, out.slots[0].pending.upload.buffer);
  for turn in 3 {
    wl_req::req_surface_commit(session.req, ids.wl_id);
    t.assert_true(harness::flush(srv, rx, tx, state, session));
    let result = render::redraw(device, state, out, surface, vk::submit);
    t.assert_eq(if turn == 0 { render::Redraw.Submitted } else { render::Redraw.Busy }, result);
  }

  t.assert_eq(2, out.latched);
  t.assert_eq(3, out.last.commit);
  t.assert_eq(sample, out.slots[1].pending.sample);
  t.assert_eq(0, out.slots[1].pending.upload.buffer);
  t.assert_eq(2, out.samples[sample].readers);
  t.assert_eq(3, state.shm_images[image.slot].ref_count);

  let first = render::retire_submission(device, state, out, 1, vk::WAIT_FOREVER);
  t.assert_eq(render::Retirement.Retired, first);
  t.assert_ne(0, out.samples[sample].texture.image);
  t.assert_eq(0, out.slots[0].pending.upload.buffer);
  t.assert_eq(render::Redraw.Submitted, render::redraw(device, state, out, surface, vk::submit));
  t.assert_eq(target, out.slots[0].target.image);
  t.assert_eq(5, out.slots[0].pending.snapshot.commit);

  t.assert_eq(render::Retirement.Stale, render::retire_submission(device, state, out, 1, 0));
  t.assert_eq(3, out.slots[0].pending.id);
  t.assert_eq(2, out.samples[sample].readers);
  t.assert_eq(3, state.shm_images[image.slot].ref_count);
  let third = render::retire_submission(device, state, out, 3, vk::WAIT_FOREVER);
  t.assert_eq(render::Retirement.Retired, third);
  t.assert_eq(render::Retirement.Stale, render::retire_submission(device, state, out, 3, 0));
  t.assert_eq(1, out.samples[sample].readers);
  t.assert_eq(2, state.shm_images[image.slot].ref_count);
  t.assert_true(render::close_offscreen(device, state, out));
  t.assert_eq(1, state.shm_images[image.slot].ref_count);
  t.assert_eq(3, out.retired);
}

fn test_partial_retry_retains_both_deltas(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  var session = harness::Session {};
  harness::open_session(t, srv, rx, tx, state, session);
  defer core::disconnect_client(srv, rx, tx, state, session.slot);

  let fd, _ = shm_util::make_backing_file(t, 64, false);
  defer linux::close_fd(fd);
  let pool = shm_util::stage_pool(t, srv, session, fd);
  let buffer = shm_util::stage_buffer(session, pool, wl::SHM_FORMAT_XRGB8888);
  let ids, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, session);
  xdg_req::req_surface_ack_configure(session.req, ids.xdg_id, serial);
  let surface = core::make_handle(0, state.surfaces[0].gen);

  var device = render::Device {};
  t.assert_true(render::open_device(device));
  defer render::close_device(device);
  var out = render::Offscreen {};
  t.assert_true(render::open_offscreen(device, out, 2, 2));
  defer render::close_offscreen(device, state, out);

  var bytes: u8[16] = [17; 16];
  for turn in 3 {
    if turn > 0 {
      let pos = (turn - 1) as i32;
      bytes[12 * pos] = (turn * 50) as u8;
      wl_req::req_surface_damage(session.req, ids.wl_id, pos, pos, 1, 1);
    }
    t.assert_true(linux::pwrite_all(fd, bytes, 0));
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

    t.assert_eq(render::Redraw.Submitted, render::redraw(device, state, out, surface, vk::submit));
    let result = render::retire_submission(device, state, out, out.submitted, vk::WAIT_FOREVER);
    t.assert_eq(render::Retirement.Retired, result);
  }

  t.assert_eq(48, state.shm.total_copied_bytes);
  t.assert_eq(3, out.slots[0].target.history.revision);
  t.assert_eq(0, out.slots[0].target.history.dirty.rect_count);
  var actual: u8[16] = [0; 16];
  let existing = target_test::Control.Existing;
  target_test::draw_and_read(t, device, out.slots[0].target, existing, actual);
  let expected: u8[16] = [17, 17, 50, 255, 17, 17, 17, 255, 17, 17, 17, 255, 17, 17, 100, 255];
  for byte, i in expected { t.assert_eq(byte, actual[i]); }
}
