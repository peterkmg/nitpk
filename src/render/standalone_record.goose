// Command buffer recording and staging helpers for single-thread standalone Vulkan output.
namespace render;

import .texture;
import native.vulkan;
import src.geom.geom;
import src.scene.latch;

namespace vk = vulkan;

// One persistently mapped host-visible staging buffer owned by the standalone renderer.
struct DirectStaging {
  buffer: vk::Buffer = 0,
  memory: vk::Memory = 0,
  mapped: u64 = 0,
  capacity: i64 = 0,
  coherent: bool = false,
}

// Parameters for recording a VRAM copy + PCIe sub-rectangle patch on the DMA queue.
struct VramPatchArgs {
  src_buf: vk::Buffer,
  saved: vk::Image,
  area: geom::Rect,
  query_pool: vk::QueryPool,
}

// Parameters for recording a standalone graphics composition pass.
struct GfxSceneArgs {
  transform: i32,
  bounds: geom::Rect,
  src_buf: vk::Buffer,
  upload_area: geom::Rect,
  query_pool: vk::QueryPool,
  saved: vk::Image,
  dma_overlapped: bool,
  opaque_cover: bool,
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
  let index = find_memory_type(device, bits, required);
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
  format: core::ShmFormat,
  texture: Texture&,
) -> bool {
  guard device.handle != 0 && pipeline.handle != 0 && texture.image == 0 else { return false; }
  guard width > 0 && height > 0 && width <= pipeline.max_width && height <= pipeline.max_height else { return false; }

  var ok = false;
  defer if !ok {
    close_texture(device, texture);
  }

  guard allocate_image(device, SAMPLED, width, height, texture.image, texture.memory) else { return false; }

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

// Records a reusable full-frame DMA transfer directly from a staging buffer into a color target.
fn record_dma_full(
  cmd: vk::CommandBuffer,
  src_buf: vk::Buffer,
  target: const Target&,
  query_pool: vk::QueryPool,
) -> bool {
  guard vk::reset_cmd(cmd) == vk::SUCCESS && vk::begin_reusable(cmd) == vk::SUCCESS else { return false; }

  if query_pool != 0 { vk::write_timestamp(cmd, vk::STAGE_TOP_OF_PIPE, query_pool, 0); }

  let dst = vk::LAYOUT_TRANSFER_DST;
  vk::image_barrier(cmd, target.image, vk::LAYOUT_UNDEFINED, dst, vk::UNUSED, vk::COPY_WRITE);
  vk::copy_buffer_to_image(cmd, src_buf, target.image, dst, target.width, target.height);

  if query_pool != 0 { vk::write_timestamp(cmd, vk::STAGE_COPY, query_pool, 1); }

  vk::image_barrier(cmd, target.image, dst, vk::LAYOUT_COLOR_ATTACHMENT, vk::COPY_WRITE, vk::UNUSED);

  if query_pool != 0 { vk::write_timestamp(cmd, vk::STAGE_ALL_COMMANDS, query_pool, 2); }

  return vk::end_commands(cmd) == vk::SUCCESS;
}

// Records a dynamic partial-rect DMA copy of the target's dirty region directly onto `target`.
fn record_dma_partial(
  cmd: vk::CommandBuffer,
  src_buf: vk::Buffer,
  target: const Target&,
  query_pool: vk::QueryPool,
  upload_bytes: i64&,
) -> bool {
  guard vk::reset_cmd(cmd) == vk::SUCCESS && vk::begin_commands(cmd) == vk::SUCCESS else { return false; }

  if query_pool != 0 { vk::write_timestamp(cmd, vk::STAGE_TOP_OF_PIPE, query_pool, 0); }

  let dst = vk::LAYOUT_TRANSFER_DST;
  vk::image_barrier(cmd, target.image, vk::LAYOUT_COLOR_ATTACHMENT, dst, vk::UNUSED, vk::COPY_WRITE);

  var bytes: i64 = 0;
  let dirty .= target.history.dirty;
  for i in dirty.rect_count {
    let r = geom::region_rect(dirty, i);
    if r.width <= 0 || r.height <= 0 { continue; }
    let region = vk::CopyRect {
      pitch: target.width,
      x: r.x,
      y: r.y,
      width: r.width as u32,
      height: r.height as u32,
    };
    vk::copy_buffer_rect(cmd, src_buf, target.image, dst, region);
    bytes += (r.width as i64) * r.height * 4;
  }

  if query_pool != 0 { vk::write_timestamp(cmd, vk::STAGE_COPY, query_pool, 1); }

  vk::image_barrier(cmd, target.image, dst, vk::LAYOUT_COLOR_ATTACHMENT, vk::COPY_WRITE, vk::UNUSED);

  if query_pool != 0 { vk::write_timestamp(cmd, vk::STAGE_ALL_COMMANDS, query_pool, 2); }

  upload_bytes = bytes;
  return vk::end_commands(cmd) == vk::SUCCESS;
}

// Copies the previous frame's completed target in VRAM and patches only `args.area` over PCIe.
fn record_dma_vram_patch(
  cmd: vk::CommandBuffer,
  target: const Target&,
  args: const VramPatchArgs&,
  upload_bytes: i64&,
) -> bool {
  guard vk::reset_cmd(cmd) == vk::SUCCESS && vk::begin_commands(cmd) == vk::SUCCESS else { return false; }

  if args.query_pool != 0 { vk::write_timestamp(cmd, vk::STAGE_TOP_OF_PIPE, args.query_pool, 0); }

  let src = vk::LAYOUT_TRANSFER_SRC;
  let dst = vk::LAYOUT_TRANSFER_DST;
  vk::image_barrier(cmd, args.saved, vk::LAYOUT_COLOR_ATTACHMENT, src, vk::UNUSED, vk::COPY_READ);
  vk::image_barrier(cmd, target.image, vk::LAYOUT_UNDEFINED, dst, vk::UNUSED, vk::COPY_WRITE);
  vk::copy_color_image(cmd, args.saved, target.image, target.width, target.height);

  vk::image_barrier(cmd, target.image, dst, dst, vk::COPY_WRITE, vk::COPY_WRITE);
  let region = vk::CopyRect {
    pitch: target.width,
    x: args.area.x,
    y: args.area.y,
    width: args.area.width as u32,
    height: args.area.height as u32,
  };
  vk::copy_buffer_rect(cmd, args.src_buf, target.image, dst, region);

  if args.query_pool != 0 { vk::write_timestamp(cmd, vk::STAGE_COPY, args.query_pool, 1); }

  vk::image_barrier(cmd, args.saved, src, vk::LAYOUT_COLOR_ATTACHMENT, vk::COPY_READ, vk::UNUSED);
  vk::image_barrier(cmd, target.image, dst, vk::LAYOUT_COLOR_ATTACHMENT, vk::COPY_WRITE, vk::UNUSED);

  if args.query_pool != 0 { vk::write_timestamp(cmd, vk::STAGE_ALL_COMMANDS, args.query_pool, 2); }

  upload_bytes = (args.area.width as i64) * args.area.height * 4;
  return vk::end_commands(cmd) == vk::SUCCESS;
}

// Records a dedicated DMA upload into `texture.image` for overlapped transfer + graphics composition.
fn record_dma_texture_upload(
  cmd: vk::CommandBuffer,
  src_buf: vk::Buffer,
  texture: const Texture&,
  query_pool: vk::QueryPool,
  replay: bool,
) -> bool {
  guard vk::reset_cmd(cmd) == vk::SUCCESS else { return false; }
  let begun = if replay { vk::begin_reusable(cmd) } else { vk::begin_commands(cmd) };
  guard begun == vk::SUCCESS else { return false; }

  if query_pool != 0 { vk::write_timestamp(cmd, vk::STAGE_TOP_OF_PIPE, query_pool, 0); }

  let dst = vk::LAYOUT_TRANSFER_DST;
  vk::image_barrier(cmd, texture.image, vk::LAYOUT_UNDEFINED, dst, vk::UNUSED, vk::COPY_WRITE);
  vk::copy_buffer_to_image(cmd, src_buf, texture.image, dst, texture.width, texture.height);

  if query_pool != 0 { vk::write_timestamp(cmd, vk::STAGE_COPY, query_pool, 1); }

  return vk::end_commands(cmd) == vk::SUCCESS;
}

// Records a graphics composition pass, optionally restoring `texture` from `args.saved` or
// finalizing an overlapped DMA texture upload.
fn record_gfx_scene(
  cmd: vk::CommandBuffer,
  pipeline: const QuadPipeline&,
  texture: const Texture&,
  target: const Target&,
  args: const GfxSceneArgs&,
) -> Coverage {
  if args.query_pool != 0 && !args.dma_overlapped {
    vk::write_timestamp(cmd, vk::STAGE_TOP_OF_PIPE, args.query_pool, 0);
  }

  let dst = vk::LAYOUT_TRANSFER_DST;
  if args.saved != 0 {
    let src = vk::LAYOUT_TRANSFER_SRC;
    vk::image_barrier(cmd, args.saved, vk::LAYOUT_COLOR_ATTACHMENT, src, vk::UNUSED, vk::COPY_READ);
    vk::image_barrier(cmd, texture.image, vk::LAYOUT_UNDEFINED, dst, vk::UNUSED, vk::COPY_WRITE);
    vk::copy_color_image(cmd, args.saved, texture.image, texture.width, texture.height);
    vk::image_barrier(cmd, texture.image, dst, vk::LAYOUT_SHADER_READ, vk::COPY_WRITE, vk::SAMPLE_READ);
    vk::image_barrier(cmd, args.saved, src, vk::LAYOUT_COLOR_ATTACHMENT, vk::COPY_READ, vk::COLOR_BLEND);
  }

  if args.dma_overlapped {
    vk::image_barrier(cmd, texture.image, dst, vk::LAYOUT_SHADER_READ, vk::COPY_WRITE, vk::SAMPLE_READ);
  } else if args.src_buf != 0 {
    if args.upload_area.width > 0 && args.upload_area.height > 0 {
      vk::image_barrier(cmd, texture.image, vk::LAYOUT_SHADER_READ, dst, vk::SAMPLE_READ, vk::COPY_WRITE);
      let region = vk::CopyRect {
        pitch: texture.width,
        x: args.upload_area.x,
        y: args.upload_area.y,
        width: args.upload_area.width as u32,
        height: args.upload_area.height as u32,
      };
      vk::copy_buffer_rect(cmd, args.src_buf, texture.image, dst, region);
    } else {
      vk::image_barrier(cmd, texture.image, vk::LAYOUT_UNDEFINED, dst, vk::UNUSED, vk::COPY_WRITE);
      vk::copy_buffer_to_image(cmd, args.src_buf, texture.image, dst, texture.width, texture.height);
    }
    vk::image_barrier(cmd, texture.image, dst, vk::LAYOUT_SHADER_READ, vk::COPY_WRITE, vk::SAMPLE_READ);
  }

  if args.query_pool != 0 && !args.dma_overlapped {
    let stage = if args.src_buf != 0 || args.saved != 0 { vk::STAGE_COPY } else { vk::STAGE_TOP_OF_PIPE };
    vk::write_timestamp(cmd, stage, args.query_pool, 1);
  }

  if target.history.revision != 0 && target.history.dirty.rect_count == 0 {
    if args.query_pool != 0 { vk::write_timestamp(cmd, vk::STAGE_ALL_COMMANDS, args.query_pool, 2); }
    return Coverage {};
  }

  let black: f32[4] = [0.0, 0.0, 0.0, 1.0];
  var quads: Quad[..1] = [];
  if texture.descriptor != 0 {
    quads.push(Quad {
      descriptor: texture.descriptor,
      bounds: args.bounds,
      clip: args.bounds,
      transform: args.transform,
    });
  }

  let coverage = composite(cmd, pipeline, target, black, quads, args.opaque_cover);

  if args.query_pool != 0 { vk::write_timestamp(cmd, vk::STAGE_ALL_COMMANDS, args.query_pool, 2); }

  return coverage;
}

// Computes total dirty bytes across a target's accumulated damage region.
fn dirty_region_bytes(dirty: const geom::Region&) -> i64 {
  var total: i64 = 0;
  for i in dirty.rect_count {
    let r = geom::region_rect(dirty, i);
    if r.width > 0 && r.height > 0 {
      total += (r.width as i64) * r.height * 4;
    }
  }
  return total;
}

// Computes clipped upload damage bounding box from the current surface's damage region.
fn surface_upload_area(
  prev: const scene::Snapshot&, next: const scene::Snapshot&, damage: const geom::Region&,
) -> geom::Rect {
  if !core::same_handle(prev.surface, next.surface) || next.commit <= prev.commit ||
    next.commit - prev.commit != 1 || damage.rect_count == 0 {
      return geom::Rect {};
  }

  let limits = geom::rect(0, 0, next.pixels.width, next.pixels.height);
  var left = limits.width;
  var top = limits.height;
  var right: i32 = 0;
  var bottom: i32 = 0;
  for i in damage.rect_count {
    let area = geom::intersect(geom::region_rect(damage, i), limits);
    if area.width <= 0 || area.height <= 0 { continue; }
    left = min(left, area.x);
    top = min(top, area.y);
    right = max(right, area.x + area.width);
    bottom = max(bottom, area.y + area.height);
  }
  if left >= right || top >= bottom { return geom::Rect {}; }
  if left == 0 && top == 0 && right == limits.width && bottom == limits.height { return geom::Rect {}; }
  return geom::rect(left, top, right - left, bottom - top);
}

// Clears all handles, caches, and counters on a closed `StandaloneOutput` so repeated close or reopen is safe.
fn reset_standalone_state(out: StandaloneOutput&) {
  out.active = false;
  out.target_init = [false; 3];
  out.gfx_pool = 0;
  out.gfx_cmds = [0; 3];
  out.dma_pool = 0;
  out.dma_cmds = [0; 3];
  out.replay_pool = 0;
  out.replay_cmds = [0; 6];
  out.replay_valid = [false; 6];
  out.query_pool = 0;
  out.rendered = 0;
  out.dma_done_sem = 0;
  out.ep_sem = 0;
  out.ep_sem_dirty = false;
  out.sync_fd = -1;
  out.active_slot = -1;
  out.pin = core::Handle {};
  out.last = scene::Snapshot {};
  out.tex_surface = core::Handle {};
  out.tex_image = core::Handle {};
  out.tex_commit = 0;
  out.tex_epoch = 0;
  out.saved = 0;
  out.saved_surface = core::Handle {};
  out.saved_image = core::Handle {};
  out.saved_commit = 0;
  out.saved_epoch = 0;
  out.saved_width = 0;
  out.saved_height = 0;
  out.epoch = 0;
  out.serial = 0;
  out.out_gen = 1;
  out.ready = true;
  out.submitted = false;
  out.replays = 0;
  out.copies = 0;
  out.restores = 0;
  out.vram_copies = 0;
  out.trace = FrameTrace {};
  out.trace_summary = TraceSummary {};
}
