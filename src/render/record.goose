// Command buffer recording and staging helpers for Vulkan output.
namespace render;

import .staging;
import native.vulkan;
import src.geom.geom;
import src.scene.latch;

namespace vk = vulkan;

// Parameters for recording a VRAM copy + PCIe sub-rectangle patch on the DMA queue.
struct VramPatchArgs {
  src_buf: vk::Buffer,
  saved: vk::Image,
  area: geom::Rect,
  query_pool: vk::QueryPool,
}

// Parameters for recording a graphics composition pass.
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

// Records a replay full-frame DMA transfer directly from a staging buffer into a color target.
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
  need_reset: bool = true,
) -> bool {
  if need_reset { guard vk::reset_cmd(cmd) == vk::SUCCESS else { return false; } }
  guard vk::begin_commands(cmd) == vk::SUCCESS else { return false; }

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
  need_reset: bool = true,
) -> bool {
  if need_reset { guard vk::reset_cmd(cmd) == vk::SUCCESS else { return false; } }
  guard vk::begin_commands(cmd) == vk::SUCCESS else { return false; }

  if args.query_pool != 0 { vk::write_timestamp(cmd, vk::STAGE_TOP_OF_PIPE, args.query_pool, 0); }

  let src = vk::LAYOUT_TRANSFER_SRC;
  let dst = vk::LAYOUT_TRANSFER_DST;
  let b0 = vk::ImageBarrier {
    image: args.saved,
    old_layout: vk::LAYOUT_COLOR_ATTACHMENT,
    new_layout: src,
    source: vk::UNUSED,
    destination: vk::COPY_READ,
  };
  let b1 = vk::ImageBarrier {
    image: target.image,
    old_layout: vk::LAYOUT_UNDEFINED,
    new_layout: dst,
    source: vk::UNUSED,
    destination: vk::COPY_WRITE,
  };
  vk::image_barriers2(cmd, b0, b1);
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

  let e0 = vk::ImageBarrier {
    image: args.saved,
    old_layout: src,
    new_layout: vk::LAYOUT_COLOR_ATTACHMENT,
    source: vk::COPY_READ,
    destination: vk::UNUSED,
  };
  let e1 = vk::ImageBarrier {
    image: target.image,
    old_layout: dst,
    new_layout: vk::LAYOUT_COLOR_ATTACHMENT,
    source: vk::COPY_WRITE,
    destination: vk::UNUSED,
  };
  vk::image_barriers2(cmd, e0, e1);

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
  need_reset: bool = true,
) -> bool {
  if need_reset { guard vk::reset_cmd(cmd) == vk::SUCCESS else { return false; } }
  let began = if replay { vk::begin_reusable(cmd) } else { vk::begin_commands(cmd) };
  guard began == vk::SUCCESS else { return false; }

  if query_pool != 0 { vk::write_timestamp(cmd, vk::STAGE_TOP_OF_PIPE, query_pool, 0); }

  let dst = vk::LAYOUT_TRANSFER_DST;
  vk::image_barrier(cmd, texture.image, vk::LAYOUT_UNDEFINED, dst, vk::UNUSED, vk::COPY_WRITE);
  vk::copy_buffer_to_image(cmd, src_buf, texture.image, dst, texture.width, texture.height);

  if query_pool != 0 { vk::write_timestamp(cmd, vk::STAGE_COPY, query_pool, 1); }

  return vk::end_commands(cmd) == vk::SUCCESS;
}

// Transitions the uploaded texture to shader-read, batching the target color-attachment barrier
// when the pass will draw.
fn finish_texture_upload_barrier(
  cmd: vk::CommandBuffer, texture: const Texture&, target: const Target&, will_draw: bool,
) -> bool {
  let dst = vk::LAYOUT_TRANSFER_DST;
  if !will_draw {
    vk::image_barrier(cmd, texture.image, dst, vk::LAYOUT_SHADER_READ, vk::COPY_WRITE, vk::SAMPLE_READ);
    return false;
  }

  let preserve_target = target.history.revision != 0 && !full_target_dirty(target);
  let tgt_old = if preserve_target { target.layout } else { vk::LAYOUT_UNDEFINED };
  let tgt_src = if target.history.revision != 0 && target.layout == vk::LAYOUT_COLOR_ATTACHMENT {
    vk::COLOR_WRITE
  } else {
    vk::UNUSED
  };
  let tex_b = vk::ImageBarrier {
    image: texture.image,
    old_layout: dst,
    new_layout: vk::LAYOUT_SHADER_READ,
    source: vk::COPY_WRITE,
    destination: vk::SAMPLE_READ,
  };
  let tgt_b = vk::ImageBarrier {
    image: target.image,
    old_layout: tgt_old,
    new_layout: vk::LAYOUT_COLOR_ATTACHMENT,
    source: tgt_src,
    destination: vk::COLOR_BLEND,
  };
  vk::image_barriers2(cmd, tex_b, tgt_b);
  return true;
}

// Copies a previously saved color target back into the sampled texture using batched barriers.
fn restore_texture_from_saved(cmd: vk::CommandBuffer, saved: vk::Image, texture: const Texture&) {
  let src = vk::LAYOUT_TRANSFER_SRC;
  let dst = vk::LAYOUT_TRANSFER_DST;
  let b0 = vk::ImageBarrier {
    image: saved,
    old_layout: vk::LAYOUT_COLOR_ATTACHMENT,
    new_layout: src,
    source: vk::UNUSED,
    destination: vk::COPY_READ,
  };
  let b1 = vk::ImageBarrier {
    image: texture.image,
    old_layout: vk::LAYOUT_UNDEFINED,
    new_layout: dst,
    source: vk::UNUSED,
    destination: vk::COPY_WRITE,
  };
  vk::image_barriers2(cmd, b0, b1);
  vk::copy_color_image(cmd, saved, texture.image, texture.width, texture.height);

  let e0 = vk::ImageBarrier {
    image: texture.image,
    old_layout: dst,
    new_layout: vk::LAYOUT_SHADER_READ,
    source: vk::COPY_WRITE,
    destination: vk::SAMPLE_READ,
  };
  let e1 = vk::ImageBarrier {
    image: saved,
    old_layout: src,
    new_layout: vk::LAYOUT_COLOR_ATTACHMENT,
    source: vk::COPY_READ,
    destination: vk::COLOR_BLEND,
  };
  vk::image_barriers2(cmd, e0, e1);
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

  if args.saved != 0 { restore_texture_from_saved(cmd, args.saved, texture); }

  let will_draw = !(target.history.revision != 0 && target.history.dirty.rect_count == 0);
  var target_barrier_done = false;
  if args.dma_overlapped {
    target_barrier_done = finish_texture_upload_barrier(cmd, texture, target, will_draw);
  } else if args.src_buf != 0 {
    record_upload(cmd, texture, args.src_buf, args.upload_area);
    target_barrier_done = finish_texture_upload_barrier(cmd, texture, target, will_draw);
  }

  if args.query_pool != 0 && !args.dma_overlapped {
    let stage = if args.src_buf != 0 || args.saved != 0 { vk::STAGE_COPY } else { vk::STAGE_TOP_OF_PIPE };
    vk::write_timestamp(cmd, stage, args.query_pool, 1);
  }

  if !will_draw {
    if args.query_pool != 0 { vk::write_timestamp(cmd, vk::STAGE_ALL_COMMANDS, args.query_pool, 2); }
    return Coverage {};
  }

  var quads: Quad[..1] = [];
  if texture.descriptor != 0 {
    quads.push(Quad {
      descriptor: texture.descriptor,
      bounds: args.bounds,
      clip: args.bounds,
      transform: args.transform,
    });
  }

  let opts = CompositeOptions {
    opaque_cover: args.opaque_cover,
    skip_target_barrier: target_barrier_done,
  };
  return finish_composite(cmd, pipeline, target, quads, opts, args.query_pool);
}

fn record_upload(cmd: vk::CommandBuffer, texture: const Texture&, source: vk::Buffer, area: geom::Rect) {
  let dst = vk::LAYOUT_TRANSFER_DST;
  if area.width > 0 && area.height > 0 {
    vk::image_barrier(cmd, texture.image, vk::LAYOUT_SHADER_READ, dst, vk::SAMPLE_READ, vk::COPY_WRITE);
    let region = vk::CopyRect {
      pitch: texture.width,
      x: area.x,
      y: area.y,
      width: area.width as u32,
      height: area.height as u32,
    };
    vk::copy_buffer_rect(cmd, source, texture.image, dst, region);
  } else {
    vk::image_barrier(cmd, texture.image, vk::LAYOUT_UNDEFINED, dst, vk::UNUSED, vk::COPY_WRITE);
    vk::copy_buffer_to_image(cmd, source, texture.image, dst, texture.width, texture.height);
  }
}

fn finish_composite(
  cmd: vk::CommandBuffer, pipeline: const QuadPipeline&, target: const Target&,
  quads: const Quad[:], opts: CompositeOptions, query_pool: vk::QueryPool,
) -> Coverage {
  let black: f32[4] = [0.0, 0.0, 0.0, 1.0];
  let coverage = composite(cmd, pipeline, target, black, quads, opts);
  let drawn = target.history.revision == 0 || target.history.dirty.rect_count > 0;
  if drawn && target.layout != vk::LAYOUT_COLOR_ATTACHMENT {
    vk::image_barrier(cmd, target.image, vk::LAYOUT_COLOR_ATTACHMENT, target.layout, vk::COLOR_WRITE, vk::UNUSED);
  }

  if query_pool != 0 { vk::write_timestamp(cmd, vk::STAGE_ALL_COMMANDS, query_pool, 2); }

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
