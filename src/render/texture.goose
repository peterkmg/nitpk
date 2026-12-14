// Copies borrowed SHM pixels into upload storage and samples immutable textures.
namespace render;

import .pipeline;
import src.core.pixels;

namespace vk = vulkan;

// Retained until the upload completes, independently of later sampling.
struct Upload {
  buffer: vk::Buffer = 0,
  memory: vk::Memory = 0,
}

// The pool owns the texture's single immutable descriptor set.
struct Texture {
  image: vk::Image = 0,
  memory: vk::Memory = 0,
  view: vk::ImageView = 0,
  pool: vk::DescriptorPool = 0,
  descriptor: vk::DescriptorSet = 0,
  width: u32 = 0,
  height: u32 = 0,
}

// Checks the entire visible byte span before any copy or allocation.
//
// **Parameters**
//
// - `pixels` — Compositor-owned BGRA or BGRX rows.
//
// **Returns**
//
// `true` if every visible row fits, including a final row without trailing padding.
// `false` for stale, empty, overlapping or truncated rows.
fn has_valid_rows(pixels: const core::PixelView&) -> bool {
  guard pixels.valid && pixels.width > 0 && pixels.height > 0 else { return false; }

  let row = (pixels.width as i64) * 4;
  guard pixels.stride >= row else { return false; }

  return (pixels.height as i64 - 1) * pixels.stride + row <= pixels.bytes.len;
}

// Packs visible bytes into a dedicated host-visible transfer source.
//
// **Parameters**
//
// - `device` — Open device with cached memory flags.
// - `pixels` — Borrowed rows.
// - `upload` — Empty owner, including partial resources on failure.
//
// **Returns**
//
// `true` when the bytes are ready for submission.
// `false` on invalid rows, occupied storage, buffer, allocation, mapping or flush failure.
fn stage_pixels(device: const Device&, pixels: const core::PixelView&, upload: Upload&) -> bool {
  guard upload.buffer == 0 && has_valid_rows(pixels) else { return false; }

  let handle = device.handle;
  let row = (pixels.width as i64) * 4;
  let bytes = row * pixels.height;

  let created = vk::create_buffer(handle, bytes as u64, vk::BUFFER_TRANSFER_SRC, upload.buffer);
  guard check_result("vkCreateBuffer", created) else { return false; }

  var size: u64 = 0;
  var bits: u32 = 0;

  vk::buffer_requirements(handle, upload.buffer, size, bits);

  let index = find_memory_type(device, bits, vk::MEMORY_HOST_VISIBLE);
  guard index >= 0 else {
    log::error("render", "no compatible host-visible memory for upload");
    return false;
  }

  let allocated = vk::allocate_memory(handle, size, index as u32, upload.memory);
  guard check_result("vkAllocateMemory", allocated) else { return false; }

  let bound = vk::bind_buffer_memory(handle, upload.buffer, upload.memory);
  guard check_result("vkBindBufferMemory", bound) else { return false; }

  var mapped: u64 = 0;
  guard check_result("vkMapMemory", vk::map_memory(handle, upload.memory, mapped)) else { return false; }
  defer vk::unmap_memory(handle, upload.memory);

  if row == pixels.stride {
    vk::write_mapped_bytes(mapped, 0, pixels.bytes[0], bytes as u64);
  } else {
    for y in pixels.height as i64 {
      vk::write_mapped_bytes(mapped, (y * row) as u64, pixels.bytes[y * pixels.stride], row as u64);
    }
  }

  if (device.memory_flags[index] & vk::MEMORY_HOST_COHERENT) == 0 {
    return check_result("vkFlushMappedMemoryRanges", vk::flush_memory(handle, upload.memory));
  }

  return true;
}

// Prepares a texture and its first upload without retaining the pixel borrow.
//
// **Parameters**
//
// - `device` — Open graphics device.
// - `pipeline` — Pipeline that supplies the shared sampler and format limits.
// - `pixels` — Private little-endian XRGB8888 or premultiplied ARGB8888.
// - `texture` — Empty owner for the sampled image and descriptor.
// - `upload` — Empty owner for the staging bytes.
//
// **Returns**
//
// `true` when both resources are ready for record_upload.
// `false` on invalid input, occupied owners or allocation failure, preserving both owners.
fn prepare_texture(
  device: const Device&,
  pipeline: const QuadPipeline&,
  pixels: const core::PixelView&,
  texture: Texture&,
  upload: Upload&,
) -> bool {
  guard device.handle != 0 && pipeline.handle != 0 && upload.buffer == 0 && texture.image == 0 else { return false; }
  guard has_valid_rows(pixels) else { return false; }

  let width = pixels.width as u32;
  let height = pixels.height as u32;

  guard width <= pipeline.max_width && height <= pipeline.max_height else { return false; }

  defer if texture.descriptor == 0 {
    close_upload(device, upload);
    close_texture(device, texture);
  }

  guard allocate_image(device, SAMPLED, width, height, texture.image, texture.memory) else { return false; }

  let alpha = match pixels.format {
    Xrgb8888 => vk::SWIZZLE_ONE,
    Argb8888 => vk::SWIZZLE_IDENTITY,
  };

  let handle = device.handle;
  let viewed = vk::create_color_view(handle, texture.image, SAMPLED.format, alpha, texture.view);

  guard check_result("vkCreateImageView", viewed) else { return false; }
  guard stage_pixels(device, pixels, upload) else { return false; }

  let pooled = vk::create_sampler_pool(handle, 1, texture.pool);
  guard check_result("vkCreateDescriptorPool", pooled) else { return false; }

  let allocated = vk::allocate_set(handle, texture.pool, pipeline.bindings, texture.descriptor);
  guard check_result("vkAllocateDescriptorSets", allocated) else { return false; }

  vk::write_sampler(handle, texture.descriptor, pipeline.sampler, texture.view, vk::LAYOUT_SHADER_READ);

  texture.width = width;
  texture.height = height;

  return true;
}

// Records the initial copy and makes its writes visible to later fragment samples.
//
// **Parameters**
//
// - `cmd` — Recording command buffer outside a render pass.
// - `texture` — Newly prepared destination.
// - `upload` — Matching staging buffer kept alive through completion.
fn record_upload(cmd: vk::CommandBuffer, texture: const Texture&, upload: const Upload&) {
  let dst = vk::LAYOUT_TRANSFER_DST;

  vk::image_barrier(cmd, texture.image, vk::LAYOUT_UNDEFINED, dst, vk::UNUSED, vk::COPY_WRITE);
  vk::copy_buffer_to_image(cmd, upload.buffer, texture.image, dst, texture.width, texture.height);
  vk::image_barrier(cmd, texture.image, dst, vk::LAYOUT_SHADER_READ, vk::COPY_WRITE, vk::SAMPLE_READ);
}

// Draws a one-to-one quad clipped by the target without rescaling its texture.
//
// **Parameters**
//
// - `cmd` — Command buffer inside begin_composite.
// - `pipeline` — Bound quad pipeline.
// - `target` — Active color attachment.
// - `texture` — Uploaded image.
// - `x` — Left edge in output pixels.
// - `y` — Top edge in output pixels.
fn draw_texture(
  cmd: vk::CommandBuffer,
  pipeline: const QuadPipeline&,
  target: const Target&,
  texture: const Texture&,
  x: i32,
  y: i32,
) {
  let sx: f32 = 2.0 / target.width;
  let sy: f32 = 2.0 / target.height;
  let rect: f32[4] = [x * sx - 1.0, y * sy - 1.0, texture.width * sx, texture.height * sy];

  vk::bind_graphics_set(cmd, pipeline.layout, texture.descriptor);
  vk::push_vertex_constants(cmd, pipeline.layout, rect[0], QUAD_BYTES);
  vk::draw(cmd, 4);
}

// Drops unsubmitted or retired staging storage.
//
// **Parameters**
//
// - `device` — Allocating device.
// - `upload` — Partial or complete owner, cleared for reuse.
fn close_upload(device: const Device&, upload: Upload&) {
  vk::destroy_buffer(device.handle, upload.buffer);
  vk::free_memory(device.handle, upload.memory);
  upload = Upload {};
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
