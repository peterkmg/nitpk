// Real queue backpressure, socket disconnect and last-client retirement through epoll.
namespace retirement_test;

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

// Writes distinct BGRX rows and requests a replacement from the same buffer.
//
// **Parameters**
//
// - `t` — Test assertions.
// - `peer` — Configured toplevel owner.
// - `fd` — Backing file for all revisions.
// - `surface` — Surface wire ID.
// - `buffer` — Released or unused source.
// - `turn` — Zero for the initial response, one for replacement.
fn paint(t: goosetest::Test&, peer: live::Peer&, fd: i32, surface: u32, buffer: u32, turn: i64) {
  var bytes = default<u8[64]>();
  for i in 16 {
    bytes[4 * i] = (i + 1) as u8;
    bytes[4 * i + 1] = (turn * 100 + i) as u8;
    bytes[4 * i + 2] = (255 - i) as u8;
  }

  t.assert_true(platform::pwrite_all(fd, bytes, 0));
  var req: u8[>..] = [];
  if turn == 0 { xdg_req::req_surface_ack_configure(req, peer.xdg_id, peer.configure_serial); }
  wl_req::req_surface_attach(req, surface, buffer, 0, 0);
  wl_req::req_surface_commit(req, surface);
  t.assert_true(platform::socket_write(peer.peer_fd, req));
}

// Verifies the two independent targets after all submission resources have retired.
//
// **Parameters**
//
// - `t` — Test assertions.
// - `device` — Open device.
// - `out` — Drained output.
fn check_targets(t: goosetest::Test&, device: const render::Device&, out: const vk_fixture::Offscreen&) {
  let existing = vk_harness::Control.Existing;
  for &slot, turn in out.slots {
    var bytes = default<u8[64]>();
    vk_harness::draw_and_read(t, device, slot.target, existing, bytes);
    for i in 16 {
      t.assert_eq((255 - i) as u8, bytes[4 * i]);
      t.assert_eq((turn * 100 + i) as u8, bytes[4 * i + 1]);
      t.assert_eq((i + 1) as u8, bytes[4 * i + 2]);
      t.assert_eq(255, bytes[4 * i + 3]);
    }
  }
}

fn test_disconnect_with_two_unsignaled_fences(t: goosetest::Test&) {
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

  // hold the whole queue until both sockets have closed, regardless of GPU speed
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

  exercise_peers(t, srv, rx, tx, state, loop_state);

  for id in 2 {
    let result = vk_fixture::retire_submission(device, state, loop_state.out, id as u64 + 1, 0);
    t.assert_eq(vk_fixture::Retirement.Pending, result);
  }

  // even a timeout without progress must rearm the check with no client FDs
  let due = rt.recheck_ns;
  t.assert_true(due > 0);
  vk_harness::step_offscreen(t, srv, rx, tx, state, loop_state);
  t.assert_true(rt.recheck_ns > due);
  t.assert_eq(0, loop_state.out.retired);
  t.assert_eq(128, state.shm.total_copy_bytes);
  t.assert_eq(vk::SUCCESS, vk::signal_timeline(device.handle, gate, 1));
  signaled = true;

  for _ in 1000 {
    if loop_state.out.retired == 2 { break; }
    let timeout = reactor::poll_timeout_ms(srv, state, rt);
    t.assert_true(timeout >= 0 && timeout <= 1);
    vk_harness::step_offscreen(t, srv, rx, tx, state, loop_state);
  }

  t.assert_eq(2, loop_state.out.retired);
  t.assert_eq(-1, reactor::poll_timeout_ms(srv, state, rt));
  t.assert_eq(0, state.shm.total_copy_bytes);
  t.assert_eq(0, state.object_count());
  t.assert_eq(0, rt.stats.idle_wakeups);
  check_targets(t, device, loop_state.out);
}

fn test_failed_submit_propagates_through_runtime(t: goosetest::Test&) {
  var srv = server::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  live::init_server(t, srv, true);
  defer live::teardown_server(srv, rx, tx, state);

  var device = render::Device {};
  t.assert_true(device.open_device_with());
  defer device.close_device();

  var rt = reactor::Loop {};
  var loop_state = vk_harness::OffscreenLoop {};
  loop_state.rt .= rt;
  loop_state.device .= device;
  t.assert_true(vk_fixture::open_offscreen(device, loop_state.out, 4, 4));
  defer vk_fixture::close_offscreen(device, state, loop_state.out);

  var owner = live::Peer {};
  defer owner.close_fd();
  let fd, _ = os_fd::make_backing_file(t, 64, false);
  defer platform::close_fd(fd);

  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, owner);
  let surface_id, buffer = live::send_initial_commit(t, owner, fd, wl::SHM_FORMAT_XRGB8888);
  vk_harness::step_offscreen(t, srv, rx, tx, state, loop_state);
  let _ = owner.drain();
  t.assert_ne(0, owner.configure_serial);

  loop_state.surface = ds::Handle { slot: 0, gen: state.surfaces.items[0].gen };
  paint(t, owner, fd, surface_id, buffer, 0);
  t.assert_false(vk_harness::step_offscreen_rejected(srv, rx, tx, state, loop_state));
  t.assert_eq(1, loop_state.out.latched);
  t.assert_eq(0, loop_state.out.submitted);
  t.assert_eq(0, loop_state.out.last.commit);
  t.assert_eq(0, rt.recheck_ns);
  t.assert_eq(-1, reactor::poll_timeout_ms(srv, state, rt));
  t.assert_eq(64, state.shm.total_copy_bytes);
  for &sample in loop_state.out.samples {
    t.assert_eq(0, sample.readers);
    t.assert_eq(0, sample.texture.image);
  }

  // the failed submission left the revision eligible for the next normal step
  let sync, sent = owner.send_sync();
  t.assert_true(sent);
  vk_harness::step_offscreen(t, srv, rx, tx, state, loop_state);
  let _ = owner.drain();
  t.assert_eq(sync, owner.done_ids[0]);
  t.assert_eq(1, loop_state.out.submitted);
  t.assert_true(rt.recheck_ns > 0);

  owner.close_fd();
  for _ in 1000 {
    if loop_state.out.retired == 1 && srv.live_clients == 0 { break; }
    vk_harness::step_offscreen(t, srv, rx, tx, state, loop_state);
  }

  t.assert_eq(1, loop_state.out.retired);
  t.assert_eq(-1, reactor::poll_timeout_ms(srv, state, rt));
  t.assert_eq(0, state.shm.total_copy_bytes);
  t.assert_eq(0, state.object_count());
  t.assert_eq(0, rt.stats.idle_wakeups);
}

// Reuses the first client's slot and checks unrelated round trips with both slots full.
//
// **Parameters**
//
// - `t` — Test assertions.
// - `srv` — Server with descriptor reception enabled.
// - `rx` — Receive storage.
// - `tx` — Transmit storage.
// - `state` — Protocol state.
// - `loop_state` — Runtime scheduler and offscreen state with a held queue.
fn exercise_peers(
  t: goosetest::Test&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  loop_state: vk_harness::OffscreenLoop&,
) {
  var owner = live::Peer {};
  var peer = live::Peer {};
  defer owner.close_fd();
  defer peer.close_fd();
  let fd, _ = os_fd::make_backing_file(t, 64, false);
  defer platform::close_fd(fd);

  let _ = live::attach_and_bind_shm(t, srv, rx, tx, state, owner);
  let surface_id, buffer = live::send_initial_commit(t, owner, fd, wl::SHM_FORMAT_XRGB8888);
  vk_harness::step_offscreen(t, srv, rx, tx, state, loop_state);
  let _ = owner.drain();
  t.assert_ne(0, owner.configure_serial);
  loop_state.surface = ds::Handle { slot: 0, gen: state.surfaces.items[0].gen };
  t.assert_true(live::attach(srv, peer));

  for turn in 2 {
    paint(t, owner, fd, surface_id, buffer, turn);
    vk_harness::step_offscreen(t, srv, rx, tx, state, loop_state);
    let _ = owner.drain();

    t.assert_eq(turn + 1, owner.released_buffers.len);
    t.assert_eq(buffer, owner.released_buffers[turn]);
    let frame = loop_state.out.slots[turn].pending;
    t.assert_eq((turn + 2) as u64, frame.snapshot.commit);
    t.assert_eq((turn + 1) as u64, frame.latch);
    t.assert_eq(frame.latch, frame.id);
    t.assert_ne(0, frame.upload.buffer);
  }

  var overwrite: u8[64] = [0xEE; 64];
  t.assert_true(platform::pwrite_all(fd, overwrite, 0));
  let slot = owner.slot;
  let gen = srv.clients[slot].gen;
  owner.close_fd();
  vk_harness::step_offscreen(t, srv, rx, tx, state, loop_state);
  t.assert_eq(1, srv.live_clients);
  t.assert_eq(0, state.shm.live_fds);
  t.assert_eq(2, state.shm_images.live);

  t.assert_true(live::attach(srv, owner));
  t.assert_eq(slot, owner.slot);
  t.assert_ne(gen, srv.clients[slot].gen);
  let sync, ok = peer.send_sync();
  t.assert_true(ok);
  vk_harness::step_offscreen(t, srv, rx, tx, state, loop_state);
  let _ = peer.drain();
  t.assert_eq(sync, peer.done_ids[0]);
  t.assert_eq(0, owner.drain());

  owner.close_fd();
  peer.close_fd();
  vk_harness::step_offscreen(t, srv, rx, tx, state, loop_state);
  t.assert_eq(0, srv.live_clients);
  t.assert_eq(2, loop_state.out.submitted);
  t.assert_eq(128, state.shm.total_copied_bytes);
}
