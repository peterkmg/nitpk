// Allocate sampled images and their views.
namespace render;

import os;

import .pipeline;
import src.log.log;
import src.wayland.pixels;

namespace vk = vulkan;

// Draw commands borrow the view until their submission retires.
struct Texture {
  format: wayland::ShmFormat = wayland::ShmFormat.Xrgb8888,
  image: vk::Image = 0,
  memory: vk::Memory = 0,
  view: vk::ImageView = 0,
  width: u32 = 0,
  height: u32 = 0,
}

// Allocates a sampled texture matching `(width, height, format)` without staging pixels.
//
// **Parameters**
//
// - `device` — Logical Vulkan device.
// - `pipeline` — Textured quad pipeline supplying the sampled image limits.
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
  vk::destroy_image_view(device.handle, texture.view);
  vk::destroy_image(device.handle, texture.image);
  vk::free_memory(device.handle, texture.memory);
  texture = Texture {};
}

// Keep at most three retired small textures for recurring resize dimensions.
// Only upload destinations enter this cache. Imported images and captions have separate owners.
const SPARE_TEXTURES: i64 = 3;
const SPARE_LIMIT: u64 = 2 * 1024 * 1024;

struct TextureCache {
  slots: Texture[SPARE_TEXTURES] = default<Texture[SPARE_TEXTURES]>(),
  count: i64 = 0,
}

fn clear_spares(device: const Device&, cache: TextureCache&) {
  for i in cache.count { device.close_texture(cache.slots[i]); }
  cache.count = 0;
}

// Take only storage. The next user must upload a complete image before sampling it.
fn take_spare(cache: TextureCache&, width: u32, height: u32, format: wayland::ShmFormat) -> Texture {
  for i in cache.count {
    let candidate = cache.slots[i];
    if candidate.width != width || candidate.height != height || candidate.format != format { continue; }

    cache.count -= 1;
    for j in i..cache.count { cache.slots[j] = cache.slots[j + 1]; }
    cache.slots[cache.count] = Texture {};
    return candidate;
  }

  return Texture {};
}

fn retire_texture(device: const Device&, cache: TextureCache&, texture: Texture&) {
  if texture.image == 0 { return; }

  var bytes: u64 = 0;
  var types: u32 = 0;
  vk::image_requirements(device.handle, texture.image, bytes, types);
  if bytes > SPARE_LIMIT {
    device.close_texture(texture);
    return;
  }

  if cache.count == SPARE_TEXTURES {
    device.close_texture(cache.slots[0]);
    cache.count -= 1;
    for i in cache.count { cache.slots[i] = cache.slots[i + 1]; }
  }

  cache.slots[cache.count] = texture;
  cache.count += 1;
  texture = Texture {};
}

// The previous submission has retired. Invalidate the content identity even on a storage hit.
fn replace_texture(
  device: const Device&,
  out: Renderer&,
  width: u32,
  height: u32,
  format: wayland::ShmFormat,
  texture: Texture&,
) -> bool {
  let tracing = out.layers.len == 0 && log::frame_trace_enabled();
  let start = if tracing { clock_ns() } else { 0 };
  let spare = out.spares.take_spare(width, height, format);
  device.retire_texture(out.spares, texture);

  let retired = if tracing { clock_ns() } else { 0 };
  if tracing { out.trace.tex_close_ns = retired - start; }

  if spare.image != 0 {
    texture = spare;
  } else if !device.open_sampled_texture(out.pipeline, width, height, format, texture) {
    // release the reserve and retry once if allocation failed under pressure
    guard out.spares.count > 0 else { return false; }
    device.clear_spares(out.spares);
    guard device.open_sampled_texture(out.pipeline, width, height, format, texture) else { return false; }
  }

  if tracing { out.trace.tex_alloc_ns = clock_ns() - retired; }
  return true;
}
