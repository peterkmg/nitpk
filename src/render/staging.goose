// Own the mapped slot pool and prepare a source for the shared recorder.
namespace render;

import .texture;
import native.linux;
import native.vulkan;
import src.core.state;
import src.geom.geom;
import src.scene.latch;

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
//
// **Returns**
//
// `true` on success, `false` on allocation or mapping failure.
fn open_direct_staging(device: const Device&, bytes: i64, out: DirectStaging&) -> bool {
  let handle = device.handle;
  let created = vk::create_buffer(handle, bytes as u64, vk::BUFFER_TRANSFER_SRC, out.buffer, device.transfer);
  guard check_result("vkCreateBuffer", created) else { return false; }

  var size: u64 = 0;
  var bits: u32 = 0;
  vk::buffer_requirements(handle, out.buffer, size, bits);

  let required = vk::MEMORY_HOST_VISIBLE | vk::MEMORY_HOST_COHERENT;
  var index = find_memory_type(device, bits, required);
  if index < 0 { index = find_memory_type(device, bits, vk::MEMORY_HOST_VISIBLE); }
  guard index >= 0 else {
    vk::destroy_buffer(handle, out.buffer);
    out = DirectStaging {};
    return false;
  }

  guard check_result("vkAllocateMemory", vk::allocate_memory(handle, size, index as u32, out.memory)) &&
    check_result("vkBindBufferMemory", vk::bind_buffer_memory(handle, out.buffer, out.memory)) &&
    check_result("vkMapMemory", vk::map_memory(handle, out.memory, out.mapped)) else {
      close_direct_staging(device, out);
      return false;
  }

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
  if slot.mapped != 0 { vk::unmap_memory(device.handle, slot.memory); }
  vk::destroy_buffer(device.handle, slot.buffer);
  vk::free_memory(device.handle, slot.memory);
  slot = DirectStaging {};
}

// Copies a non-direct (worker or pool) SHM image into the renderer's reusable fallback staging buffer.
fn stage_fallback_image(
  device: const Device&, out: Renderer&, state: core::State&, img: const core::ShmImage&, bytes: i64,
) -> bool {
  if out.fallback.buffer != 0 &&
    (out.fallback.capacity < bytes ||
    (out.fallback.capacity > FALLBACK_RETAIN_MAX_BYTES && bytes <= FALLBACK_RETAIN_MAX_BYTES) ||
    bytes * 2 <= out.fallback.capacity) {
      close_direct_staging(device, out.fallback);
  }
  if out.fallback.buffer == 0 {
    guard open_direct_staging(device, bytes, out.fallback) else { return false; }
  }

  if img.mmap_addr != 0 {
    linux::copy_mapping(out.fallback.mapped, img.mmap_addr, bytes as u64);
  } else {
    let pool = state.pixels;
    guard pool && img.pixel_off >= 0 && img.pixel_off <= pool.items.len - bytes else { return false; }
    vk::write_mapped_bytes(out.fallback.mapped, 0, pool.items[img.pixel_off], bytes as u64);
  }

  if !out.fallback.coherent {
    return check_result("vkFlushMappedMemoryRanges", vk::flush_memory(device.handle, out.fallback.memory));
  }
  return true;
}

// Stages pixels (or marks saved-target restore) and computes validated consecutive upload damage.
fn stage_source(
  device: const Device&,
  out: Renderer&,
  state: core::State&,
  frame: Frame&,
  changed: bool,
) -> bool {
  let img = core::live_slot(state.shm_images, frame.snapshot.image);
  guard img else { return false; }
  let current = core::live_slot(state.surfaces, frame.snapshot.surface);
  guard current else { return false; }

  let same_image = core::same_handle(frame.snapshot.image, out.last.image);
  let tex_matches = !changed && out.tex_epoch == out.epoch &&
    core::same_handle(out.tex_surface, frame.snapshot.surface) &&
    core::same_handle(out.tex_image, frame.snapshot.image);
  let saved_matches_cur = out.saved != 0 && out.saved_epoch == out.epoch &&
    core::same_handle(out.saved_surface, frame.snapshot.surface) &&
    core::same_handle(out.saved_image, frame.snapshot.image);

  if same_image && tex_matches {
    return true;
  }
  if same_image && saved_matches_cur {
    frame.restore_saved_full = true;
    return true;
  }

  if img.direct_slot >= 0 && img.direct_slot < core::DIRECT_SLOT_COUNT {
    let slot = img.direct_slot as i64;
    if !out.direct[slot].coherent {
      let flushed = vk::flush_memory(device.handle, out.direct[slot].memory);
      guard check_result("vkFlushMappedMemoryRanges", flushed) else { return false; }
    }
    frame.direct_slot = img.direct_slot;
    frame.direct_opaque = img.direct_opaque;
    frame.src_buf = out.direct[slot].buffer;
  } else {
    guard stage_fallback_image(device, out, state, img, img.byte_len) else { return false; }
    frame.src_buf = out.fallback.buffer;
  }

  let consecutive = !changed && core::same_handle(out.last.surface, frame.snapshot.surface) &&
    frame.snapshot.commit == out.last.commit + 1;
  // partial uploads use raw texels, while committed damage is surface-local
  let mapping = frame.snapshot.mapping;
  if consecutive && mapping.scale == 1 && mapping.transform == 0 &&
    out.last.mapping.scale == 1 && out.last.mapping.transform == 0 {
      frame.upload_area = if img.damage_area.width > 0 {
        img.damage_area
      } else {
        surface_upload_area(out.last, frame.snapshot, current.current.damage)
      };
  }
  return true;
}
