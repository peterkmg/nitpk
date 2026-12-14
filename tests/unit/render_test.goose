// Vulkan memory selection, surface configuration and presentation lifetimes.
namespace render_test;

import goosetest;
import native.vulkan;
import src.render.swapchain;
import src.render.texture;

namespace vk = vulkan;

fn test_find_memory_type_checks_mask_and_flags(t: goosetest::Test&) {
  var device = render::Device {};
  let required = vk::MEMORY_HOST_VISIBLE | vk::MEMORY_HOST_COHERENT;
  device.memory_count = 32;
  device.memory_flags[0] = required;
  device.memory_flags[1] = vk::MEMORY_HOST_VISIBLE;
  device.memory_flags[31] = required | vk::MEMORY_DEVICE_LOCAL;

  // the resource excludes type 0 and type 1 is only a partial match
  t.assert_eq(31, render::find_memory_type(device, 0x80000002, required));
  t.assert_eq(-1, render::find_memory_type(device, 2, required));
  t.assert_eq(1, render::find_memory_type(device, 2, vk::MEMORY_HOST_VISIBLE));

  // out-of-range memory_count fails cleanly without indexing past memory_flags
  device.memory_count = 33;
  t.assert_eq(-1, render::find_memory_type(device, 0xFFFFFFFF, required));
}

fn test_swapchain_capabilities(t: goosetest::Test&) {
  var caps = vk::Capabilities {
    width: vk::VARIABLE_EXTENT,
    height: vk::VARIABLE_EXTENT,
    min_width: 8,
    min_height: 8,
    max_width: 800,
    max_height: 600,
    min_count: 2,
    max_count: 2,
    transform: 1,
    usage: vk::IMAGE_COLOR_ATTACHMENT,
    alpha: vk::ALPHA_OPAQUE,
  };

  let formats = [
    vk::SurfaceFormat {
      format: vk::FORMAT_BGRA8_UNORM
    },
    vk::SurfaceFormat {
      format: vk::FORMAT_RGBA8_UNORM,
      space: 1
    },
    vk::SurfaceFormat {
      format: vk::FORMAT_RGBA8_UNORM
    },
  ];

  var config = vk::SwapchainConfig {};
  t.assert_true(render::choose_config(caps, formats[..2], 900, 2, config));
  t.assert_eq(vk::FORMAT_BGRA8_UNORM, config.format);
  t.assert_eq(800, config.width);
  t.assert_eq(8, config.height);
  t.assert_eq(2, config.count);

  caps.max_count = 0;
  caps.width = 700;
  caps.height = 500;
  t.assert_true(render::choose_config(caps, formats, 400, 300, config));
  t.assert_eq(vk::FORMAT_RGBA8_UNORM, config.format);
  t.assert_eq(700, config.width);
  t.assert_eq(500, config.height);
  t.assert_eq(3, config.count);
  t.assert_eq(vk::FIFO, config.mode);
  t.assert_eq(0, config.clipped);

  let valid = config;
  t.assert_false(render::choose_config(caps, formats[1..2], 400, 300, config));

  caps.usage = vk::IMAGE_TRANSFER_SRC;
  t.assert_false(render::choose_config(caps, formats, 400, 300, config));

  caps.usage = vk::IMAGE_COLOR_ATTACHMENT;
  caps.alpha = 0;
  t.assert_false(render::choose_config(caps, formats, 400, 300, config));

  caps.alpha = vk::ALPHA_OPAQUE;
  caps.width = 0;
  t.assert_false(render::choose_config(caps, formats, 400, 300, config));
  t.assert_struct_eq(valid, config);
}

fn test_rejected_present_still_owns_its_wait(t: goosetest::Test&) {
  let acquired = [vk::SUCCESS, vk::SUBOPTIMAL];
  for result in acquired {
    t.assert_true(render::has_image(result));
    t.assert_true(render::has_present_wait(result));
  }

  let unavailable = [vk::NOT_READY, vk::TIMEOUT, vk::OUT_OF_DATE, vk::SURFACE_LOST];
  for result in unavailable {
    t.assert_false(render::has_image(result));
  }

  t.assert_true(render::has_present_wait(vk::OUT_OF_DATE));
  t.assert_true(render::has_present_wait(vk::SURFACE_LOST));
  t.assert_false(render::has_present_wait(-1));

  // a completed render alone cannot release views or reuse the semaphore
  var device = render::Device {};
  var out = render::Presenter {};
  out.queued = true;
  t.assert_false(render::replace_swapchain(device, out, 700, 500));
  t.assert_true(render::present_scene(device, out) == render::FrameResult.Failed);
}

fn test_visible_pixel_span(t: goosetest::Test&) {
  let bytes: u8[17] = [0; 17];
  var view = core::PixelView {
    valid: true,
    width: 2,
    height: 2,
    stride: 9,
    bytes: bytes[..],
  };

  t.assert_true(render::has_valid_rows(view));
  view.bytes = bytes[..16];
  t.assert_false(render::has_valid_rows(view));

  view.stride = 7;
  t.assert_false(render::has_valid_rows(view));

  view.stride = 8;
  view.valid = false;
  t.assert_false(render::has_valid_rows(view));

  view.valid = true;
  view.height = 0;
  t.assert_false(render::has_valid_rows(view));

  view.height = 2147483647;
  view.stride = 2147483647;
  t.assert_false(render::has_valid_rows(view));

  view.width = 2147483647;
  t.assert_false(render::has_valid_rows(view));
}

// Forces odd-offset packing (offsetof == 1) for Vulkan handles passed across the C boundary.
struct OddPackedHandles {
  lead: u8 = 0,
  instance: vk::Instance = 0,
  shader: vk::Shader = 0,
}

fn test_vulkan_shim_extension_and_shader_guards(t: goosetest::Test&) {
  var handles = OddPackedHandles {};
  var empty_ext: u8[>..] = [];

  // empty buffer with nonzero extension count must be rejected before vkCreateInstance
  t.assert_eq(-7, vk::create_instance(vk::API_1_3, empty_ext, 1, handles.instance));
  t.assert_eq(0, handles.instance);

  // unterminated extension bytes must be rejected
  let unterminated = "VK_KHR_surface";
  t.assert_eq(-7, vk::create_instance(vk::API_1_3, unterminated, 1, handles.instance));
  t.assert_eq(0, handles.instance);

  // packed extension list exceeding shim_vk_max_extensions (32) must be rejected
  var too_many: u8[>..] = [];
  for _ in 33 {
    vk::append_extension(too_many, vk::EXT_KHR_SURFACE);
  }
  t.assert_eq(-7, vk::create_instance(vk::API_1_3, too_many, 33, handles.instance));
  t.assert_eq(0, handles.instance);

  // invalid SPIR-V sizes must be rejected without touching Vulkan
  let odd_bytes: u8[3] = [1, 2, 3];
  t.assert_eq(vk::ERROR_INITIALIZATION_FAILED, vk::create_shader(0, empty_ext, handles.shader));
  t.assert_eq(vk::ERROR_INITIALIZATION_FAILED, vk::create_shader(0, odd_bytes, handles.shader));
  t.assert_eq(0, handles.shader);
}
