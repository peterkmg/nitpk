// Copies borrowed SHM pixels into upload storage and samples immutable textures.
namespace vk_fixture;

import src.core.pixels;
import src.log.log;
import src.render.texture;

namespace vk = vulkan;

// Keep at most one 1080p staging allocation per test output, including alignment.
const MAX_RETAINED_UPLOAD: u64 = 8_388_608;

// Only buffer is visible to command recording. After the fence, parked owns the idle buffer.
struct Upload {
  buffer: vk::Buffer = 0,
  parked: vk::Buffer = 0,
  mapped: u64 = 0,
  capacity: i64 = 0,
  allocation: u64 = 0,
  coherent: bool = false,
  memory: vk::Memory = 0,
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

// Allocates and maps a transfer source.
//
// **Parameters**
//
// - `device` - Open graphics device.
// - `bytes` - Packed row storage required.
// - `upload` - Empty or retired owner, including partial resources on failure.
//
// **Returns**
//
// `true` when mapped, `false` on buffer, memory or mapping failure.
fn open_transfer(device: const render::Device&, bytes: i64, upload: Upload&) -> bool {
  let handle = device.handle;
  let created = vk::create_buffer(handle, bytes as u64, vk::BUFFER_TRANSFER_SRC, upload.buffer);
  guard render::check_result("vkCreateBuffer", created) else { return false; }

  var size: u64 = 0;
  var bits: u32 = 0;

  vk::buffer_requirements(handle, upload.buffer, size, bits);

  let index = render::find_memory_type(device, bits, vk::MEMORY_HOST_VISIBLE);
  guard index >= 0 else {
    log::error("render", "no compatible host-visible memory for upload");
    return false;
  }

  let allocated = vk::allocate_memory(handle, size, index as u32, upload.memory);
  guard render::check_result("vkAllocateMemory", allocated) else { return false; }

  let bound = vk::bind_buffer_memory(handle, upload.buffer, upload.memory);
  guard render::check_result("vkBindBufferMemory", bound) else { return false; }

  var mapped: u64 = 0;
  guard render::check_result("vkMapMemory", vk::map_memory(handle, upload.memory, mapped)) else { return false; }
  upload.mapped = mapped;
  upload.capacity = bytes;
  upload.allocation = size;
  upload.coherent = (device.memory_flags[index] & vk::MEMORY_HOST_COHERENT) != 0;
  return true;
}

// Packs visible bytes into a dedicated host-visible transfer source.
//
// **Parameters**
//
// - `device` — Open device with cached memory flags.
// - `pixels` — Borrowed rows.
// - `upload` — Empty or retired owner, including partial resources on failure.
//
// **Returns**
//
// `true` when the bytes are ready for submission.
// `false` on invalid rows, occupied storage, buffer, allocation, mapping or flush failure.
fn stage_pixels(device: const render::Device&, pixels: const core::PixelView&, upload: Upload&) -> bool {
  guard upload.buffer == 0 && has_valid_rows(pixels) else { return false; }

  let handle = device.handle;
  let row = (pixels.width as i64) * 4;
  let bytes = row * pixels.height;

  if upload.parked != 0 && upload.capacity != bytes { close_upload(device, upload); }

  if upload.parked != 0 {
    upload.buffer = upload.parked;
    upload.parked = 0;
  } else {
    guard open_transfer(device, bytes, upload) else { return false; }
  }

  let mapped = upload.mapped;
  if row == pixels.stride {
    vk::write_mapped_bytes(mapped, 0, pixels.bytes[0], bytes as u64);
  } else {
    for y in pixels.height as i64 {
      vk::write_mapped_bytes(mapped, (y * row) as u64, pixels.bytes[y * pixels.stride], row as u64);
    }
  }

  if !upload.coherent {
    return render::check_result("vkFlushMappedMemoryRanges", vk::flush_memory(handle, upload.memory));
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
// - `upload` — Empty or retired staging owner.
//
// **Returns**
//
// `true` when both resources are ready for record_upload.
// `false` on invalid input, occupied owners or allocation failure, cleaning up partial construction.
fn prepare_texture(
  device: const render::Device&,
  pipeline: const render::QuadPipeline&,
  pixels: const core::PixelView&,
  texture: render::Texture&,
  upload: Upload&,
) -> bool {
  guard device.handle != 0 && pipeline.handle != 0 && upload.buffer == 0 && texture.image == 0 else { return false; }
  guard has_valid_rows(pixels) else { return false; }

  let width = pixels.width as u32;
  let height = pixels.height as u32;

  guard render::open_sampled_texture(device, pipeline, width, height, pixels.format, texture) else {
    return false;
  }
  guard stage_pixels(device, pixels, upload) else {
    render::close_texture(device, texture);
    close_upload(device, upload);
    return false;
  }
  return true;
}

// Records the initial copy and makes its writes visible to later fragment samples.
//
// **Parameters**
//
// - `cmd` — Recording command buffer outside a render pass.
// - `texture` — Newly prepared destination.
// - `upload` — Matching staging buffer kept alive through completion.
fn record_upload(cmd: vk::CommandBuffer, texture: const render::Texture&, upload: const Upload&) {
  let dst = vk::LAYOUT_TRANSFER_DST;

  vk::image_barrier(cmd, texture.image, vk::LAYOUT_UNDEFINED, dst, vk::UNUSED, vk::COPY_WRITE);
  vk::copy_buffer_to_image(cmd, upload.buffer, texture.image, dst, texture.width, texture.height);
  vk::image_barrier(cmd, texture.image, dst, vk::LAYOUT_SHADER_READ, vk::COPY_WRITE, vk::SAMPLE_READ);
}

// Retires a completed upload so unchanged redraws skip the transfer.
//
// **Parameters**
//
// - `device` - Allocating device.
// - `upload` - Fixture staging owner after the render fence has signaled.
fn park_upload(device: const render::Device&, upload: Upload&) {
  if upload.buffer == 0 { return; }
  if upload.allocation > MAX_RETAINED_UPLOAD {
    close_upload(device, upload);
    return;
  }

  upload.parked = upload.buffer;
  upload.buffer = 0;
}

// Drops unsubmitted or retired staging storage.
//
// **Parameters**
//
// - `device` — Allocating device.
// - `upload` — Partial or complete owner, cleared for reuse.
fn close_upload(device: const render::Device&, upload: Upload&) {
  if upload.mapped != 0 { vk::unmap_memory(device.handle, upload.memory); }
  vk::destroy_buffer(device.handle, upload.parked);
  vk::destroy_buffer(device.handle, upload.buffer);
  vk::free_memory(device.handle, upload.memory);
  upload = Upload {};
}
