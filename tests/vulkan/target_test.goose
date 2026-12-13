// Offscreen color attachment lifetime and pixel checks on a real Vulkan device.
namespace target_test;

import goosetest;
import native.vulkan.vulkan;
import src.log.log;
import src.render.target;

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
  draw_and_read(t, device, target, true, pixels);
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
  draw_and_read(t, device, target, false, pixels);
  for byte in pixels {
    t.assert_eq(255, byte);
  }
}

// Synchronous readback belongs to the test. The renderer only records the color pass.
fn draw_and_read(
  t: goosetest::Test&,
  device: const render::Device&,
  target: const render::Target&,
  pattern: bool,
  pixels: u8[:],
) {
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
  record_frame(cmd, target, pattern, buffer);
  t.assert_eq(vk::SUCCESS, vk::end_commands(cmd));

  var fence: vk::Fence = 0;
  t.assert_eq(vk::SUCCESS, vk::create_fence(handle, fence));
  defer vk::destroy_fence(handle, fence);
  t.assert_eq(vk::SUCCESS, vk::submit(device.queue, cmd, fence));
  t.assert_eq(vk::SUCCESS, vk::wait_fence(handle, fence, 0xffffffffffffffff));

  var mapped: u64 = 0;
  t.assert_eq(vk::SUCCESS, vk::map_memory(handle, memory, mapped));
  defer vk::unmap_memory(handle, memory);

  if (device.memory_flags[index] & vk::MEMORY_HOST_COHERENT) == 0 {
    t.assert_eq(vk::SUCCESS, vk::invalidate_memory(handle, memory));
  }

  vk::copy_mapped_bytes(mapped, pixels[0], pixels.len as u64);
}

fn record_frame(cmd: vk::CommandBuffer, target: const render::Target&, pattern: bool, buffer: vk::Buffer) {
  let black: f32[4] = [0.0, 0.0, 0.0, 1.0];
  let white: f32[4] = [1.0, 1.0, 1.0, 1.0];
  let red: f32[4] = [1.0, 0.0, 0.0, 0.0];
  let green: f32[4] = [0.0, 1.0, 0.0, 1.0];
  let blue: f32[4] = [0.0, 0.0, 1.0, 1.0];

  if pattern {
    render::begin_redraw(cmd, target, black);
    vk::clear_color_rect(cmd, 0, 0, 3, 2, red);
    vk::clear_color_rect(cmd, 4, 1, 2, 2, green);
    vk::clear_color_rect(cmd, 1, 3, 4, 1, blue);
  } else {
    render::begin_redraw(cmd, target, white);
  }
  vk::end_rendering(cmd);

  let src = vk::LAYOUT_TRANSFER_SRC;
  vk::image_barrier(cmd, target.image, vk::LAYOUT_COLOR_ATTACHMENT, src, vk::COLOR_WRITE, vk::COPY_READ);
  vk::copy_image_to_buffer(cmd, target.image, src, buffer, target.width, target.height);
  vk::buffer_barrier(cmd, buffer, vk::COPY_WRITE, vk::HOST_READ);
}
