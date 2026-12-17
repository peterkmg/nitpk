// Wire-to-pixel checks for surface mapping and captured toolkit damage sequences.
namespace surface_mapping_test;

import slice_pool;

import goosetest;
import native.linux;
import native.vulkan;
import src.core.dispatch;
import src.core.state;
import src.geom.geom;
import src.proto.wayland;
import src.render.composition;
import src.render.offscreen;
import src.scene.damage;
import src.scene.latch;
import src.wire.server;
import tests.common.harness.harness;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;
import tests.common.vulkan;

namespace vk = vulkan;

// Submit the same revision with rotating preservation and with forced discard.
fn compare_frame(
  t: goosetest::Test&, device: const render::Device&, state: core::State&,
  outputs: render::Offscreen[2]&, actual: u8[:],
) {
  let surface = core::make_handle(0, state.surfaces[0].gen);
  var full: u8[>..] = [];
  full.resize(actual.len, 0);
  let existing = vk_harness::Control.Existing;

  for &out, i in outputs {
    let slot = out.next_slot;
    if i == 1 { scene::reset_history(out.slots[slot].target.history, 0); }
    t.assert_eq(render::Redraw.Submitted, render::redraw(device, state, out, surface, vk::submit));
    let retired = render::retire_submission(device, state, out, out.submitted, vk::WAIT_FOREVER);
    t.assert_eq(render::Retirement.Retired, retired);

    if i == 0 {
      vk_harness::draw_and_read(t, device, out.slots[slot].target, existing, actual);
    } else {
      vk_harness::draw_and_read(t, device, out.slots[slot].target, existing, full);
    }
  }

  t.assert_true(actual == full[..]);
}

// Each numbered block occupies two by two texels. List expected rows independently of the shader.
fn check_orientation(t: goosetest::Test&, transform: i32, origin: geom::Rect, actual: const u8[:]) {
  let rows: u8[6] = match transform {
    0 => [1, 2, 3, 4, 5, 6],
    1 => [4, 1, 5, 2, 6, 3],
    2 => [6, 5, 4, 3, 2, 1],
    3 => [3, 6, 2, 5, 1, 4],
    4 => [3, 2, 1, 6, 5, 4],
    5 => [1, 4, 2, 5, 3, 6],
    6 => [4, 5, 6, 1, 2, 3],
    _ => [6, 3, 5, 2, 4, 1],
  };
  let width = if transform % 2 == 0 { 3 } else { 2 };
  t.assert_eq(width, origin.width);
  t.assert_eq(6 / width, origin.height);
  for i in 16 {
    let x = i % 4 - origin.x;
    let y = i / 4 - origin.y;
    let inside = x >= 0 && x < width && y >= 0 && y < origin.height;
    t.assert_eq(if inside { rows[y * width + x] } else { 0 }, actual[i * 4 + 2]);
  }
}

fn test_scaled_transform_and_relative_placement(t: goosetest::Test&) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  var s = harness::Session {};
  s.compositor_version = 4;
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let fd, _ = os_fd::make_backing_file(t, 96, false);
  defer linux::close_fd(fd);
  var bytes: u8[96] = [0; 96];
  for i in 24 { bytes[i * 4] = (1 + (i % 6) / 2 + (i / 12) * 3) as u8; }
  t.assert_true(linux::pwrite_all(fd, bytes, 0));
  let pool = harness::stage_shm_pool(t, srv, s, fd, 96);
  let buffer = harness::alloc_id(s);
  harness::track(s, buffer, harness::TrackKind.Buffer);
  wl_req::req_shm_pool_create_buffer(s.req, pool, buffer, 0, 6, 4, 24, wl::SHM_FORMAT_XRGB8888);
  let ids, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, s);
  xdg_req::req_surface_ack_configure(s.req, ids.xdg_id, serial);
  let id = ids.wl_id;

  var device = render::Device {};
  t.assert_true(render::open_device(device));
  defer render::close_device(device);
  var outputs: render::Offscreen[2] = [render::Offscreen {}; 2];
  defer {
    for &out in outputs { render::close_offscreen(device, state, out); }
  }
  for &out in outputs { t.assert_true(render::open_offscreen(device, out, 4, 4)); }

  var actual: u8[64] = [0; 64];
  wl_req::req_surface_set_buffer_scale(s.req, id, 2);
  let transforms: i32[10] = [0, 0, 0, 2, 4, 6, 1, 3, 5, 7];
  for transform, i in transforms {
    if i == 0 { wl_req::req_surface_attach(s.req, id, buffer, -1, 1); }
    if i == 1 { wl_req::req_surface_attach(s.req, id, buffer, 2, -1); }
    wl_req::req_surface_set_buffer_transform(s.req, id, transform);
    wl_req::req_surface_commit(s.req, id);
    t.assert_true(harness::sync(srv, rx, tx, state, s));
    compare_frame(t, device, state, outputs, actual);
    let bounds = outputs[0].last.bounds;
    t.assert_eq(if i == 0 { -1 } else { 1 }, bounds.x);
    t.assert_eq(if i == 0 { 1 } else { 0 }, bounds.y);
    t.assert_eq(bounds.width, state.xdg_surfaces[0].current_geometry.width);
    t.assert_eq(bounds.height, state.xdg_surfaces[0].current_geometry.height);
    check_orientation(t, transform, bounds, actual);
  }

  // the top left block maps to the bottom right after flipped 270
  for i in[0, 4, 24, 28] { bytes[i] = 90; }
  t.assert_true(linux::pwrite_all(fd, bytes, 0));
  wl_req::req_surface_attach(s.req, id, buffer, 0, 0);
  wl_req::req_surface_damage_buffer(s.req, id, -1, -1, 3, 3);
  wl_req::req_surface_commit(s.req, id);
  t.assert_true(harness::sync(srv, rx, tx, state, s));
  outputs[0].next_slot = 1;
  compare_frame(t, device, state, outputs, actual);
  t.assert_eq(90, actual[(2 * 4 + 2) * 4 + 2]);
}

// Replay the observed SHM format, dimensions and damage, using distinct synthetic pixels.
fn replay_toolkit(t: goosetest::Test&, ghostty: bool) {
  var srv = wire::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  var s = harness::Session {};
  s.compositor_version = 4;
  harness::open_session(t, srv, rx, tx, state, s);
  defer core::disconnect_client(srv, rx, tx, state, s.slot);

  let width: i32 = if ghostty { 800 } else { 640 };
  let height: i32 = if ghostty { 600 } else { 480 };
  let format = if ghostty { wl::SHM_FORMAT_ARGB8888 } else { wl::SHM_FORMAT_XRGB8888 };
  let size = width * height * 4;
  let fd, _ = os_fd::make_backing_file(t, size, false);
  defer linux::close_fd(fd);
  let pool = harness::stage_shm_pool(t, srv, s, fd, size);
  let ids, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, s);
  xdg_req::req_surface_ack_configure(s.req, ids.xdg_id, serial);
  let id = ids.wl_id;

  var device = render::Device {};
  t.assert_true(render::open_device(device));
  defer render::close_device(device);
  var outputs: render::Offscreen[2] = [render::Offscreen {}; 2];
  defer {
    for &out in outputs { render::close_offscreen(device, state, out); }
  }
  for &out in outputs { t.assert_true(render::open_offscreen(device, out, width as u32, height as u32)); }

  var actual: u8[>..] = [];
  var source: u8[>..] = [];
  actual.resize(size, 0);
  source.resize(size, 255);
  for turn in 2 {
    let buffer = harness::alloc_id(s);
    harness::track(s, buffer, harness::TrackKind.Buffer);
    wl_req::req_shm_pool_create_buffer(s.req, pool, buffer, 0, width, height, width * 4, format);
    wl_req::req_surface_attach(s.req, id, buffer, 0, 0);
    if ghostty {
      source[size - 4] = (turn + 1) as u8;
      wl_req::req_surface_damage_buffer(s.req, id, 0, 0, 2147483647, 2147483647);
    } else if turn == 0 {
      wl_req::req_surface_damage_buffer(s.req, id, 0, 0, width, height);
    } else {
      kwrite_damage(s, id, source);
    }
    t.assert_true(linux::pwrite_all(fd, source, 0));
    wl_req::req_surface_commit(s.req, id);
    t.assert_true(harness::sync(srv, rx, tx, state, s));
    t.assert_eq(if !ghostty && turn == 1 { 3 } else { 1 }, state.surfaces[0].current.damage.rect_count);

    // reuse the first target so the second update must repair preserved content
    outputs[0].next_slot = 0;
    compare_frame(t, device, state, outputs, actual);
    t.assert_eq(source[size - 4], actual[size - 2]);
  }
}

fn kwrite_damage(s: harness::Session&, id: u32, source: u8[:]) {
  let areas = [geom::rect(8, 175, 96, 32), geom::rect(8, 213, 96, 32), geom::rect(203, 395, 236, 20)];
  for area, i in areas {
    wl_req::req_surface_damage_buffer(s.req, id, area.x, area.y, area.width, area.height);
    for y in area.height {
      for x in area.width {
        source[((area.y + y) * 640 + area.x + x) * 4] = (i + 1) as u8;
      }
    }
  }
}

fn test_ghostty_unbounded_damage(t: goosetest::Test&) {
  replay_toolkit(t, true);
}

fn test_kwrite_disjoint_damage(t: goosetest::Test&) {
  replay_toolkit(t, false);
}

fn test_nested_update_uses_raw_texture_dimensions(t: goosetest::Test&) {
  var device = render::Device {};
  t.assert_true(render::open_device(device));
  defer render::close_device(device);
  var content = render::Composition {};
  t.assert_true(render::open_pipeline(device, content.pipeline));
  defer {
    render::close_upload(device, content.upload);
    render::close_texture(device, content.texture);
    render::close_pipeline(device, content.pipeline);
  }

  var targets: render::Target[1] = [render::Target {}];
  var update = scene::Update {};
  update.snapshot.image = core::make_handle(0, 1);
  update.snapshot.pixels = geom::Size {
    width: 6,
    height: 4
  };
  update.snapshot.mapping = geom::BufferMapping {
    scale: 2,
    transform: 1
  };
  update.snapshot.bounds = geom::rect(-1, 0, 2, 3);
  update.bytes.resize(96, 255);
  t.assert_true(render::update_scene(device, content, targets, update));
  t.assert_eq(6, content.texture.width);
  t.assert_eq(4, content.texture.height);
}

// Exercises allocation ownership without submitting commands. No GPU readers exist here.
fn test_retired_nested_upload_reuse(t: goosetest::Test&) {
  var device = render::Device {};
  t.assert_true(render::open_device(device));
  defer render::close_device(device);
  var content = render::Composition {};
  t.assert_true(render::open_pipeline(device, content.pipeline));
  defer {
    render::close_upload(device, content.upload);
    render::close_texture(device, content.texture);
    render::close_pipeline(device, content.pipeline);
  }

  var targets: render::Target[1] = [render::Target {}];
  var update = scene::Update {};
  update.snapshot.image = core::make_handle(0, 1);
  update.snapshot.pixels = geom::Size {
    width: 4,
    height: 4
  };
  update.bytes.resize(64, 255);
  t.assert_true(render::update_scene(device, content, targets, update));

  let upload .= content.upload;
  let buffer = upload.buffer;
  let mapped = upload.mapped;
  t.assert_ne(0, buffer);
  t.assert_ne(0, mapped);
  render::park_upload(device, upload);
  t.assert_eq(0, upload.buffer);
  t.assert_true(render::update_scene(device, content, targets, update));
  t.assert_eq(0, upload.buffer);
  t.assert_eq(buffer, upload.parked);

  update.snapshot.image = core::make_handle(0, 2);
  update.bytes[0] = 12;
  t.assert_true(render::update_scene(device, content, targets, update));
  t.assert_eq(buffer, upload.buffer);
  t.assert_eq(mapped, upload.mapped);
  t.assert_eq(0, upload.parked);
  render::park_upload(device, upload);

  update.snapshot.image = core::make_handle(0, 3);
  update.snapshot.pixels.width = 2;
  t.assert_true(render::update_scene(device, content, targets, update));
  t.assert_eq(32, upload.capacity);
  render::park_upload(device, upload);

  let blank = scene::Update {};
  t.assert_true(render::update_scene(device, content, targets, blank));
  let empty = render::Upload {};
  t.assert_struct_eq(empty, upload);

  t.assert_true(render::update_scene(device, content, targets, update));
  upload.allocation = render::MAX_RETAINED_UPLOAD + 1;
  render::park_upload(device, upload);
  t.assert_struct_eq(empty, upload);
}
