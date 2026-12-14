// Real queue backpressure, socket disconnect and last-client retirement through epoll.
namespace retirement_test;

import slice_pool;

import goosetest;
import native.linux;
import native.vulkan.vulkan;
import src.core.dispatch;
import src.core.state;
import src.log.log;
import src.proto.wayland;
import src.render.offscreen;
import src.runtime.event_loop;
import src.runtime.scheduler;
import src.wire.server;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;
import tests.common.shm;
import tests.common.socket_peer;
import tests.vulkan.target_test;

namespace vk = vulkan;

// Test-only holder pairing the runtime loop with concrete offscreen state outside runtime.
struct OffscreenLoop {
  rt: runtime::Loop&? = null,
  device: render::Device&? = null,
  out: render::Offscreen = render::Offscreen {},
  surface: core::Handle = core::Handle {},
}

// Executes one real poll and dispatch turn, including offscreen submission and retirement.
//
// **Parameters**
//
// - `t` — Test assertions.
// - `srv` — Server with live epoll descriptor.
// - `rx` — Receive storage.
// - `tx` — Transmit storage.
// - `state` — Protocol state.
// - `harness` — Runtime scheduler and offscreen state owned by the test.
fn step(
  t: goosetest::Test&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  harness: OffscreenLoop&,
) {
  let rt = harness.rt;
  let device = harness.device;
  guard rt else {
    t.assert_true(false);
    return;
  }
  guard device else {
    t.assert_true(false);
    return;
  }

  var events: linux::PollEvent[8] = [linux::PollEvent {
    tag: 0,
    events: 0
  }; 8];
  let ok = runtime::step_with_output(srv, rx, tx, state, rt, events, core::drain_requests) {
    s,
    st,
    loop_rt => render::service_offscreen(
      device,
      st,
      harness.out,
      harness.surface,
      wire::now_ns(s),
      loop_rt.recheck_ns,
      vk::submit,
    )
  };
  t.assert_true(ok);
}

// Executes one poll and dispatch turn whose offscreen queue submission fails.
//
// **Parameters**
//
// - `srv` — Server with live epoll descriptor.
// - `rx` — Receive storage.
// - `tx` — Transmit storage.
// - `state` — Protocol state.
// - `harness` — Runtime scheduler and offscreen state owned by the test.
//
// **Returns**
//
// `false` when the rejected submission propagates out of `runtime::step_with_output`.
fn step_rejected(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  harness: OffscreenLoop&,
) -> bool {
  let rt = harness.rt;
  let device = harness.device;
  guard rt else { return true; }
  guard device else { return true; }

  var events: linux::PollEvent[8] = [linux::PollEvent {
    tag: 0,
    events: 0
  }; 8];

  let level = log::get_level();
  defer log::set_level(level);
  log::set_level(log::Level.Off);

  return runtime::step_with_output(srv, rx, tx, state, rt, events, core::drain_requests) {
    s,
    st,
    loop_rt => render::service_offscreen(
      device,
      st,
      harness.out,
      harness.surface,
      wire::now_ns(s),
      loop_rt.recheck_ns,
    ) {
      queue,
      cmd,
      fence,
      signal => -1 as i32
    }
  };
}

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
fn paint(t: goosetest::Test&, peer: socket_peer::Peer&, fd: i32, surface: u32, buffer: u32, turn: i64) {
  var bytes: u8[64] = [0; 64];
  for i in 16 {
    bytes[4 * i] = (i + 1) as u8;
    bytes[4 * i + 1] = (turn * 100 + i) as u8;
    bytes[4 * i + 2] = (255 - i) as u8;
  }

  t.assert_true(linux::pwrite_all(fd, bytes, 0));
  var req: u8[>..] = [];
  if turn == 0 { xdg_req::req_surface_ack_configure(req, peer.xdg_id, peer.configure_serial); }
  wl_req::req_surface_attach(req, surface, buffer, 0, 0);
  wl_req::req_surface_commit(req, surface);
  t.assert_true(linux::socket_write(peer.peer_fd, req));
}

// Verifies the two independent targets after all submission resources have retired.
//
// **Parameters**
//
// - `t` — Test assertions.
// - `device` — Open device.
// - `out` — Drained output.
fn check_targets(t: goosetest::Test&, device: const render::Device&, out: const render::Offscreen&) {
  let existing = target_test::Control.Existing;
  for &slot, turn in out.slots {
    var bytes: u8[64] = [0; 64];
    target_test::draw_and_read(t, device, slot.target, existing, bytes);
    for i in 16 {
      t.assert_eq((255 - i) as u8, bytes[4 * i]);
      t.assert_eq((turn * 100 + i) as u8, bytes[4 * i + 1]);
      t.assert_eq((i + 1) as u8, bytes[4 * i + 2]);
      t.assert_eq(255, bytes[4 * i + 3]);
    }
  }
}

fn test_disconnect_with_two_unsignaled_fences(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  shm_util::init_server(t, srv, true);
  defer shm_util::teardown_server(srv, rx, tx, state);

  var device = render::Device {};
  t.assert_true(render::open_device(device, 0, 0, true));
  defer render::close_device(device);

  var rt = runtime::Loop {};
  var harness = OffscreenLoop {};
  harness.rt .= rt;
  harness.device .= device;
  t.assert_true(render::open_offscreen(device, harness.out, 4, 4));
  defer render::close_offscreen(device, state, harness.out);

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

  exercise_peers(t, srv, rx, tx, state, harness);

  for id in 2 {
    let result = render::retire_submission(device, state, harness.out, id as u64 + 1, 0);
    t.assert_eq(render::Retirement.Pending, result);
  }

  // even a timeout without progress must rearm the check with no client FDs
  let due = rt.recheck_ns;
  t.assert_true(due > 0);
  step(t, srv, rx, tx, state, harness);
  t.assert_true(rt.recheck_ns > due);
  t.assert_eq(0, harness.out.retired);
  t.assert_eq(128, state.shm.total_copy_bytes);
  t.assert_eq(vk::SUCCESS, vk::signal_timeline(device.handle, gate, 1));
  signaled = true;

  for _ in 1000 {
    if harness.out.retired == 2 { break; }
    let timeout = runtime::poll_timeout_ms(srv, state, rt);
    t.assert_true(timeout >= 0 && timeout <= 1);
    step(t, srv, rx, tx, state, harness);
  }

  t.assert_eq(2, harness.out.retired);
  t.assert_eq(-1, runtime::poll_timeout_ms(srv, state, rt));
  t.assert_eq(0, state.shm.total_copy_bytes);
  t.assert_eq(0, core::object_count(state));
  t.assert_eq(0, rt.stats.idle_wakeups);
  check_targets(t, device, harness.out);
}

fn test_failed_submit_propagates_through_runtime(t: goosetest::Test&) {
  var srv = wire::Server {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  shm_util::init_server(t, srv, true);
  defer shm_util::teardown_server(srv, rx, tx, state);

  var device = render::Device {};
  t.assert_true(render::open_device(device));
  defer render::close_device(device);

  var rt = runtime::Loop {};
  var harness = OffscreenLoop {};
  harness.rt .= rt;
  harness.device .= device;
  t.assert_true(render::open_offscreen(device, harness.out, 4, 4));
  defer render::close_offscreen(device, state, harness.out);

  var owner = socket_peer::Peer {};
  defer socket_peer::close_fd(owner);
  let fd, _ = shm_util::make_backing_file(t, 64, false);
  defer linux::close_fd(fd);

  let _ = shm_util::attach_and_bind_shm(t, srv, rx, tx, state, owner);
  let surface_id, buffer = shm_util::send_initial_commit(t, owner, fd, wl::SHM_FORMAT_XRGB8888);
  step(t, srv, rx, tx, state, harness);
  let _ = socket_peer::drain(owner);
  t.assert_ne(0, owner.configure_serial);

  harness.surface = core::make_handle(0, state.surfaces[0].gen);
  paint(t, owner, fd, surface_id, buffer, 0);
  t.assert_false(step_rejected(srv, rx, tx, state, harness));
  t.assert_eq(1, harness.out.latched);
  t.assert_eq(0, harness.out.submitted);
  t.assert_eq(0, harness.out.last.commit);
  t.assert_eq(0, rt.recheck_ns);
  t.assert_eq(-1, runtime::poll_timeout_ms(srv, state, rt));
  t.assert_eq(64, state.shm.total_copy_bytes);
  for &sample in harness.out.samples {
    t.assert_eq(0, sample.readers);
    t.assert_eq(0, sample.texture.image);
  }

  // the failed submission left the revision eligible for the next normal step
  let sync, sent = socket_peer::send_sync(owner);
  t.assert_true(sent);
  step(t, srv, rx, tx, state, harness);
  let _ = socket_peer::drain(owner);
  t.assert_eq(sync, owner.done_ids[0]);
  t.assert_eq(1, harness.out.submitted);
  t.assert_true(rt.recheck_ns > 0);

  socket_peer::close_fd(owner);
  for _ in 1000 {
    if harness.out.retired == 1 && srv.live_clients == 0 { break; }
    step(t, srv, rx, tx, state, harness);
  }

  t.assert_eq(1, harness.out.retired);
  t.assert_eq(-1, runtime::poll_timeout_ms(srv, state, rt));
  t.assert_eq(0, state.shm.total_copy_bytes);
  t.assert_eq(0, core::object_count(state));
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
// - `harness` — Runtime scheduler and offscreen state with a held queue.
fn exercise_peers(
  t: goosetest::Test&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  harness: OffscreenLoop&,
) {
  var owner = socket_peer::Peer {};
  var peer = socket_peer::Peer {};
  defer socket_peer::close_fd(owner);
  defer socket_peer::close_fd(peer);
  let fd, _ = shm_util::make_backing_file(t, 64, false);
  defer linux::close_fd(fd);

  let _ = shm_util::attach_and_bind_shm(t, srv, rx, tx, state, owner);
  let surface_id, buffer = shm_util::send_initial_commit(t, owner, fd, wl::SHM_FORMAT_XRGB8888);
  step(t, srv, rx, tx, state, harness);
  let _ = socket_peer::drain(owner);
  t.assert_ne(0, owner.configure_serial);
  harness.surface = core::make_handle(0, state.surfaces[0].gen);
  t.assert_true(socket_peer::attach(srv, peer));

  for turn in 2 {
    paint(t, owner, fd, surface_id, buffer, turn);
    step(t, srv, rx, tx, state, harness);
    let _ = socket_peer::drain(owner);

    t.assert_eq(turn + 1, owner.released_buffers.len);
    t.assert_eq(buffer, owner.released_buffers[turn]);
    let frame = harness.out.slots[turn].pending;
    t.assert_eq((turn + 2) as u64, frame.snapshot.commit);
    t.assert_eq((turn + 1) as u64, frame.latch);
    t.assert_eq(frame.latch, frame.id);
    t.assert_ne(0, frame.upload.buffer);
  }

  var overwrite: u8[64] = [0xEE; 64];
  t.assert_true(linux::pwrite_all(fd, overwrite, 0));
  let slot = owner.slot;
  let gen = srv.clients[slot].gen;
  socket_peer::close_fd(owner);
  step(t, srv, rx, tx, state, harness);
  t.assert_eq(1, srv.live_clients);
  t.assert_eq(0, state.shm.live_fds);
  t.assert_eq(2, state.live_shm_images);

  t.assert_true(socket_peer::attach(srv, owner));
  t.assert_eq(slot, owner.slot);
  t.assert_ne(gen, srv.clients[slot].gen);
  let sync, ok = socket_peer::send_sync(peer);
  t.assert_true(ok);
  step(t, srv, rx, tx, state, harness);
  let _ = socket_peer::drain(peer);
  t.assert_eq(sync, peer.done_ids[0]);
  t.assert_eq(0, socket_peer::drain(owner));

  socket_peer::close_fd(owner);
  socket_peer::close_fd(peer);
  step(t, srv, rx, tx, state, harness);
  t.assert_eq(0, srv.live_clients);
  t.assert_eq(2, harness.out.submitted);
  t.assert_eq(128, state.shm.total_copied_bytes);
}
