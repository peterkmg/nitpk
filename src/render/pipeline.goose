// Device resources for premultiplied textured quads on an offscreen attachment.
namespace render;

import .target;

namespace vk = vulkan;

const QUAD_BYTES: u32 = 16;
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
  max_width: u32 = 0,
  max_height: u32 = 0,
}

// Opens the nearest-sampled, premultiplied source-over pipeline.
//
// **Parameters**
//
// - `device` — Open graphics device.
// - `pipeline` — Empty owner populated on success.
//
// **Returns**
//
// `true` when the pipeline can draw to an offscreen RGBA8 target.
// `false` if occupied, unsupported or construction failed.
fn open_pipeline(device: const Device&, pipeline: QuadPipeline&) -> bool {
  let handle = device.handle;
  guard handle != 0 && pipeline.handle == 0 else { return false; }

  defer if pipeline.handle == 0 {
    close_pipeline(device, pipeline);
  }

  let limits = vk::image_limits(
    device.physical, SAMPLED.format, SAMPLED.usage, pipeline.max_width, pipeline.max_height,
  );

  guard check_result("vkGetPhysicalDeviceImageFormatProperties", limits) else { return false; }

  let sampled = vk::create_sampler(handle, vk::FILTER_NEAREST, vk::ADDRESS_CLAMP_TO_EDGE, pipeline.sampler);
  guard check_result("vkCreateSampler", sampled) else { return false; }

  let bindings = vk::create_sampler_layout(handle, pipeline.bindings);
  guard check_result("vkCreateDescriptorSetLayout", bindings) else { return false; }

  let layout = vk::create_pipeline_layout(handle, pipeline.bindings, QUAD_BYTES, pipeline.layout);
  guard check_result("vkCreatePipelineLayout", layout) else { return false; }

  let vert = embed_file("../../build/quad.vert.spv");
  let frag = embed_file("../../build/quad.frag.spv");

  var vertex: vk::Shader = 0;
  var fragment: vk::Shader = 0;

  let vs = vk::create_shader(handle, vert[0], vert.len as u64, vertex);
  guard check_result("vkCreateShaderModule", vs) else { return false; }
  defer vk::destroy_shader(handle, vertex);

  let fs = vk::create_shader(handle, frag[0], frag.len as u64, fragment);
  guard check_result("vkCreateShaderModule", fs) else { return false; }
  defer vk::destroy_shader(handle, fragment);

  let config = vk::ColorConfig {
    format: OFFSCREEN.format,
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

// Clears the attachment and sets a full-target viewport and clip for subsequent quads.
//
// **Parameters**
//
// - `cmd` — Recording graphics command buffer.
// - `pipeline` — Open textured pipeline.
// - `target` — Retired RGBA8 offscreen target.
// - `color` — Premultiplied RGBA background.
fn begin_composite(cmd: vk::CommandBuffer, pipeline: const QuadPipeline&, target: const Target&, color: const f32[4]&) {
  begin_redraw(cmd, target, color);
  vk::bind_graphics_pipeline(cmd, pipeline.handle);
  vk::set_viewport(cmd, target.width, target.height);
  vk::set_scissor(cmd, 0, 0, target.width, target.height);
}
