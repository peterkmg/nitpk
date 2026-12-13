// Vulkan memory selection with synthetic device properties.
namespace render_test;

import goosetest;
import native.vulkan.vulkan;
import src.render.device;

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
}
