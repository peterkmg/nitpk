// Command buffer recording and staging helpers for Vulkan output.
namespace render;

import .staging;
import native.vulkan;
import src.geom.geom;
import src.wayland.state;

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
  frame: wayland::DecorationSnapshot,
  bounds: geom::Rect,
  sample: SampleRect,
  transform: i32,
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

  if query_pool != 0 {
    vk::write_timestamp(cmd, vk::STAGE_TOP_OF_PIPE, query_pool, 0);
  }

  let dst = vk::LAYOUT_TRANSFER_DST;
  vk::image_barrier(cmd, target.image, vk::LAYOUT_UNDEFINED, dst, vk::UNUSED, vk::COPY_WRITE);
  vk::copy_buffer_to_image(cmd, src_buf, target.image, dst, target.width, target.height);

  if query_pool != 0 {
    vk::write_timestamp(cmd, vk::STAGE_COPY, query_pool, 1);
  }

  vk::image_barrier(cmd, target.image, dst, vk::LAYOUT_COLOR_ATTACHMENT, vk::COPY_WRITE, vk::UNUSED);

  if query_pool != 0 {
    vk::write_timestamp(cmd, vk::STAGE_ALL_COMMANDS, query_pool, 2);
  }

  return vk::end_commands(cmd) == vk::SUCCESS;
}

// Writes a GPU timestamp query when tracing has allocated `pool`.
inline fn maybe_timestamp(cmd: vk::CommandBuffer, pool: vk::QueryPool, stage: u64, index: u32) {
  if pool != 0 { vk::write_timestamp(cmd, stage, pool, index); }
}

// Records a dynamic partial-rect DMA copy of the target's dirty region directly onto `target`.
fn record_dma_partial(
  cmd: vk::CommandBuffer,
  src_buf: vk::Buffer,
  target: const Target&,
  query_pool: vk::QueryPool,
  need_reset: bool = true,
) -> bool {
  if need_reset && vk::reset_cmd(cmd) != vk::SUCCESS { return false; }
  guard vk::begin_commands(cmd) == vk::SUCCESS else { return false; }

  maybe_timestamp(cmd, query_pool, vk::STAGE_TOP_OF_PIPE, 0);

  let dst = vk::LAYOUT_TRANSFER_DST;
  vk::image_barrier(cmd, target.image, vk::LAYOUT_COLOR_ATTACHMENT, dst, vk::UNUSED, vk::COPY_WRITE);

  let dirty .= target.history.dirty;
  for i in dirty.rect_count {
    let r = dirty.region_rect(i);
    if r.width <= 0 || r.height <= 0 { continue; }

    let region = vk::CopyRect {
      pitch: target.width,
      x: r.x,
      y: r.y,
      width: r.width as u32,
      height: r.height as u32,
    };

    vk::copy_buffer_rect(cmd, src_buf, target.image, dst, region);

  }

  maybe_timestamp(cmd, query_pool, vk::STAGE_COPY, 1);
  vk::image_barrier(cmd, target.image, dst, vk::LAYOUT_COLOR_ATTACHMENT, vk::COPY_WRITE, vk::UNUSED);
  maybe_timestamp(cmd, query_pool, vk::STAGE_ALL_COMMANDS, 2);

  return vk::end_commands(cmd) == vk::SUCCESS;
}

// Both copy paths begin in transfer layouts. The caller chooses the next access for each image.
fn copy_saved_image(cmd: vk::CommandBuffer, saved: vk::Image, image: vk::Image, width: u32, height: u32) {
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
    image: image,
    old_layout: vk::LAYOUT_UNDEFINED,
    new_layout: dst,
    source: vk::UNUSED,
    destination: vk::COPY_WRITE,
  };

  vk::image_barriers2(cmd, b0, b1);
  vk::copy_color_image(cmd, saved, image, width, height);
}

// Copies the previous frame's completed target in VRAM and patches only `args.area` over PCIe.
fn record_dma_vram_patch(
  cmd: vk::CommandBuffer,
  target: const Target&,
  args: const VramPatchArgs&,
  upload_bytes: i64&,
  need_reset: bool = true,
) -> bool {
  if need_reset && vk::reset_cmd(cmd) != vk::SUCCESS { return false; }
  guard vk::begin_commands(cmd) == vk::SUCCESS else { return false; }

  maybe_timestamp(cmd, args.query_pool, vk::STAGE_TOP_OF_PIPE, 0);

  let src = vk::LAYOUT_TRANSFER_SRC;
  let dst = vk::LAYOUT_TRANSFER_DST;
  let att = vk::LAYOUT_COLOR_ATTACHMENT;

  copy_saved_image(cmd, args.saved, target.image, target.width, target.height);
  vk::image_barrier(cmd, target.image, dst, dst, vk::COPY_WRITE, vk::COPY_WRITE);

  let region = vk::CopyRect {
    pitch: target.width,
    x: args.area.x,
    y: args.area.y,
    width: args.area.width as u32,
    height: args.area.height as u32,
  };
  vk::copy_buffer_rect(cmd, args.src_buf, target.image, dst, region);
  maybe_timestamp(cmd, args.query_pool, vk::STAGE_COPY, 1);

  let e0 = vk::ImageBarrier {
    image: args.saved,
    old_layout: src,
    new_layout: att,
    source: vk::COPY_READ,
    destination: vk::UNUSED,
  };
  let e1 = vk::ImageBarrier {
    image: target.image,
    old_layout: dst,
    new_layout: att,
    source: vk::COPY_WRITE,
    destination: vk::UNUSED,
  };
  vk::image_barriers2(cmd, e0, e1);
  maybe_timestamp(cmd, args.query_pool, vk::STAGE_ALL_COMMANDS, 2);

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
  if need_reset && vk::reset_cmd(cmd) != vk::SUCCESS { return false; }

  let began = if replay { vk::begin_reusable(cmd) } else { vk::begin_commands(cmd) };
  guard began == vk::SUCCESS else { return false; }

  maybe_timestamp(cmd, query_pool, vk::STAGE_TOP_OF_PIPE, 0);

  let dst = vk::LAYOUT_TRANSFER_DST;
  vk::image_barrier(cmd, texture.image, vk::LAYOUT_UNDEFINED, dst, vk::UNUSED, vk::COPY_WRITE);
  vk::copy_buffer_to_image(cmd, src_buf, texture.image, dst, texture.width, texture.height);

  maybe_timestamp(cmd, query_pool, vk::STAGE_COPY, 1);

  return vk::end_commands(cmd) == vk::SUCCESS;
}

// Records one horizontal band of a pipelined DMA texture upload (`band == 0` transitions layout and
// writes the start timestamp; `band == bands - 1` writes the copy-end timestamp).
fn record_dma_texture_band(
  cmd: vk::CommandBuffer,
  src_buf: vk::Buffer,
  texture: const Texture&,
  query_pool: vk::QueryPool,
  band: i64,
  bands: i64,
) -> bool {
  guard vk::reset_cmd(cmd) == vk::SUCCESS && vk::begin_reusable(cmd) == vk::SUCCESS else { return false; }

  let dst = vk::LAYOUT_TRANSFER_DST;
  if band == 0 {
    maybe_timestamp(cmd, query_pool, vk::STAGE_TOP_OF_PIPE, 0);
    vk::image_barrier(cmd, texture.image, vk::LAYOUT_UNDEFINED, dst, vk::UNUSED, vk::COPY_WRITE);
  }

  let h = texture.height as i64;
  let bh = h / bands;
  let y0 = band * bh;
  let y1 = if band == bands - 1 { h } else { (band + 1) * bh };
  let region = vk::CopyRect {
    pitch: texture.width,
    x: 0,
    y: y0 as i32,
    width: texture.width,
    height: (y1 - y0) as u32,
  };
  vk::copy_buffer_rect(cmd, src_buf, texture.image, dst, region);

  if band == bands - 1 {
    maybe_timestamp(cmd, query_pool, vk::STAGE_COPY, 1);
  }

  return vk::end_commands(cmd) == vk::SUCCESS;
}

// Transitions the uploaded texture to shader-read, batching the target color-attachment barrier
// when the pass will draw.
fn finish_texture_upload_barrier(
  cmd: vk::CommandBuffer,
  texture: const Texture&,
  target: const Target&,
  redraw: Redraw,
  overlapped: bool = false,
) -> bool {
  let dst = vk::LAYOUT_TRANSFER_DST;
  let tex_src = if overlapped {
    vk::Scope { stage: vk::STAGE_FRAGMENT, access: vk::ACCESS_NONE }
  } else {
    vk::COPY_WRITE
  };

  if redraw == Redraw.Skip {
    vk::image_barrier(cmd, texture.image, dst, vk::LAYOUT_SHADER_READ, tex_src, vk::SAMPLE_READ);
    return false;
  }

  let preserve_target = redraw == Redraw.Partial;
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
    source: tex_src,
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
  copy_saved_image(cmd, saved, texture.image, texture.width, texture.height);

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
  clear_color: const f32[4]&,
  args: const GfxSceneArgs&,
) -> Coverage {
  if !args.dma_overlapped {
    maybe_timestamp(cmd, args.query_pool, vk::STAGE_TOP_OF_PIPE, 0);
  }

  if args.saved != 0 {
    restore_texture_from_saved(cmd, args.saved, texture);
  }

  let redraw = target.redraw_mode();
  var target_barrier_done = false;

  if args.dma_overlapped {
    target_barrier_done = finish_texture_upload_barrier(cmd, texture, target, redraw, true);
  } else if args.src_buf != 0 {
    record_upload(cmd, texture, args.src_buf, args.upload_area);
    target_barrier_done = finish_texture_upload_barrier(cmd, texture, target, redraw);
  }

  if !args.dma_overlapped {
    let stage = if args.src_buf != 0 || args.saved != 0 { vk::STAGE_COPY } else { vk::STAGE_TOP_OF_PIPE };
    maybe_timestamp(cmd, args.query_pool, stage, 1);
  }

  if redraw == Redraw.Skip {
    maybe_timestamp(cmd, args.query_pool, vk::STAGE_ALL_COMMANDS, 2);
    return Coverage {};
  }

  var quads: Quad[..1] = [];
  if texture.descriptor != 0 {
    quads.push(Quad {
      descriptor: texture.descriptor,
      bounds: args.bounds,
      clip: args.bounds,
      frame: args.frame,
      sample: args.sample,
      transform: args.transform,
    });
  }

  let opts = CompositeOptions {
    redraw: redraw,
    opaque_cover: args.opaque_cover,
    skip_target_barrier: target_barrier_done,
  };

  let coverage = finish_composite(cmd, pipeline, target, clear_color, quads, opts);
  maybe_timestamp(cmd, args.query_pool, vk::STAGE_ALL_COMMANDS, 2);

  return coverage;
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
  cmd: vk::CommandBuffer,
  pipeline: const QuadPipeline&,
  target: const Target&,
  clear_color: const f32[4]&,
  quads: const Quad[:],
  opts: CompositeOptions,
) -> Coverage {
  let coverage = composite(cmd, pipeline, target, clear_color, quads, opts);
  if opts.redraw != Redraw.Skip && target.layout != vk::LAYOUT_COLOR_ATTACHMENT {
    vk::image_barrier(cmd, target.image, vk::LAYOUT_COLOR_ATTACHMENT, target.layout, vk::COLOR_WRITE, vk::UNUSED);
  }

  return coverage;
}

// Computes total dirty bytes across a target's accumulated damage region.
fn dirty_region_bytes(dirty: const geom::Region&) -> i64 {
  var total: i64 = 0;
  for i in dirty.rect_count {
    let r = dirty.region_rect(i);
    if r.width > 0 && r.height > 0 {
      total += (r.width as i64) * r.height * 4;
    }
  }

  return total;
}
