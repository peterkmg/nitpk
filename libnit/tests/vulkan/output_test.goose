// Replay the same commits on a local ring and on arbitrarily ordered borrowed targets.
namespace output_parity_test;

import slice_pool;

import goosetest;
import native.linux;
import native.vulkan;
import src.backend.nested.adapter;
import src.backend.offscreen;
import src.platform.os;
import src.proto.wayland;
import src.reactor.event_loop;
import src.render.renderer;
import src.scene.damage;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.default_nested;
import tests.common.harness.harness;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;
import tests.common.vulkan;

namespace vk = vulkan;

const ORDER: i64[8] = [2, 0, 2, 1, 0, 2, 2, 1];
const SIZE: i64 = 8 * 8 * 4;

// Replace only the presentation engine. Use a readable layout for the pixel oracle.
fn offer(t: goosetest::Test&, worker: i32, index: i64, generation: u64, target: const render::Target&) {
  var packet = default<u8[9]>();
  t.assert_eq(9, platform::socket_read(worker, packet));
  t.assert_eq(1, packet[0]);
  t.assert_true(qput(nested::Lease {
    target: nested::Attachment {
      image: target.image,
      view: target.view,
      layout: vk::LAYOUT_COLOR_ATTACHMENT,
      width: target.width,
      height: target.height,
    },
    generation: generation,
    count: 3,
    index: index as u32,
    format: render::OFFSCREEN.format,
    signal: 0,
    trace: render::AcquisitionTrace {},
  }));
  t.assert_true(platform::socket_write(worker, [1 as u8]));
}

fn verify_retirement(
  t: goosetest::Test&,
  device: const render::Device&,
  out: render::Renderer&,
  state: wayland::State&,
  rt: reactor::Loop&,
  slot: i64,
) {
  t.assert_eq(out.serial, out.targets[slot].history.revision);
  if out.submitted {
    t.assert_true(rt.recheck_ns != 0);
    t.assert_eq(vk::SUCCESS, vk::wait_fence(device.handle, out.rendered, vk::WAIT_FOREVER));
    t.assert_true(device.retire_frame(out, -1, state, rt));
  }
  t.assert_eq(0, rt.recheck_ns);
}

// Keep all prior patches in the replacement image while reporting only the latest delta.
fn commit(t: goosetest::Test&, s: harness::Session&, fd: i32, buffer: u32, id: u32, i: i64) {
  var bytes: u8[288] = [90; 288];
  for j in (i + 1) { bytes[j * 36 + j * 4] = (j * 10) as u8; }
  t.assert_true(platform::pwrite_all(fd, bytes, 0));
  let image = if i == 7 { 0 as u32 } else { buffer };
  wl_req::req_surface_attach(s.req, id, image, 0, 0);
  if i == 4 { wl_req::req_surface_set_buffer_transform(s.req, id, 1); }
  if i == 5 { wl_req::req_surface_set_buffer_scale(s.req, id, 2); }
  wl_req::req_surface_damage_buffer(s.req, id, i as i32, i as i32, 1, 1);
  wl_req::req_surface_commit(s.req, id);
}

// Redraw the existing source on a new output generation. Then skip one client revision.
fn advance(t: goosetest::Test&, s: harness::Session&, fd: i32, buffer: u32, id: u32, i: i64) {
  if i == 3 { return; }
  if i == 4 { wl_req::req_surface_commit(s.req, id); }
  commit(t, s, fd, buffer, id, i);
}

fn padded_buffer(t: goosetest::Test&, srv: server::Server&, s: harness::Session&, fd: i32) -> u32 {
  let pool = harness::stage_shm_pool(t, srv, s, fd, 288);
  let buffer = s.alloc_id();
  s.track(buffer, harness::TrackKind.Buffer);
  wl_req::req_shm_pool_create_buffer(s.req, pool, buffer, 0, 8, 8, 36, wl::SHM_FORMAT_ARGB8888);
  return buffer;
}

fn replay(t: goosetest::Test&, borrowed: bool, frames: u8[:]) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  var rt = reactor::Loop {};
  var device = render::Device {};
  // no transfer queue or semaphore export, including on devices that support both
  t.assert_true(device.open_device_with());
  defer device.close_device();
  var images = default<render::Target[3]>();
  defer {
    for &image in images { device.close_target(image); }
  }
  var out = render::Renderer {};
  defer device.close_renderer(out, -1, state);
  let control, worker = os_fd::make_socketpair(t);
  defer platform::close_fd(control);
  defer platform::close_fd(worker);
  var link = nested::Output { control: control, .. };
  if borrowed {
    for &image in images { t.assert_true(device.open_target(image, 8, 8)); }
    t.assert_true(qput(device));
    wayland::report_output(srv, tx, state, wayland::FIRST_OUTPUT, 8, 8);
  } else {
    t.assert_true(backend::open_offscreen(device, out, state, 8, 8));
  }

  var s = harness::Session {};
  s.compositor_version = 4;
  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);
  let fd = os_fd::make_memfd(t, 288);
  defer platform::close_fd(fd);
  let buffer = padded_buffer(t, srv, s, fd);
  let ids, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, s);
  xdg_req::req_surface_ack_configure(s.req, ids.xdg_id, serial);
  for index, i in ORDER {
    advance(t, s, fd, buffer, ids.wl_id, i);
    if i == 3 { out.redraw = true; }
    t.assert_true(harness::sync(srv, rx, tx, state, s));

    let slot = if borrowed { index } else { i % 3 };
    if borrowed {
      t.assert_true(link.service(out, srv, tx, state, rt));
      t.assert_eq(nested::TargetState.Pending, link.target);
      offer(t, worker, slot, if i < 3 { 1 } else { 2 }, images[slot]);
      rt.output_event = true;
      t.assert_true(link.service(out, srv, tx, state, rt));
      var ack = default<u8[1]>();
      t.assert_eq(1, platform::socket_read(worker, ack));
      t.assert_eq(2, ack[0]);
    } else {
      out.targets[slot].history.reset_history(0);
      t.assert_true(backend::service_offscreen(device, out, srv, tx, state, rt));
    }
    t.assert_eq((i + 1) as u64, out.serial);
    verify_retirement(t, device, out, state, rt, slot);
    let existing = vk_harness::Control.Existing;
    vk_harness::draw_and_read(t, device, out.targets[slot], existing, frames[i * SIZE..(i + 1) * SIZE]);
  }
}

fn test_nested_permutation_matches_full_redraw(t: goosetest::Test&) {
  var reference = default<u8[2048]>();
  var actual = default<u8[2048]>();
  replay(t, false, reference);
  replay(t, true, actual);
  t.assert_ne(0, reference[4]);
  t.assert_true(reference[2 * SIZE..3 * SIZE] == reference[3 * SIZE..4 * SIZE]);
  t.assert_true(reference[..] == actual[..]);
}
