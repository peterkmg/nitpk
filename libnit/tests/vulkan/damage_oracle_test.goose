// Rotating-image oracle with a separate discard-and-clear attachment.
namespace damage_oracle_test;

import goosetest;
import src.geom.geom;
import src.render.texture;
import src.scene.damage;
import src.wayland.pixels;
import tests.common.upload;
import tests.common.vulkan;

// Separate reference and candidate attachments share only the input scene.
struct Oracle {
  targets: render::Target[3] = default<render::Target[3]>(),
  reference: render::Target = render::Target {},
  layers: vk_harness::Layers = vk_harness::Layers {},
}

// Creates an asymmetric opaque base and a premultiplied half-red overlay.
//
// **Parameters**
//
// - `t` — Test assertions.
// - `device` — Open device.
// - `layers` — Scene owning both uploads and textures.
fn prepare_layers(t: goosetest::Test&, device: const render::Device&, layers: vk_harness::Layers&) {
  var bytes = default<u8[140]>();
  for i in 35 {
    bytes[4 * i] = (2 * i) as u8;
    bytes[4 * i + 1] = (200 - i) as u8;
  }
  let back = wayland::PixelView {
    valid: true,
    width: 7,
    height: 5,
    stride: 28,
    format: wayland::ShmFormat.Xrgb8888,
    bytes: bytes[..],
  };
  let red: u8[16] = [0, 0, 128, 128, 0, 0, 128, 128, 0, 0, 128, 128, 0, 0, 128, 128];
  let front = wayland::PixelView {
    valid: true,
    width: 2,
    height: 2,
    stride: 8,
    format: wayland::ShmFormat.Argb8888,
    bytes: red[..],
  };

  t.assert_true(vk_fixture::prepare_texture(device, layers.pipeline, back, layers.back, layers.back_upload));
  t.assert_true(vk_fixture::prepare_texture(device, layers.pipeline, front, layers.front, layers.front_upload));

  let base = geom::Rect { width: 7, height: 5 };
  let overlay = geom::Rect { x: 1, y: 1, width: 2, height: 2 };
  layers.quads.push(render::Quad { descriptor: layers.back.descriptor, bounds: base, clip: base });
  layers.quads.push(render::Quad { descriptor: layers.front.descriptor, bounds: overlay, clip: overlay });
}

// Reports coverage and repair rectangles for a rotating target and its full redraw.
//
// **Parameters**
//
// - `target` holds the previous revision and the damage to repair.
// - `revision` identifies the frame being compared.
// - `index` identifies the target in the rotation.
// - `partial` counts pixels cleared and drawn during repair.
// - `full` counts pixels cleared and drawn during a full redraw.
// - `differences` counts mismatched bytes between the two images.
fn print_comparison(
  target: const render::Target&,
  revision: u64,
  index: i64,
  partial: render::Coverage,
  full: render::Coverage,
  differences: i64,
) {
  print(
    "revision=",
    revision,
    " image=",
    index,
    " since=",
    target.history.revision,
    " clear=",
    partial.cleared,
    "/",
    full.cleared,
    " draw=",
    partial.drawn,
    "/",
    full.drawn,
    " different_bytes=",
    differences
  );
  for i in target.history.dirty.rect_count {
    let box = target.history.dirty.region_rect(i);
    print("  repair ", box.x, ",", box.y, " ", box.width, "x", box.height);
  }
}

// Compares all bytes and reports logical clear and draw coverage for both passes.
//
// **Parameters**
//
// - `t` — Test assertions.
// - `device` — Graphics device.
// - `oracle` — Attachment rotation and current scene.
// - `revision` — Output revision, including skipped updates.
// - `index` — Stable target index in the rotation.
// - `omit_old` — Expect stale pixels only in the deliberate negative control.
fn compare_frame(
  t: goosetest::Test&,
  device: const render::Device&,
  oracle: Oracle&,
  revision: u64,
  index: i64,
  omit_old: bool = false,
) {
  let target .= oracle.targets[index];
  let reference .= oracle.reference;
  let layers .= oracle.layers;
  let size = (target.width as i64) * target.height * 4;
  var actual = default<u8[192]>();
  var expected = default<u8[192]>();

  let partial = vk_harness::draw_and_read(t, device, target, layers, actual[..size]);
  if layers.back_upload.buffer != 0 {
    vk_fixture::close_upload(device, layers.back_upload);
    vk_fixture::close_upload(device, layers.front_upload);
  }
  let full = vk_harness::draw_and_read(t, device, reference, layers, expected[..size]);

  var differences: i64 = 0;
  for i in size {
    if actual[i] != expected[i] { differences += 1; }
  }

  target.print_comparison(revision, index, partial, full, differences);

  t.assert_eq(size / 4, full.cleared);
  if target.history.revision == 0 {
    t.assert_eq(full.cleared, partial.cleared);
    t.assert_eq(full.drawn, partial.drawn);
  }
  if omit_old {
    t.assert_true(differences > 0);
    // the old overlay extended beyond the opaque base into the blue background
    t.assert_eq(128, actual[(3 * 8 + 7) * 4]);
    t.assert_eq(0, expected[(3 * 8 + 7) * 4]);
    target.history.reset_history(0);
    return;
  }

  t.assert_eq(0, differences);
  if revision == 5 {
    t.assert_eq(9, partial.cleared);
    t.assert_eq(12, partial.drawn);
  }
  if revision == 6 || revision == 7 {
    t.assert_eq(12, partial.cleared);
    t.assert_eq(4, target.history.dirty.rect_count);
  }
  if revision == 9 {
    t.assert_eq(1, partial.cleared);
    t.assert_eq(2, partial.drawn);
    t.assert_true(partial.drawn < full.drawn);
  }
  if revision == 14 {
    t.assert_eq(0, partial.cleared);
    t.assert_eq(0, partial.drawn);
  }
  target.history.reset_history(revision);
}

fn test_rotating_damage_matches_full_redraw(t: goosetest::Test&) {
  var device = render::Device {};
  t.assert_true(device.open_device_with());
  defer device.close_device();
  var oracle = Oracle {};
  let layers .= oracle.layers;
  t.assert_true(device.open_pipeline(layers.pipeline));
  defer {
    vk_fixture::close_upload(device, layers.front_upload);
    vk_fixture::close_upload(device, layers.back_upload);
    device.close_texture(layers.front);
    device.close_texture(layers.back);
    device.close_pipeline(layers.pipeline);
  }
  prepare_layers(t, device, layers);

  let targets .= oracle.targets;
  let reference .= oracle.reference;
  defer {
    for &target in targets { device.close_target(target); }
    device.close_target(reference);
  }

  t.assert_true(device.open_target(reference, 8, 6));
  for &target, index in targets {
    t.assert_true(device.open_target(target, 8, 6));
    compare_frame(t, device, oracle, index as u64 + 1, index);
  }

  exercise_rotation(t, device, oracle);

  device.close_target(reference);
  t.assert_true(device.open_target(reference, 6, 4));
  for &target, index in targets {
    device.close_target(target);
    t.assert_true(device.open_target(target, 6, 4));
    t.assert_eq(0, target.history.revision);
    compare_frame(t, device, oracle, 13, index);
  }
  compare_frame(t, device, oracle, 14, 0);
}

// Exercises accumulation across skipped frames, fallback and a missing old bound.
//
// **Parameters**
//
// - `t` — Test assertions.
// - `device` — Open device.
// - `oracle` — Three initialized targets, reference and uploaded textures.
fn exercise_rotation(t: goosetest::Test&, device: const render::Device&, oracle: Oracle&) {
  let layers .= oracle.layers;
  let targets .= oracle.targets;
  let extent = geom::Rect { width: 8, height: 6 };
  // revision four changes a visible pixel without submitting any image
  layers.add_marker(targets, extent, 0, 0, 1);
  let prev = layers.quads[1].bounds;
  let next = geom::Rect { x: 6, y: 3, width: 2, height: 2 };
  layers.quads[1].bounds = next;
  layers.quads[1].clip = next;
  for &target in targets {
    target.history.damage_move(extent, prev, next);
  }
  compare_frame(t, device, oracle, 5, 0);

  layers.add_marker(targets, extent, 5, 0, 2147483647);
  compare_frame(t, device, oracle, 6, 1);
  compare_frame(t, device, oracle, 7, 2);
  compare_frame(t, device, oracle, 8, 0);

  layers.add_marker(targets, extent, 4, 4, 1);
  compare_frame(t, device, oracle, 9, 1);
  targets[2].history.reset_history(0);
  compare_frame(t, device, oracle, 10, 2);

  // simulate failure of a region allocation while another box is pending
  layers.add_marker(targets[1..], extent, 2, 0, 1);
  targets[0].history.damage_rect(extent, geom::Rect { x: 2, y: 0, width: 1, height: 1 }) {
    value,
    op,
    rect => false
  }
  t.assert_eq(0, targets[0].history.revision);
  t.assert_eq(9, targets[1].history.revision);
  compare_frame(t, device, oracle, 11, 0);

  // omit only the old bound on image one. The independent pass must catch the trail.
  layers.quads[1].bounds = prev;
  layers.quads[1].clip = prev;
  targets[1].history.damage_rect(extent, prev, geom::apply_region_rect);
  compare_frame(t, device, oracle, 12, 1, true);
  compare_frame(t, device, oracle, 12, 1);
}

// Clips an overlay to a single pixel and reports the requested damage to each image.
//
// **Parameters**
//
// - `layers` — Ordered scene.
// - `targets` — Images receiving the update.
// - `extent` — Output bounds.
// - `x` — Pixel column.
// - `y` — Pixel row.
// - `width` — Reported damage width before clipping.
fn add_marker(
  layers: vk_harness::Layers&,
  targets: render::Target[:],
  extent: geom::Rect,
  x: i32,
  y: i32,
  width: i32,
) {
  layers.quads.push(render::Quad {
    descriptor: layers.front.descriptor,
    bounds: geom::Rect { x: x, y: y, width: 2, height: 2 },
    clip: geom::Rect { x: x, y: y, width: 1, height: 1 },
  });
  for &target in targets {
    target.history.damage_rect(extent, geom::Rect { x: x, y: y, width: width, height: 1 }, geom::apply_region_rect);
  }
}
