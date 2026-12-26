// Wire-to-pixel checks for surface mapping and captured toolkit damage sequences.
namespace surface_mapping_test;

import slice_pool;

import goosetest;
import native.linux;
import native.vulkan;
import src.geom.geom;
import src.platform.os;
import src.proto.wayland;
import src.reactor.event_loop;
import src.render.renderer;
import src.scene.damage;
import src.scene.latch;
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

// Submit the same revision with rotating preservation and with forced discard.
fn compare_frame(
  t: goosetest::Test&,
  device: const render::Device&,
  state: wayland::State&,
  outputs: vk_fixture::Offscreen[2]&,
  actual: u8[:],
) {
  let surface = ds::Handle { slot: 0, gen: state.surfaces.items[0].gen };
  var full: u8[>..] = [];
  full.resize(actual.len, 0);
  let existing = vk_harness::Control.Existing;

  for &out, i in outputs {
    let slot = out.next_slot;
    if i == 1 { out.slots[slot].target.history.reset_history(0); }
    t.assert_eq(vk_fixture::Redraw.Submitted, vk_fixture::redraw(device, state, out, surface, vk::submit));
    let retired = vk_fixture::retire_submission(device, state, out, out.submitted, vk::WAIT_FOREVER);
    t.assert_eq(vk_fixture::Retirement.Retired, retired);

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
  for version in [4, 5, 6] { check_placement(t, version as u32); }
}

fn stage_placement(s: harness::Session&, id: u32, buffer: u32, version: u32, i: i64) {
  if version == 4 {
    if i == 0 { wl_req::req_surface_attach(s.req, id, buffer, -1, 1); }
    if i == 1 { wl_req::req_surface_attach(s.req, id, buffer, 2, -1); }
  } else {
    if i == 0 { wl_req::req_surface_offset(s.req, id, -1, 1); }
    if i < 2 { wl_req::req_surface_attach(s.req, id, buffer, 0, 0); }
    if i == 1 { wl_req::req_surface_offset(s.req, id, 2, -1); }
  }
}

fn check_placement(t: goosetest::Test&, version: u32) {
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  var s = harness::Session {};
  s.compositor_version = version;
  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  let fd, _ = os_fd::make_backing_file(t, 96, false);
  defer platform::close_fd(fd);
  var bytes = default<u8[96]>();
  for i in 24 { bytes[i * 4] = (1 + (i % 6) / 2 + (i / 12) * 3) as u8; }
  t.assert_true(platform::pwrite_all(fd, bytes, 0));
  let pool = harness::stage_shm_pool(t, srv, s, fd, 96);
  let buffer = s.alloc_id();
  s.track(buffer, harness::TrackKind.Buffer);
  wl_req::req_shm_pool_create_buffer(s.req, pool, buffer, 0, 6, 4, 24, wl::SHM_FORMAT_XRGB8888);
  let ids, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, s);
  xdg_req::req_surface_ack_configure(s.req, ids.xdg_id, serial);
  let id = ids.wl_id;

  var device = render::Device {};
  t.assert_true(device.open_device_with());
  defer device.close_device();
  var outputs = default<vk_fixture::Offscreen[2]>();
  defer {
    for &out in outputs { vk_fixture::close_offscreen(device, state, out); }
  }
  for &out in outputs { t.assert_true(vk_fixture::open_offscreen(device, out, 4, 4)); }

  var actual = default<u8[64]>();
  wl_req::req_surface_set_buffer_scale(s.req, id, 2);
  let transforms: i32[10] = [0, 0, 0, 2, 4, 6, 1, 3, 5, 7];
  for transform, i in transforms {
    stage_placement(s, id, buffer, version, i);
    wl_req::req_surface_set_buffer_transform(s.req, id, transform);
    wl_req::req_surface_commit(s.req, id);
    t.assert_true(harness::sync(srv, rx, tx, state, s));
    compare_frame(t, device, state, outputs, actual);
    let bounds = outputs[0].last.bounds;
    t.assert_eq(if i == 0 { -1 } else { 1 }, bounds.x);
    t.assert_eq(if i == 0 { 1 } else { 0 }, bounds.y);
    t.assert_eq(bounds.width, state.xdg_surfaces.items[0].current_geometry.width);
    t.assert_eq(bounds.height, state.xdg_surfaces.items[0].current_geometry.height);
    check_orientation(t, transform, bounds, actual);
  }

  // the top left block maps to the bottom right after flipped 270
  for i in [0, 4, 24, 28] { bytes[i] = 90; }
  t.assert_true(platform::pwrite_all(fd, bytes, 0));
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
  var srv = server::Server {};
  srv.allow_client_fds = true;
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  var s = harness::Session {};
  s.compositor_version = 4;
  harness::open_session(t, srv, rx, tx, state, s);
  defer wayland::disconnect_client(srv, rx, tx, state, s.slot);

  let width: i32 = if ghostty { 800 } else { 640 };
  let height: i32 = if ghostty { 600 } else { 480 };
  let format = if ghostty { wl::SHM_FORMAT_ARGB8888 } else { wl::SHM_FORMAT_XRGB8888 };
  let size = width * height * 4;
  let fd, _ = os_fd::make_backing_file(t, size, false);
  defer platform::close_fd(fd);
  let pool = harness::stage_shm_pool(t, srv, s, fd, size);
  let ids, serial = harness::create_configured_toplevel(t, srv, rx, tx, state, s);
  xdg_req::req_surface_ack_configure(s.req, ids.xdg_id, serial);
  let id = ids.wl_id;

  var device = render::Device {};
  t.assert_true(device.open_device_with());
  defer device.close_device();
  var outputs = default<vk_fixture::Offscreen[2]>();
  defer {
    for &out in outputs { vk_fixture::close_offscreen(device, state, out); }
  }
  for &out in outputs { t.assert_true(vk_fixture::open_offscreen(device, out, width as u32, height as u32)); }

  var actual: u8[>..] = [];
  var source: u8[>..] = [];
  actual.resize(size, 0);
  source.resize(size, 255);
  for turn in 2 {
    let buffer = s.alloc_id();
    s.track(buffer, harness::TrackKind.Buffer);
    wl_req::req_shm_pool_create_buffer(s.req, pool, buffer, 0, width, height, width * 4, format);
    wl_req::req_surface_attach(s.req, id, buffer, 0, 0);
    if ghostty {
      source[size - 4] = (turn + 1) as u8;
      wl_req::req_surface_damage_buffer(s.req, id, 0, 0, 2147483647, 2147483647);
    } else if turn == 0 {
      wl_req::req_surface_damage_buffer(s.req, id, 0, 0, width, height);
    } else {
      s.kwrite_damage(id, source);
    }
    t.assert_true(platform::pwrite_all(fd, source, 0));
    wl_req::req_surface_commit(s.req, id);
    t.assert_true(harness::sync(srv, rx, tx, state, s));
    t.assert_eq(if !ghostty && turn == 1 { 3 } else { 1 }, state.surfaces.items[0].current.damage.rect_count);

    // reuse the first target so the second update must repair preserved content
    outputs[0].next_slot = 0;
    compare_frame(t, device, state, outputs, actual);
    t.assert_eq(source[size - 4], actual[size - 2]);
  }
}

fn kwrite_damage(s: harness::Session&, id: u32, source: u8[:]) {
  let areas = [
    geom::Rect { x: 8, y: 175, width: 96, height: 32 },
    geom::Rect { x: 8, y: 213, width: 96, height: 32 },
    geom::Rect { x: 203, y: 395, width: 236, height: 20 },
  ];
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

fn test_raw_sample_and_target_generations(t: goosetest::Test&) {
  var device = render::Device {};
  t.assert_true(device.open_render_device(false));
  defer device.close_device();
  var out = render::Renderer {};
  var state = wayland::State {};
  let format = render::OFFSCREEN.format;
  let first = render::TargetSet { generation: 1, count: 4, width: 2, height: 3, format: format };
  let next = render::TargetSet { generation: 2, count: 4, width: 6, height: 4, format: format };
  let invalid = render::TargetSet { generation: 1, count: 2, width: 6, height: 4, format: format };
  t.assert_true(device.configure_targets(out, state, first));
  defer device.close_renderer(out, -1, state);
  let changed, ok = device.ensure_texture(out, 6, 4, wayland::ShmFormat.Xrgb8888);
  t.assert_true(changed && ok);
  t.assert_eq(6, out.texture.width);
  t.assert_eq(4, out.texture.height);
  t.assert_true(device.configure_targets(out, state, first));
  out.targets[3].history.revision = 42;
  out.tex_commit = 7;
  out.saved = 21;
  t.assert_true(device.configure_targets(out, state, first));
  t.assert_eq(42, out.targets[3].history.revision);
  t.assert_false(device.configure_targets(out, state, invalid));
  out.submitted = true;
  t.assert_false(device.configure_targets(out, state, next));
  out.submitted = false;
  t.assert_true(device.configure_targets(out, state, next));
  t.assert_eq(0, out.targets[3].history.revision);
  t.assert_eq(0, out.saved);
  t.assert_eq(7, out.tex_commit);
  t.assert_eq(96, out.direct[0].capacity);
  t.assert_false(device.configure_targets(out, state, first));
}

fn test_retired_upload_reuse(t: goosetest::Test&) {
  var device = render::Device {};
  t.assert_true(device.open_device_with());
  defer device.close_device();
  var upload = vk_fixture::Upload {};
  defer vk_fixture::close_upload(device, upload);
  let bytes: u8[64] = [255; 64];
  var view = wayland::PixelView { valid: true, width: 4, height: 4, stride: 16, bytes: bytes[..], .. };
  t.assert_true(vk_fixture::stage_pixels(device, view, upload));
  let buffer = upload.buffer;
  let mapped = upload.mapped;
  vk_fixture::park_upload(device, upload);
  t.assert_eq(buffer, upload.parked);
  t.assert_eq(0, upload.buffer);
  t.assert_true(vk_fixture::stage_pixels(device, view, upload));
  t.assert_eq(buffer, upload.buffer);
  t.assert_eq(mapped, upload.mapped);
  vk_fixture::park_upload(device, upload);
  view.width = 2;
  t.assert_true(vk_fixture::stage_pixels(device, view, upload));
  t.assert_eq(32, upload.capacity);
  upload.allocation = vk_fixture::MAX_RETAINED_UPLOAD + 1;
  vk_fixture::park_upload(device, upload);
  let empty = vk_fixture::Upload {};
  t.assert_struct_eq(empty, upload);
}

fn commit_seeded_direct_image(state: wayland::State&, mapped: u64, fill: u8) -> ds::Handle {
  let seed: u8[64] = [fill; 64];
  vk::write_mapped_bytes(mapped, 0, seed[0], 64);
  let direct_src = wayland::ShmBuffer { width: 4, height: 4, stride: 16, format: wayland::ShmFormat.Xrgb8888, .. };
  let direct_desc = wayland::DirectImageDesc {
    owner: ds::Handle {},
    buf: direct_src,
    row_bytes: 16,
    copy_bytes: 64,
    slot_idx: 0,
    addr: mapped,
    opaque: true,
    repaired_bytes: 0,
    damage_area: geom::Rect {},
  };
  return state.commit_direct_shm_image(direct_desc);
}

// Verifies direct-slot downsize shrinking detaches live direct images and preserves texture state.
fn test_direct_slot_downsize_shrinks(t: goosetest::Test&) {
  var device = render::Device {};
  t.assert_true(device.open_render_device(false));
  defer device.close_device();

  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  var out = render::Renderer {};
  let format = render::OFFSCREEN.format;
  let large = render::TargetSet { generation: 1, count: 2, width: 64, height: 64, format: format };
  let small = render::TargetSet { generation: 2, count: 2, width: 8, height: 8, format: format };

  t.assert_true(device.configure_targets(out, state, large));
  defer device.close_renderer(out, -1, state);
  t.assert_eq(64 * 64 * 4, out.direct[0].capacity);
  t.assert_eq(64 * 64 * 4, state.direct_slots.slots[0].capacity);

  let direct_img = state.commit_seeded_direct_image(out.direct[0].mapped, 0x5a);
  defer {
    let _ = state.release_shm_image(direct_img);
  }
  let changed, ok = device.ensure_texture(out, 8, 8, wayland::ShmFormat.Xrgb8888);
  t.assert_true(changed && ok);
  out.tex_commit = 9;

  t.assert_true(device.configure_targets(out, state, small));
  t.assert_eq(8 * 8 * 4, out.direct[0].capacity);
  t.assert_eq(8 * 8 * 4, state.direct_slots.slots[0].capacity);
  t.assert_eq(9, out.tex_commit);
  let detached = state.shm_images.live_slot(direct_img);
  if detached {
    t.assert_eq(-1, detached.direct_slot);
    t.assert_eq(0, detached.mmap_addr);
  } else {
    t.assert_true(false);
  }
  let view = state.view_shm_image(direct_img);
  t.assert_true(view.valid);
  t.assert_eq(0x5a, view.bytes[0]);
}

fn pool_shm_image(width: i32, height: i32, pixel_off: i64) -> wayland::ShmImage {
  let stride = width * 4;
  return wayland::ShmImage {
    active: true,
    width: width,
    height: height,
    stride: stride,
    pixel_off: pixel_off,
    byte_len: (stride as i64) * height,
    direct_slot: -1,
    ..
  };
}

// Verifies fallback staging reuses matching allocations, shrinks on >= 2x drop, and frees when unused.
fn test_fallback_staging_bounds(t: goosetest::Test&) {
  var device = render::Device {};
  t.assert_true(device.open_render_device(false));
  defer device.close_device();

  var pixels = slice_pool<u8> {};
  var state = wayland::State {};
  state.pixels .= pixels;
  var out = render::Renderer {};
  var rt = reactor::Loop {};
  let cfg = render::TargetSet { generation: 1, count: 2, width: 8, height: 8, format: render::OFFSCREEN.format };
  t.assert_true(device.configure_targets(out, state, cfg));
  defer device.close_renderer(out, -1, state);

  let big_off = pixels.items.len;
  let fb_big = pool_shm_image(32, 32, big_off);
  let fb_small = pool_shm_image(8, 8, big_off);
  pixels.items.resize(big_off + fb_big.byte_len, 0x33);

  t.assert_true(device.stage_fallback_image(out.fallback, state, fb_big, fb_big.byte_len));
  let first_buf = out.fallback.buffer;
  let first_map = out.fallback.mapped;
  t.assert_ne(0, first_buf);
  t.assert_eq(fb_big.byte_len, out.fallback.capacity);

  t.assert_true(device.stage_fallback_image(out.fallback, state, fb_big, fb_big.byte_len));
  t.assert_eq(first_buf, out.fallback.buffer);
  t.assert_eq(first_map, out.fallback.mapped);

  t.assert_true(device.stage_fallback_image(out.fallback, state, fb_small, fb_small.byte_len));
  t.assert_eq(fb_small.byte_len, out.fallback.capacity);

  t.assert_eq(vk::SUCCESS, vk::begin_commands(out.gfx_cmd));
  t.assert_eq(vk::SUCCESS, vk::end_commands(out.gfx_cmd));
  let empty_sub = vk::SubmitDesc { cmd: out.gfx_cmd, fence: out.rendered, .. };
  t.assert_eq(vk::SUCCESS, vk::submit_ex(device.queue, empty_sub));
  out.gfx_cmd_dirty = true;
  out.submitted = true;
  out.fallback_used = false;
  t.assert_true(device.retire_frame(out, -1, state, rt));
  t.assert_eq(0, out.fallback.buffer);
  t.assert_eq(0, out.fallback.capacity);
}
