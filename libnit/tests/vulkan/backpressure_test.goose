// Offscreen queue backpressure, coalesced commit readback, and generation-reuse pixel oracle tests.
namespace backpressure_test;

import slice_pool;

import goosetest;
import native.linux;
import native.vulkan;
import src.platform.os;
import src.proto.wayland;
import src.reactor.scheduler;
import src.server.lifecycle;
import src.wayland.state;
import tests.common.live.peer;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;
import tests.common.submissions;
import tests.common.vulkan;

namespace vk = vulkan;

// Writes a solid BGRX color into `fd` and commits `buf` on `peer`.
fn paint_solid(t: goosetest::Test&, peer: live::Peer&, fd: i32, surf: u32, buf: u32, bgr: u8[3]) {
  var bytes = default<u8[64]>();
  for i in 16 {
    bytes[4 * i] = bgr[0];
    bytes[4 * i + 1] = bgr[1];
    bytes[4 * i + 2] = bgr[2];
    bytes[4 * i + 3] = 0x11;
  }

  t.assert_true(platform::pwrite_all(fd, bytes, 0));
  var req: u8[>..] = [];
  if peer.configure_serial != 0 {
    xdg_req::req_surface_ack_configure(req, peer.xdg_id, peer.configure_serial);
    peer.configure_serial = 0;
  }
  wl_req::req_surface_attach(req, surf, buf, 0, 0);
  wl_req::req_surface_damage(req, surf, 0, 0, 4, 4);
  wl_req::req_surface_commit(req, surf);
  t.assert_true(platform::socket_write(peer.peer_fd, req));
}

// Verifies every RGBA pixel in `target` matches `(bgr[2], bgr[1], bgr[0], 255)`.
fn assert_solid_target(t: goosetest::Test&, device: const render::Device&, target: const render::Target&, bgr: u8[3]) {
  var pixels = default<u8[64]>();
  let existing = vk_harness::Control.Existing;
  vk_harness::draw_and_read(t, device, target, existing, pixels);
  for i in 16 {
    t.assert_eq(bgr[2], pixels[4 * i]);
    t.assert_eq(bgr[1], pixels[4 * i + 1]);
    t.assert_eq(bgr[0], pixels[4 * i + 2]);
    t.assert_eq(255, pixels[4 * i + 3]);
  }
}

// Disconnects `owner`, reuses surface slot 0 with a new generation, and verifies stale handle rejection + pixels.
fn verify_generation_reuse(
  t: goosetest::Test&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  loop_state: vk_harness::OffscreenLoop&,
) {
  let device = loop_state.device;
  guard device else {
    t.assert_true(false);
    return;
  }

  let fd = os_fd::make_memfd(t, 64);
  defer platform::close_fd(fd);
  let old_surface = loop_state.surface;

  var replacement = live::Peer {};
  defer replacement.close_fd();
  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, replacement);
  let surf_c, buf_c = live::send_initial_commit(t, replacement, fd, wl::SHM_FORMAT_XRGB8888);
  vk_harness::step_offscreen(t, srv, rx, tx, state, loop_state);
  let _ = replacement.drain();

  let new_surface = ds::Handle { slot: 0, gen: state.surfaces.items[0].gen };
  t.assert_ne(old_surface.gen, new_surface.gen);

  let next_color: u8[3] = [200, 150, 100];
  paint_solid(t, replacement, fd, surf_c, buf_c, next_color);

  // stale surface handle must not latch the replacement generation
  vk_harness::step_offscreen(t, srv, rx, tx, state, loop_state);
  t.assert_eq(3, loop_state.out.submitted);

  loop_state.surface = new_surface;
  let wake_sync, ok_w = replacement.send_sync();
  t.assert_true(ok_w);
  for _ in 1000 {
    if loop_state.out.submitted == 4 && loop_state.out.retired == 4 { break; }
    vk_harness::step_offscreen(t, srv, rx, tx, state, loop_state);
  }
  let _ = replacement.drain();
  live::assert_sync_done(t, replacement, wake_sync);
  t.assert_eq(4, loop_state.out.retired);

  let final_slot = (loop_state.out.next_slot + vk_fixture::FRAME_SLOTS - 1) % vk_fixture::FRAME_SLOTS;
  assert_solid_target(t, device, loop_state.out.slots[final_slot].target, next_color);
}

// Fills both timeline-gated slots, queues revisions 3 and 4 under backpressure, releases the gate, and checks pixels.
fn run_gated_backpressure(
  t: goosetest::Test&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  loop_state: vk_harness::OffscreenLoop&,
) {
  let device = loop_state.device;
  guard device else {
    t.assert_true(false);
    return;
  }

  var gate: vk::Semaphore = 0;
  var fence: vk::Fence = 0;
  t.assert_eq(vk::SUCCESS, vk::create_timeline(device.handle, 0, gate));
  defer vk::destroy_semaphore(device.handle, gate);
  t.assert_eq(vk::SUCCESS, vk::create_fence(device.handle, fence));
  defer vk::destroy_fence(device.handle, fence);
  t.assert_eq(vk::SUCCESS, vk::submit_wait(device.queue, gate, 1, vk::STAGE_ALL_COMMANDS, fence));
  var signaled = false;
  defer {
    if !signaled { vk::signal_timeline(device.handle, gate, 1); }
    vk::wait_fence(device.handle, fence, vk::WAIT_FOREVER);
  }

  let fd = os_fd::make_memfd(t, 64);
  defer platform::close_fd(fd);
  var owner = live::Peer {};
  var peer = live::Peer {};
  defer owner.close_fd();
  defer peer.close_fd();

  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, owner);
  let surf_a, buf_a = live::send_initial_commit(t, owner, fd, wl::SHM_FORMAT_XRGB8888);
  vk_harness::step_offscreen(t, srv, rx, tx, state, loop_state);
  let _ = owner.drain();
  loop_state.surface = ds::Handle { slot: 0, gen: state.surfaces.items[0].gen };
  t.assert_true(live::attach(srv, peer));

  let colors: u8[3][4] = [[10, 20, 30], [40, 50, 60], [70, 80, 90], [110, 120, 130]];
  for idx in 4 {
    paint_solid(t, owner, fd, surf_a, buf_a, colors[idx]);
    vk_harness::step_offscreen(t, srv, rx, tx, state, loop_state);
    let _ = owner.drain();
  }
  t.assert_eq(2, loop_state.out.submitted);

  let sync, ok_s = peer.send_sync();
  t.assert_true(ok_s);
  vk_harness::step_offscreen(t, srv, rx, tx, state, loop_state);
  let _ = peer.drain();
  live::assert_sync_done(t, peer, sync);

  // release gate and drain until revision 4 submits and retires, then verify its pixels
  t.assert_eq(vk::SUCCESS, vk::signal_timeline(device.handle, gate, 1));
  signaled = true;
  for _ in 1000 {
    if loop_state.out.submitted == 3 && loop_state.out.retired == 3 { break; }
    vk_harness::step_offscreen(t, srv, rx, tx, state, loop_state);
  }
  t.assert_eq(3, loop_state.out.retired);
  let last_slot = (loop_state.out.next_slot + vk_fixture::FRAME_SLOTS - 1) % vk_fixture::FRAME_SLOTS;
  assert_solid_target(t, device, loop_state.out.slots[last_slot].target, colors[3]);
}

fn test_backpressure_and_gen_reuse_oracle(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  live::init_server(t, srv, true);
  defer live::teardown_server(srv, rx, tx, state);

  var device = render::Device {};
  t.assert_true(device.open_device_with(0, 0, render::DeviceRequests { timeline: true, .. }));
  defer device.close_device();

  var rt = reactor::Loop {};
  var loop_state = vk_harness::OffscreenLoop {};
  loop_state.rt .= rt;
  loop_state.device .= device;
  t.assert_true(vk_fixture::open_offscreen(device, loop_state.out, 4, 4));
  defer vk_fixture::close_offscreen(device, state, loop_state.out);

  run_gated_backpressure(t, srv, rx, tx, state, loop_state);
  vk_harness::step_offscreen(t, srv, rx, tx, state, loop_state);
  t.assert_eq(0, srv.live_clients);
  verify_generation_reuse(t, srv, rx, tx, state, loop_state);
}
