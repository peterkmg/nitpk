// Own the mapped slot pool and prepare a source for the shared recorder.
namespace render;

import .texture;
import native.vulkan;
import src.ds.handle;
import src.geom.geom;
import src.platform.os;
import src.scene.latch;
import src.wayland.state;

namespace vk = vulkan;

const FALLBACK_RETAIN_MAX_BYTES: i64 = 8 * 1024 * 1024;

// One persistently mapped host-visible staging buffer owned by the renderer.
struct DirectStaging {
  buffer: vk::Buffer = 0,
  memory: vk::Memory = 0,
  mapped: u64 = 0,
  capacity: i64 = 0,
  coherent: bool = false,
}

// Allocates a persistently mapped host-visible staging buffer shared across graphics and transfer queues.
//
// **Parameters**
//
// - `device` — Logical Vulkan device.
// - `bytes` — Required capacity in bytes.
// - `out` — Staging slot populated on success.
// - `addressable` — Allocate shader-readable parameters instead of a transfer source.
//
// **Returns**
//
// `true` on success, `false` on allocation or mapping failure.
fn open_direct_staging(device: const Device&, bytes: i64, out: DirectStaging&, addressable: bool = false) -> bool {
  guard !addressable || device.buffer_address else { return false; }

  let usage = if addressable { vk::BUFFER_SHADER_DEVICE_ADDRESS } else { vk::BUFFER_TRANSFER_SRC };
  let handle = device.handle;
  let created = vk::create_buffer(handle, bytes as u64, usage, out.buffer, device.transfer);
  guard check_result("vkCreateBuffer", created) else { return false; }

  var size: u64 = 0;
  var bits: u32 = 0;
  vk::buffer_requirements(handle, out.buffer, size, bits);

  let required = vk::MEMORY_HOST_VISIBLE | vk::MEMORY_HOST_COHERENT;
  var index = device.find_memory_type(bits, required);
  if index < 0 {
    index = device.find_memory_type(bits, vk::MEMORY_HOST_VISIBLE);
  }

  guard index >= 0 else {
    vk::destroy_buffer(handle, out.buffer);
    out = DirectStaging {};
    return false;
  }

  var opened = false;
  defer if !opened { device.close_direct_staging(out); }

  let allocated = vk::allocate_memory(handle, size, index as u32, out.memory, addressable);
  guard check_result("vkAllocateMemory", allocated) else {
    return false;
  }
  guard check_result("vkBindBufferMemory", vk::bind_buffer_memory(handle, out.buffer, out.memory)) else {
    return false;
  }
  guard check_result("vkMapMemory", vk::map_memory(handle, out.memory, out.mapped)) else {
    return false;
  }

  opened = true;
  out.capacity = bytes;
  out.coherent = (device.memory_flags[index] & vk::MEMORY_HOST_COHERENT) != 0;

  return true;
}

// Releases a persistently mapped direct staging allocation.
//
// **Parameters**
//
// - `device` — Logical Vulkan device.
// - `slot` — Staging allocation to unmap and free.
fn close_direct_staging(device: const Device&, slot: DirectStaging&) {
  if slot.mapped != 0 {
    vk::unmap_memory(device.handle, slot.memory);
  }

  vk::destroy_buffer(device.handle, slot.buffer);
  vk::free_memory(device.handle, slot.memory);

  slot = DirectStaging {};
}

// Copies a non-direct (worker or pool) SHM image into the renderer's reusable fallback staging buffer.
fn stage_fallback_image(
  device: const Device&,
  staging: DirectStaging&,
  state: wayland::State&,
  img: const wayland::ShmImage&,
  bytes: i64,
) -> bool {
  if staging.buffer != 0
    && (staging.capacity < bytes
      || (staging.capacity > FALLBACK_RETAIN_MAX_BYTES && bytes <= FALLBACK_RETAIN_MAX_BYTES)
      || bytes * 2 <= staging.capacity) {
        device.close_direct_staging(staging);
  }

  if staging.buffer == 0 && !device.open_direct_staging(bytes, staging) { return false; }

  if img.mmap_addr != 0 {
    platform::copy_mapping(staging.mapped, img.mmap_addr, bytes as u64);
  } else {
    let pool = state.pixels;
    guard pool && img.pixel_off >= 0 && img.pixel_off <= pool.items.len - bytes else { return false; }

    vk::write_mapped_bytes(staging.mapped, 0, pool.items[img.pixel_off], bytes as u64);
  }

  if !staging.coherent {
    return check_result("vkFlushMappedMemoryRanges", vk::flush_memory(device.handle, staging.memory));
  }

  return true;
}

// Each source referenced by the command buffer needs independent staging until the fence.
fn stage_pixels(
  device: const Device&,
  out: Renderer&,
  state: wayland::State&,
  img: const wayland::ShmImage&,
  staging: DirectStaging&,
  frame: Frame&,
) -> bool {
  if img.direct_slot >= 0 && img.direct_slot < wayland::DIRECT_SLOT_COUNT {
    let slot = img.direct_slot as i64;

    if !out.direct[slot].coherent {
      let flushed = vk::flush_memory(device.handle, out.direct[slot].memory);
      guard check_result("vkFlushMappedMemoryRanges", flushed) else { return false; }
    }

    frame.direct_slot = img.direct_slot;
    frame.direct_opaque = img.direct_opaque;
    frame.src_buf = out.direct[slot].buffer;
  } else {
    guard device.stage_fallback_image(staging, state, img, img.byte_len) else { return false; }

    frame.src_buf = staging.buffer;
  }

  return true;
}

// Ensures the single-surface texture, stages pixels (or marks saved-target restore), and computes upload damage.
fn stage_source(
  device: const Device&,
  out: Renderer&,
  state: wayland::State&,
  frame: Frame&,
) -> bool {
  let img = state.shm_images.live_slot(frame.snapshot.image);
  guard img else { return false; }

  frame.img_format = img.format;
  if out.texture.view != 0
    && (out.texture.format != img.format
      || out.texture.width != img.width as u32
      || out.texture.height != img.height as u32) {
        guard device.disarm_pipe_upload(out, state) else { return false; }
  }
  let changed, ok = device.ensure_texture(out, img.width as u32, img.height as u32, img.format);
  guard ok else { return false; }

  let tex_matches = !changed
    && out.tex_epoch == out.epoch
    && out.tex_surface.same_handle(frame.snapshot.surface)
    && out.tex_image.same_handle(frame.snapshot.image);

  if tex_matches {
    return true;
  }

  if frame.snapshot.image.same_handle(out.last.image)
    && out.saved != 0
    && out.saved_epoch == out.epoch
    && out.saved_surface.same_handle(frame.snapshot.surface)
    && out.saved_image.same_handle(frame.snapshot.image) {
      frame.restore_saved_full = true;
      return true;
  }

  guard device.stage_pixels(out, state, img, out.fallback, frame) else { return false; }

  if !changed {
    frame.upload_area = state.upload_damage(img, out.last, frame.snapshot);
  }

  return true;
}

// Partial uploads require adjacent, identity-mapped source pixels in compatible storage.
fn upload_damage(
  state: wayland::State&,
  img: const wayland::ShmImage&,
  prev: const scene::Snapshot&,
  next: const scene::Snapshot&,
) -> geom::Rect {
  let consecutive = prev.surface.same_handle(next.surface)
    && next.commit > prev.commit
    && next.commit - prev.commit == 1;
  guard consecutive else { return geom::Rect {}; }

  let identity = next.mapping.identity_sampling(next.pixels) && prev.mapping.identity_sampling(prev.pixels);
  guard identity else { return geom::Rect {}; }

  if img.damage_area.width > 0 { return img.damage_area; }

  let current = state.surfaces.live_slot(next.surface);
  guard current else { return geom::Rect {}; }

  let damage .= current.current.damage;
  if damage.rect_count == 0 { return geom::Rect {}; }

  let limits = geom::Rect { width: next.pixels.width, height: next.pixels.height };
  let area = damage.region_bounds(limits);
  if area.width <= 0 || (area.x == 0 && area.y == 0 && area.width == limits.width && area.height == limits.height) {
    return geom::Rect {};
  }

  return area;
}
