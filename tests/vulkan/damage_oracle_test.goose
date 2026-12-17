// Rotating-image oracle with a separate discard-and-clear attachment.
namespace damage_oracle_test;

import goosetest;
import src.core.pixels;
import src.geom.geom;
import src.render.texture;
import src.scene.damage;
import tests.common.upload;
import tests.common.vulkan;

// Separate reference and candidate attachments share only the input scene.
struct Oracle {
  targets: render::Target[3] = [render::Target {}; 3],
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
  var bytes: u8[140] = [0; 140];
  for i in 35 {
    bytes[4 * i] = (2 * i) as u8;
    bytes[4 * i + 1] = (200 - i) as u8;
  }
  let back = core::PixelView {
    valid: true,
    width: 7,
    height: 5,
    stride: 28,
    format: core::ShmFormat.Xrgb8888,
    bytes: bytes[..],
  };
  let red: u8[16] = [0, 0, 128, 128, 0, 0, 128, 128, 0, 0, 128, 128, 0, 0, 128, 128];
  let front = core::PixelView {
    valid: true,
    width: 2,
    height: 2,
    stride: 8,
    format: core::ShmFormat.Argb8888,
    bytes: red[..],
  };

  t.assert_true(vk_fixture::prepare_texture(device, layers.pipeline, back, layers.back, layers.back_upload));
  t.assert_true(vk_fixture::prepare_texture(device, layers.pipeline, front, layers.front, layers.front_upload));

  let base = geom::rect(0, 0, 7, 5);
  let overlay = geom::rect(1, 1, 2, 2);
  layers.quads.push(render::Quad {
    descriptor: layers.back.descriptor,
    bounds: base,
    clip: base
  });
  layers.quads.push(render::Quad {
    descriptor: layers.front.descriptor,
    bounds: overlay,
    clip: overlay
  });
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
  var actual: u8[192] = [0; 192];
  var expected: u8[192] = [0; 192];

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

  print("revision=", revision, " image=", index, " since=", target.history.revision, " clear=", partial.cleared,
    "/", full.cleared, " draw=", partial.drawn, "/", full.drawn, " different_bytes=", differences);
  for i in target.history.dirty.rect_count {
    let box = geom::region_rect(target.history.dirty, i);
    print("  repair ", box.x, ",", box.y, " ", box.width, "x", box.height);
  }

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
    scene::reset_history(target.history, 0);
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
  scene::reset_history(target.history, revision);
}

fn test_rotating_damage_matches_full_redraw(t: goosetest::Test&) {
  var device = render::Device {};
  t.assert_true(render::open_device(device));
  defer render::close_device(device);
  var oracle = Oracle {};
  let layers .= oracle.layers;
  t.assert_true(render::open_pipeline(device, layers.pipeline));
  defer {
    vk_fixture::close_upload(device, layers.front_upload);
    vk_fixture::close_upload(device, layers.back_upload);
    render::close_texture(device, layers.front);
    render::close_texture(device, layers.back);
    render::close_pipeline(device, layers.pipeline);
  }
  prepare_layers(t, device, layers);

  let targets .= oracle.targets;
  let reference .= oracle.reference;
  defer {
    for &target in targets { render::close_target(device, target); }
    render::close_target(device, reference);
  }

  t.assert_true(render::open_target(device, reference, 8, 6));
  for &target, index in targets {
    t.assert_true(render::open_target(device, target, 8, 6));
    compare_frame(t, device, oracle, index as u64 + 1, index);
  }

  exercise_rotation(t, device, oracle);

  render::close_target(device, reference);
  t.assert_true(render::open_target(device, reference, 6, 4));
  for &target, index in targets {
    render::close_target(device, target);
    t.assert_true(render::open_target(device, target, 6, 4));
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
  let extent = geom::rect(0, 0, 8, 6);
  // revision four changes a visible pixel without submitting any image
  add_marker(layers, targets, extent, 0, 0, 1);
  let prev = layers.quads[1].bounds;
  let next = geom::rect(6, 3, 2, 2);
  layers.quads[1].bounds = next;
  layers.quads[1].clip = next;
  for &target in targets {
    scene::damage_move(target.history, extent, prev, next);
  }
  compare_frame(t, device, oracle, 5, 0);

  add_marker(layers, targets, extent, 5, 0, 2147483647);
  compare_frame(t, device, oracle, 6, 1);
  compare_frame(t, device, oracle, 7, 2);
  compare_frame(t, device, oracle, 8, 0);

  add_marker(layers, targets, extent, 4, 4, 1);
  compare_frame(t, device, oracle, 9, 1);
  scene::reset_history(targets[2].history, 0);
  compare_frame(t, device, oracle, 10, 2);

  // simulate failure of a region allocation while another box is pending
  add_marker(layers, targets[1..], extent, 2, 0, 1);
  scene::damage_rect(targets[0].history, extent, geom::rect(2, 0, 1, 1)) {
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
  scene::damage_rect(targets[1].history, extent, prev, geom::apply_region_rect);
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
    bounds: geom::rect(x, y, 2, 2),
    clip: geom::rect(x, y, 1, 1),
  });
  for &target in targets {
    scene::damage_rect(target.history, extent, geom::rect(x, y, width, 1), geom::apply_region_rect);
  }
}
