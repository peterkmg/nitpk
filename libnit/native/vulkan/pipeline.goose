// Vulkan shader, sampler, descriptor, and graphics pipeline bindings.
namespace vulkan;

// Fixed-function state for a single blended color attachment.
struct ColorConfig {
  format: i32,
  topology: i32,
  src: i32,
  dst: i32,
}

extern fn destroy_shader(device: Device, shader: Shader, allocator: u64 = 0) = "vkDestroyShaderModule";

extern fn destroy_sampler(device: Device, sampler: Sampler, allocator: u64 = 0) = "vkDestroySampler";

extern fn destroy_set_layout(device: Device, layout: SetLayout, allocator: u64 = 0) = "vkDestroyDescriptorSetLayout";

extern fn destroy_descriptor_pool(
  device: Device, pool: DescriptorPool, allocator: u64 = 0,
) = "vkDestroyDescriptorPool";

extern fn destroy_pipeline_layout(
  device: Device, layout: PipelineLayout, allocator: u64 = 0,
) = "vkDestroyPipelineLayout";

extern fn destroy_pipeline(device: Device, pipeline: Pipeline, allocator: u64 = 0) = "vkDestroyPipeline";

extern fn create_shader_raw(
  device: Device,
  code: const u8&,
  code_bytes: u64,
  scratch: u8&,
  scratch_bytes: u64,
  out: Shader&,
) -> i32 = "shim_vk_create_shader";

extern fn create_sampler(device: Device, filter: i32, address: i32, out: Sampler&) -> i32 = "shim_vk_create_sampler";

extern fn create_sampler_layout(device: Device, out: SetLayout&) -> i32 = "shim_vk_create_sampler_layout";

extern fn create_sampler_pool(device: Device, count: u32, out: DescriptorPool&) -> i32 = "shim_vk_create_sampler_pool";

extern fn allocate_set(
  device: Device,
  pool: DescriptorPool,
  layout: SetLayout,
  out: DescriptorSet&,
) -> i32 = "shim_vk_allocate_set";

extern fn write_sampler(
  device: Device,
  descriptor: DescriptorSet,
  sampler: Sampler,
  view: ImageView,
  layout: i32,
) = "shim_vk_write_sampler";

extern fn create_pipeline_layout(
  device: Device,
  bindings: SetLayout,
  vertex_bytes: u32,
  out: PipelineLayout&,
) -> i32 = "shim_vk_create_pipeline_layout";

extern fn create_color_pipeline(
  device: Device,
  layout: PipelineLayout,
  vertex: Shader,
  fragment: Shader,
  config: const ColorConfig&,
  out: Pipeline&,
) -> i32 = "shim_vk_create_color_pipeline";

// Creates a shader module from SPIR-V bytes using a caller-owned Goose alignment buffer.
//
// **Parameters**
//
// - `device` — Logical device.
// - `code` — Embedded or loaded SPIR-V bytecode (nonempty multiple of 4 bytes).
// - `out` — Receives the shader module handle on success.
//
// **Returns**
//
// `SUCCESS` on creation, or `ERROR_INITIALIZATION_FAILED` / driver error on failure.
fn create_shader(device: Device, code: const u8[:], out: Shader&) -> i32 {
  guard code.len > 0 && (code.len & 3) == 0 else { return ERROR_INITIALIZATION_FAILED; }

  var scratch: u8[>..] = [];
  scratch.resize(code.len + 4, 0);

  return create_shader_raw(device, code[0], code.len as u64, scratch[0], scratch.len as u64, out);
}
