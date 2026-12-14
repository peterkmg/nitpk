// Queue rejection, shared texture readers and delayed completion across target reuse.
namespace submission_test;

import slice_pool;

import goosetest;
import native.vulkan.vulkan;
import src.core.dispatch;
import src.core.state;
import src.log.log;
import src.render.offscreen;
import src.wire.server;
import tests.common.harness;
import tests.common.proto.wayland_client;
import tests.common.shm;

namespace vk = vulkan;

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
