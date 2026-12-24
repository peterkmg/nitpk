// Allocate sampled images and their immutable descriptor sets.
namespace render;

import .pipeline;
import src.wayland.pixels;

namespace vk = vulkan;

// The pool owns the texture's single immutable descriptor set.
struct Texture {
  format: wayland::ShmFormat = wayland::ShmFormat.Xrgb8888,
  image: vk::Image = 0,
  memory: vk::Memory = 0,
  view: vk::ImageView = 0,
  pool: vk::DescriptorPool = 0,
  descriptor: vk::DescriptorSet = 0,
  width: u32 = 0,
  height: u32 = 0,
}

// Allocates a sampled texture matching `(width, height, format)` without staging pixels.
//
// **Parameters**
//
// - `device` — Logical Vulkan device.
// - `pipeline` — Textured quad pipeline supplying descriptor layout and sampler.
// - `width` — Texture width in pixels.
// - `height` — Texture height in pixels.
// - `format` — Source SHM pixel format determining alpha swizzle.
// - `texture` — Empty texture owner populated on success.
//
// **Returns**
//
// `true` on success, `false` on validation or Vulkan allocation failure.
fn open_sampled_texture(
  device: const Device&,
  pipeline: const QuadPipeline&,
  width: u32,
  height: u32,
  format: wayland::ShmFormat,
  texture: Texture&,
) -> bool {
  guard device.handle != 0 && pipeline.handle != 0 && texture.image == 0 else { return false; }
  guard width > 0 && height > 0 && width <= pipeline.max_width && height <= pipeline.max_height else { return false; }

  var ok = false;
  defer if !ok {
    device.close_texture(texture);
  }

  guard device.allocate_image(SAMPLED, width, height, texture.image, texture.memory) else { return false; }

  let alpha = match format {
    Xrgb8888 => vk::SWIZZLE_ONE,
    Argb8888 => vk::SWIZZLE_IDENTITY,
  };

  let handle = device.handle;
  let viewed = vk::create_color_view(handle, texture.image, SAMPLED.format, alpha, texture.view);
  guard check_result("vkCreateImageView", viewed) else { return false; }

  let pooled = vk::create_sampler_pool(handle, 1, texture.pool);
  guard check_result("vkCreateDescriptorPool", pooled) else { return false; }

  let set_res = vk::allocate_set(handle, texture.pool, pipeline.bindings, texture.descriptor);
  guard check_result("vkAllocateDescriptorSets", set_res) else { return false; }

  vk::write_sampler(handle, texture.descriptor, pipeline.sampler, texture.view, vk::LAYOUT_SHADER_READ);

  texture.format = format;
  texture.width = width;
  texture.height = height;
  ok = true;

  return true;
}

// Releases a texture after its final reader retires or preparation fails.
//
// **Parameters**
//
// - `device` — Allocating device.
// - `texture` — Partial or complete owner, cleared for reuse.
fn close_texture(device: const Device&, texture: Texture&) {
  vk::destroy_descriptor_pool(device.handle, texture.pool);
  vk::destroy_image_view(device.handle, texture.view);
  vk::destroy_image(device.handle, texture.image);
  vk::free_memory(device.handle, texture.memory);
  texture = Texture {};
}
