// Device resources for premultiplied textured quads on a color attachment.
namespace render;

import .target;
import src.geom.geom;
import src.scene.damage;
import src.wayland.state;

namespace vk = vulkan;

const QUAD_BYTES: u32 = 36;
const SAMPLED = ImageSpec {
  format: vk::FORMAT_BGRA8_UNORM,
  usage: vk::IMAGE_SAMPLED | vk::IMAGE_TRANSFER_DST,
};

// Shared by all textures and draws until their last submission retires.
struct QuadPipeline {
  sampler: vk::Sampler = 0,
  bindings: vk::SetLayout = 0,
  layout: vk::PipelineLayout = 0,
  handle: vk::Pipeline = 0,
  parameters: u64 = 0,
  max_width: u32 = 0,
  max_height: u32 = 0,
}

// Normalized source coordinates before undoing the buffer transform.
struct SampleRect {
  x: f32 = 0.0,
  y: f32 = 0.0,
  width: f32 = 1.0,
  height: f32 = 1.0,
}

fn sample_rect(snap: const scene::Snapshot&) -> SampleRect {
  let src = snap.mapping.source;
  if src.width == 0 { return SampleRect {}; }

  let size = snap.mapping.transformed_size(snap.pixels);
  let sx: f32 = 1.0 / (256.0 * size.width);
  let sy: f32 = 1.0 / (256.0 * size.height);
  return SampleRect { x: src.x * sx, y: src.y * sy, width: src.width * sx, height: src.height * sy };
}

// A borrowed sampled layer with its original texture mapping and output-space clip.
struct Quad {
  frame: wayland::DecorationSnapshot = wayland::DecorationSnapshot {},
  view: vk::ImageView,
  bounds: geom::Rect,
  clip: geom::Rect,
  sample: SampleRect = SampleRect {},
  transform: i32 = 0,
}

// Logical pixel coverage of the recorded commands, counting overlapping draws separately.
struct Coverage {
  cleared: i64 = 0,
  drawn: i64 = 0,
}

// One target decision shared by the upload barrier, draw pass and final transition.
enum Redraw {
  Skip,
  Full,
  Partial
}

fn redraw_mode(target: const Target&) -> Redraw {
  if target.history.revision == 0 { return Redraw.Full; }
  if target.history.dirty.rect_count == 0 { return Redraw.Skip; }
  return if target.full_target_dirty() { Redraw.Full } else { Redraw.Partial };
}

// Rendering options for `composite`.
struct CompositeOptions {
  redraw: Redraw,
  opaque_cover: bool = false,
  skip_target_barrier: bool = false,
}

// Opens the nearest-sampled, premultiplied source-over pipeline.
//
// **Parameters**
//
// - `device` — Open graphics device.
// - `pipeline` — Empty owner populated on success.
// - `format` — Attachment format shared by the output images.
// - `effect` — Select the fragment shader that reads frame parameters.
//
// **Returns**
//
// `true` when the pipeline can draw to the requested target.
// `false` if occupied, unsupported or construction failed.
fn open_pipeline(
  device: const Device&,
  pipeline: QuadPipeline&,
  format: i32 = OFFSCREEN.format,
  effect: bool = false
) -> bool {
  guard !effect || device.buffer_address else { return false; }
  let handle = device.handle;
  guard handle != 0 && pipeline.handle == 0 else { return false; }

  defer if pipeline.handle == 0 {
    device.close_pipeline(pipeline);
  }

  let limits = vk::image_limits(
    device.physical,
    SAMPLED.format,
    SAMPLED.usage,
    pipeline.max_width,
    pipeline.max_height,
  );

  guard check_result("vkGetPhysicalDeviceImageFormatProperties", limits) else { return false; }

  let sampled = vk::create_sampler(handle, vk::FILTER_NEAREST, vk::ADDRESS_CLAMP_TO_EDGE, pipeline.sampler);
  guard check_result("vkCreateSampler", sampled) else { return false; }

  let bindings = vk::create_sampler_layout(handle, pipeline.bindings);
  guard check_result("vkCreateDescriptorSetLayout", bindings) else { return false; }

  let layout = vk::create_pipeline_layout(handle, pipeline.bindings, QUAD_BYTES, pipeline.layout, effect);
  guard check_result("vkCreatePipelineLayout", layout) else { return false; }

  let vert = embed_file("../../../build/quad.vert.spv");
  let frag: const u8[:] = if effect {
    embed_file("../../../build/effect.frag.spv")[..]
  } else {
    embed_file("../../../build/quad.frag.spv")[..]
  };

  var vertex: vk::Shader = 0;
  var fragment: vk::Shader = 0;

  let vs = vk::create_shader(handle, vert, vertex);
  guard check_result("vkCreateShaderModule", vs) else { return false; }
  defer vk::destroy_shader(handle, vertex);

  let fs = vk::create_shader(handle, frag, fragment);
  guard check_result("vkCreateShaderModule", fs) else { return false; }
  defer vk::destroy_shader(handle, fragment);

  let config = vk::ColorConfig {
    format: format,
    topology: vk::TOPOLOGY_TRIANGLE_STRIP,
    src: vk::BLEND_ONE,
    dst: vk::BLEND_ONE_MINUS_SRC_ALPHA,
  };

  let created = vk::create_color_pipeline(handle, pipeline.layout, vertex, fragment, config, pipeline.handle);

  return check_result("vkCreateGraphicsPipelines", created);
}

// Releases the pipeline after all its textures and submissions have retired.
//
// **Parameters**
//
// - `device` — Device that created the pipeline.
// - `pipeline` — Partial or retired owner, reset for reuse.
fn close_pipeline(device: const Device&, pipeline: QuadPipeline&) {
  vk::destroy_pipeline(device.handle, pipeline.handle);
  vk::destroy_pipeline_layout(device.handle, pipeline.layout);
  vk::destroy_set_layout(device.handle, pipeline.bindings);
  vk::destroy_sampler(device.handle, pipeline.sampler);
  pipeline = QuadPipeline {};
}

// Replays the scene back to front inside one nonoverlapping repair rectangle.
//
// **Parameters**
//
// - `cmd` — Active color pass.
// - `pipeline` — Bound textured pipeline.
// - `target` — Destination defining the full viewport.
// - `repair` — Clipped damage rectangle.
// - `quads` — Ordered scene layers.
// - `coverage` — Accumulated draw coverage.
fn draw_layers(
  cmd: vk::CommandBuffer,
  pipeline: const QuadPipeline&,
  target: const Target&,
  repair: geom::Rect,
  quads: const Quad[:],
  coverage: Coverage&,
) {
  let sx: f32 = 2.0 / target.width;
  let sy: f32 = 2.0 / target.height;

  for quad, i in quads {
    let bounds = quad.bounds;
    let clip = repair.intersect(bounds.intersect(quad.clip));
    if clip.width > 0 {
      let params: f32[9] = [
        bounds.x * sx - 1.0, bounds.y * sy - 1.0, bounds.width * sx, bounds.height * sy,
        quad.sample.x, quad.sample.y, quad.sample.width, quad.sample.height, quad.transform,
      ];

      vk::set_scissor(cmd, clip.x, clip.y, clip.width as u32, clip.height as u32);
      vk::push_sampler(cmd, pipeline.layout, pipeline.sampler, quad.view);
      vk::push_constants(cmd, pipeline.layout, vk::SHADER_STAGE_VERTEX, 0, QUAD_BYTES, params[0]);
      if pipeline.parameters != 0 {
        vk::push_effect(cmd, pipeline.layout, pipeline.parameters + (i as u64) * 32);
      }
      vk::draw(cmd, 4);

      coverage.drawn += (clip.width as i64) * clip.height;
    }

    if quad.frame.outer.width > 0 {
      paint_frame(cmd, repair, quad.frame, coverage);
    }
  }
}

// Fill only the four disjoint bands. Transparent client content stays transparent.
fn paint_frame(
  cmd: vk::CommandBuffer,
  repair: geom::Rect,
  frame: const wayland::DecorationSnapshot&,
  coverage: Coverage&
) {
  let area = repair.intersect(frame.outer);
  guard area.width > 0;

  let hole = area.intersect(frame.inner);
  let rgb = frame.rgb;
  let color: f32[4] = [
    ((rgb >> 16) & 255) / 255.0,
    ((rgb >> 8) & 255) / 255.0,
    (rgb & 255) / 255.0,
    1.0,
  ];
  if hole.width == 0 {
    vk::clear_color_rect(cmd, area.x, area.y, area.width as u32, area.height as u32, color);
  } else {
    let right = hole.x + hole.width;
    let bottom = hole.y + hole.height;
    let bands = [
      geom::Rect { x: area.x, y: area.y, width: area.width, height: hole.y - area.y },
      geom::Rect { x: area.x, y: bottom, width: area.width, height: area.y + area.height - bottom },
      geom::Rect { x: area.x, y: hole.y, width: hole.x - area.x, height: hole.height },
      geom::Rect { x: right, y: hole.y, width: area.x + area.width - right, height: hole.height },
    ];
    for band in bands {
      if band.width > 0 && band.height > 0 {
        vk::clear_color_rect(cmd, band.x, band.y, band.width as u32, band.height as u32, color);
      }
    }
  }

  coverage.drawn += (area.width as i64) * area.height - (hole.width as i64) * hole.height;
}

// Reports whether `target`'s accumulated dirty region is a single full-target rectangle.
fn full_target_dirty(target: const Target&) -> bool {
  let dirty .= target.history.dirty;
  if dirty.rect_count != 1 { return false; }

  let r = dirty.region_rect(0);
  return r.x == 0 && r.y == 0 && r.width == target.width as i32 && r.height == target.height as i32;
}

// Rebuilds damaged pixels from the background up, preserving the rest of a valid image.
fn composite(
  cmd: vk::CommandBuffer,
  pipeline: const QuadPipeline&,
  target: const Target&,
  color: const f32[4]&,
  quads: const Quad[:],
  opts: CompositeOptions,
) -> Coverage {
  let dirty .= target.history.dirty;

  var coverage = Coverage {};
  if opts.redraw == Redraw.Skip { return coverage; }

  let preserve = opts.redraw == Redraw.Partial;
  let load_op = if preserve {
    vk::LOAD_OP_LOAD
  } else if opts.opaque_cover {
    vk::LOAD_OP_DONT_CARE
  } else {
    vk::LOAD_OP_CLEAR
  };

  begin_redraw(cmd, target, color, load_op, opts.skip_target_barrier);
  vk::bind_pipeline(cmd, vk::BIND_POINT_GRAPHICS, pipeline.handle);
  vk::set_viewport(cmd, target.width, target.height);

  let count = if preserve { dirty.rect_count } else { 1 };
  for i in count {
    var area = geom::Rect { width: target.width as i32, height: target.height as i32 };
    if preserve {
      area = dirty.region_rect(i);

      if !opts.opaque_cover {
        vk::clear_color_rect(cmd, area.x, area.y, area.width as u32, area.height as u32, color);
      }
    }

    coverage.cleared += if opts.opaque_cover { 0 } else { (area.width as i64) * area.height };
    draw_layers(cmd, pipeline, target, area, quads, coverage);
  }

  vk::end_rendering(cmd);

  return coverage;
}
