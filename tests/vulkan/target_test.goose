// Offscreen color attachment lifetime and pixel checks on a real Vulkan device.
namespace target_test;

import goosetest;
import native.vulkan;
import src.geom.geom;
import src.log.log;
import src.render.texture;
import tests.common.upload;
import tests.common.vulkan;

namespace vk = vulkan;

fn test_target_allocation_rollback(t: goosetest::Test&) {
  var device = render::Device {};
  t.assert_true(render::open_device(device));
  defer render::close_device(device);

  // simulate a device without compatible memory after vkCreateImage succeeds
  var target = render::Target {};
  let empty = render::Target {};
  let count = device.memory_count;
  device.memory_count = 0;

  let opened = {
    let level = log::get_level();
    defer log::set_level(level);
    log::set_level(log::Level.Off);
    render::open_target(device, target, 7, 5)
  };

  t.assert_false(opened);
  t.assert_struct_eq(empty, target);

  device.memory_count = count;
  t.assert_true(render::open_target(device, target, 7, 5));

  render::close_target(device, target);
  t.assert_struct_eq(empty, target);
}

fn test_full_redraw_replaces_previous_pixels(t: goosetest::Test&) {
  var device = render::Device {};
  t.assert_true(render::open_device(device));

  defer render::close_device(device);

  var target = render::Target {};
  t.assert_true(render::open_target(device, target, 7, 5));

  defer render::close_target(device, target);

  // an odd row width and asymmetric colors expose stride, orientation and channel mistakes
  var pixels: u8[140] = [0; 140];

  let pattern = vk_harness::Control.Pattern;
  vk_harness::draw_and_read(t, device, target, pattern, pixels);

  let rows = ["RRR....", "RRR.GG.", "....GG.", ".BBBB..", "......."];
  for row, y in rows {
    for color, x in row {
      let expected: u8[4] = match color {
        'R' => [255, 0, 0, 0],
        'G' => [0, 255, 0, 255],
        'B' => [0, 0, 255, 255],
        _ => [0, 0, 0, 255],
      };

      for value, channel in expected {
        t.assert_eq(value, pixels[(y * target.width + x) * 4 + channel]);
      }
    }
  }

  // a second full clear must discard every pixel of the first frame
  let clear = vk_harness::Control.White;
  vk_harness::draw_and_read(t, device, target, clear, pixels);

  for byte in pixels {
    t.assert_eq(255, byte);
  }
}

// Verifies cleanup after creating the destination but failing to stage its pixels.
//
// **Parameters**
//
// - `t` — Test assertions.
// - `device` — Device with memory flags temporarily masked.
// - `layers` — Empty texture and upload owners on an open pipeline.
// - `back` — Valid padded source.
fn check_upload_rollback(
  t: goosetest::Test&,
  device: render::Device&,
  layers: vk_harness::Layers&,
  back: const core::PixelView&,
) {
  // allow the device image and view, then deny staging memory
  let flags = device.memory_flags;
  defer device.memory_flags = flags;

  for &props in device.memory_flags {
    props &= ~vk::MEMORY_HOST_VISIBLE;
  }

  let opened = {
    let level = log::get_level();
    defer log::set_level(level);

    log::set_level(log::Level.Off);
    vk_fixture::prepare_texture(device, layers.pipeline, back, layers.back, layers.back_upload)
  };

  let empty_texture = render::Texture {};
  let empty_upload = vk_fixture::Upload {};

  t.assert_false(opened);
  t.assert_struct_eq(empty_texture, layers.back);
  t.assert_struct_eq(empty_upload, layers.back_upload);
}

fn test_sampled_shm_layers_and_upload_rollback(t: goosetest::Test&) {
  var device = render::Device {};
  t.assert_true(render::open_device(device));
  defer render::close_device(device);

  var target = render::Target {};
  t.assert_true(render::open_target(device, target, 5, 4));
  defer render::close_target(device, target);

  var layers = vk_harness::Layers {};
  t.assert_true(render::open_pipeline(device, layers.pipeline));
  defer {
    vk_fixture::close_upload(device, layers.front_upload);
    vk_fixture::close_upload(device, layers.back_upload);
    render::close_texture(device, layers.front);
    render::close_texture(device, layers.back);
    render::close_pipeline(device, layers.pipeline);
  }

  // use nonopaque X in BGRX and three poison bytes between rows
  let back_bytes: u8[35] = [
    4, 5, 6, 7, 0, 0, 255, 0, 0, 255, 0, 17, 255, 0, 0, 3, 222, 222, 222,
    9, 8, 7, 6, 255, 255, 255, 0, 0, 255, 255, 19, 255, 255, 0, 1,
  ];

  let back = core::PixelView {
    valid: true,
    width: 4,
    height: 2,
    stride: 19,
    format: core::ShmFormat.Xrgb8888,
    bytes: back_bytes[..],
  };

  check_upload_rollback(t, device, layers, back);
  t.assert_true(vk_fixture::prepare_texture(device, layers.pipeline, back, layers.back, layers.back_upload));

  // premultiplied BGRA, including both alpha endpoints and their immediate neighbors
  let front_bytes: u8[36] = [
    0, 0, 128, 128, 0, 0, 0, 0, 0, 255, 0, 255,
    0, 64, 32, 64, 55, 0, 30, 200, 0, 0, 1, 1,
    0, 0, 0, 255, 128, 128, 128, 128, 0, 0, 254, 254,
  ];

  let front = core::PixelView {
    valid: true,
    width: 3,
    height: 3,
    stride: 12,
    format: core::ShmFormat.Argb8888,
    bytes: front_bytes[..],
  };

  // exercise explicit flushing even when all host memory is coherent
  let flags = device.memory_flags;
  for &props in device.memory_flags {
    props &= ~vk::MEMORY_HOST_COHERENT;
  }

  t.assert_true(vk_fixture::prepare_texture(device, layers.pipeline, front, layers.front, layers.front_upload));

  device.memory_flags = flags;

  check_composite(t, device, target, layers);
}

// Checks literal RGBA rows before and after releasing both staging buffers.
//
// **Parameters**
//
// - `t` — Test assertions.
// - `device` — Open device and submission queue.
// - `target` — Reusable five by four attachment.
// - `layers` — Both prepared textures and their initial uploads.
fn check_composite(
  t: goosetest::Test&,
  device: const render::Device&,
  target: const render::Target&,
  layers: vk_harness::Layers&,
) {
  let base = geom::rect(-1, 1, 4, 2);
  let overlay = geom::rect(2, 1, 3, 3);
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

  // independent RGBA rows, including translucent red over blue and green over cyan
  let expected: u8[80] = [
    0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 255, 255,
    255, 0, 0, 255, 0, 255, 0, 255, 128, 0, 127, 255, 0, 0, 255, 255, 0, 255, 0, 255,
    255, 255, 255, 255, 255, 255, 0, 255, 32, 255, 191, 255, 30, 0, 110, 255, 1, 0, 254, 255,
    0, 0, 255, 255, 0, 0, 255, 255, 0, 0, 0, 255, 128, 128, 255, 255, 254, 0, 1, 255,
  ];
  var pixels: u8[80] = [0; 80];
  for frame in 2 {
    if frame == 1 {
      vk_fixture::close_upload(device, layers.back_upload);
      vk_fixture::close_upload(device, layers.front_upload);
    }

    vk_harness::draw_and_read(t, device, target, layers, pixels);

    for value, i in expected {
      t.assert_eq(value, pixels[i]);
    }
  }
}
