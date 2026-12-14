// Offscreen color attachment lifetime and pixel checks on a real Vulkan device.
namespace target_test;

import goosetest;
import native.vulkan;
import src.geom.geom;
import src.log.log;
import src.render.texture;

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

  let pattern = Control.Pattern;
  draw_and_read(t, device, target, pattern, pixels);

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
  let clear = Control.White;
  draw_and_read(t, device, target, clear, pixels);

  for byte in pixels {
    t.assert_eq(255, byte);
  }
}

// Synchronous readback belongs to the test. The renderer only records the color pass.
//
// **Parameters**
//
// - `t` — Test assertions.
// - `device` — Open device and submission queue.
// - `target` — Attachment to render and copy.
// - `scene` — Input to the pass recorder.
// - `pixels` — Tightly packed RGBA readback.
// - `Scene` — Type of the pass input.
//
// **Returns**
//
// Pixel coverage reported by the recorded scene, or zero for control frames.
fn draw_and_read<Scene>(
  t: goosetest::Test&,
  device: const render::Device&,
  target: const render::Target&,
  scene: const Scene&,
  pixels: u8[:],
) -> render::Coverage {
  let handle = device.handle;
  t.assert_eq(target.width * target.height * 4, pixels.len as u32);

  var buffer: vk::Buffer = 0;
  var memory: vk::Memory = 0;
  t.assert_eq(vk::SUCCESS, vk::create_buffer(handle, pixels.len as u64, vk::BUFFER_TRANSFER_DST, buffer));

  defer {
    vk::destroy_buffer(handle, buffer);
    vk::free_memory(handle, memory);
  }

  var size: u64 = 0;
  var bits: u32 = 0;

  vk::buffer_requirements(handle, buffer, size, bits);

  let index = render::find_memory_type(device, bits, vk::MEMORY_HOST_VISIBLE);
  t.assert_true(index >= 0);
  t.assert_eq(vk::SUCCESS, vk::allocate_memory(handle, size, index as u32, memory));
  t.assert_eq(vk::SUCCESS, vk::bind_buffer_memory(handle, buffer, memory));

  var pool: vk::CommandPool = 0;
  t.assert_eq(vk::SUCCESS, vk::create_command_pool(handle, device.family, pool));
  defer vk::destroy_command_pool(handle, pool);

  var cmd: vk::CommandBuffer = 0;
  t.assert_eq(vk::SUCCESS, vk::allocate_command_buffer(handle, pool, cmd));
  t.assert_eq(vk::SUCCESS, vk::begin_commands(cmd));

  let coverage = record_frame(cmd, target, scene);

  let src = vk::LAYOUT_TRANSFER_SRC;
  vk::image_barrier(cmd, target.image, vk::LAYOUT_COLOR_ATTACHMENT, src, vk::COLOR_WRITE, vk::COPY_READ);
  vk::copy_image_to_buffer(cmd, target.image, src, buffer, target.width, target.height);
  // leave the image in the same layout as a normal completed color pass
  vk::image_barrier(cmd, target.image, src, vk::LAYOUT_COLOR_ATTACHMENT, vk::COPY_READ, vk::COLOR_BLEND);
  vk::buffer_barrier(cmd, buffer, vk::COPY_WRITE, vk::HOST_READ);

  t.assert_eq(vk::SUCCESS, vk::end_commands(cmd));

  var fence: vk::Fence = 0;
  t.assert_eq(vk::SUCCESS, vk::create_fence(handle, fence));

  defer vk::destroy_fence(handle, fence);

  t.assert_eq(vk::SUCCESS, vk::submit(device.queue, cmd, fence, 0));
  t.assert_eq(vk::SUCCESS, vk::wait_fence(handle, fence, vk::WAIT_FOREVER));

  var mapped: u64 = 0;
  t.assert_eq(vk::SUCCESS, vk::map_memory(handle, memory, mapped));

  defer vk::unmap_memory(handle, memory);

  if (device.memory_flags[index] & vk::MEMORY_HOST_COHERENT) == 0 {
    t.assert_eq(vk::SUCCESS, vk::invalidate_memory(handle, memory));
  }

  vk::copy_mapped_bytes(mapped, pixels[0], pixels.len as u64);
  return coverage;
}

// Existing preserves an already submitted color pass for test-only readback.
enum Control {
  Pattern,
  White,
  Existing,
}

// Scales the asymmetric 7 by 5 readback pattern to a full attachment.
//
// **Parameters**
//
// - `cmd` — Recording command buffer.
// - `target` — Acquired or offscreen color attachment.
fn draw_pattern(cmd: vk::CommandBuffer, target: const render::Target&) {
  let black: f32[4] = [0.0, 0.0, 0.0, 1.0];
  let red: f32[4] = [1.0, 0.0, 0.0, 0.0];
  let green: f32[4] = [0.0, 1.0, 0.0, 1.0];
  let blue: f32[4] = [0.0, 0.0, 1.0, 1.0];
  let w = target.width / 7;
  let h = target.height / 5;

  render::begin_redraw(cmd, target, black);

  if w != 0 && h != 0 {
    vk::clear_color_rect(cmd, 0, 0, 3 * w, 2 * h, red);
    vk::clear_color_rect(cmd, (4 * w) as i32, h as i32, 2 * w, 2 * h, green);
    vk::clear_color_rect(cmd, w as i32, (3 * h) as i32, 4 * w, h, blue);
  }

  vk::end_rendering(cmd);
}

// Records a control frame or leaves the completed target untouched.
//
// **Parameters**
//
// - `cmd` — Recording command buffer.
// - `target` — Active test attachment.
// - `control` — Selects a pattern, a white clear or an existing pass.
//
// **Returns**
//
// Zero textured scene coverage.
fn record_frame(cmd: vk::CommandBuffer, target: const render::Target&, control: Control) -> render::Coverage {
  if control == Control.Pattern {
    draw_pattern(cmd, target);
  } else if control == Control.White {
    let white: f32[4] = [1.0, 1.0, 1.0, 1.0];
    render::begin_redraw(cmd, target, white);
    vk::end_rendering(cmd);
  }

  return render::Coverage {};
}

// The two staging buffers retire before the second pass.
struct Layers {
  quads: render::Quad[..6] = [],
  pipeline: render::QuadPipeline = render::QuadPipeline {},
  back: render::Texture = render::Texture {},
  front: render::Texture = render::Texture {},
  back_upload: render::Upload = render::Upload {},
  front_upload: render::Upload = render::Upload {},
}

// Uploads both textures on first use and records the ordered scene.
//
// **Parameters**
//
// - `cmd` — Recording command buffer.
// - `target` — Destination RGBA attachment.
// - `layers` — Prepared or previously uploaded textures.
//
// **Returns**
//
// Clear and draw coverage of the recorded scene.
fn record_frame(cmd: vk::CommandBuffer, target: const render::Target&, layers: const Layers&) -> render::Coverage {
  if layers.back_upload.buffer != 0 {
    render::record_upload(cmd, layers.back, layers.back_upload);
    render::record_upload(cmd, layers.front, layers.front_upload);
  }

  let blue: f32[4] = [0.0, 0.0, 1.0, 1.0];
  return render::composite(cmd, layers.pipeline, target, blue, layers.quads);
}

// Verifies cleanup after creating the destination but failing to stage its pixels.
//
// **Parameters**
//
// - `t` — Test assertions.
// - `device` — Device with memory flags temporarily masked.
// - `layers` — Empty texture and upload owners on an open pipeline.
// - `back` — Valid padded source.
fn check_upload_rollback(t: goosetest::Test&, device: render::Device&, layers: Layers&, back: const core::PixelView&) {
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
    render::prepare_texture(device, layers.pipeline, back, layers.back, layers.back_upload)
  };

  let empty_texture = render::Texture {};
  let empty_upload = render::Upload {};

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

  var layers = Layers {};
  t.assert_true(render::open_pipeline(device, layers.pipeline));
  defer {
    render::close_upload(device, layers.front_upload);
    render::close_upload(device, layers.back_upload);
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
  t.assert_true(render::prepare_texture(device, layers.pipeline, back, layers.back, layers.back_upload));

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

  t.assert_true(render::prepare_texture(device, layers.pipeline, front, layers.front, layers.front_upload));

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
fn check_composite(t: goosetest::Test&, device: const render::Device&, target: const render::Target&, layers: Layers&) {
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
      render::close_upload(device, layers.back_upload);
      render::close_upload(device, layers.front_upload);
    }

    draw_and_read(t, device, target, layers, pixels);

    for value, i in expected {
      t.assert_eq(value, pixels[i]);
    }
  }
}
