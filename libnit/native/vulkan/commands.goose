// Vulkan command pool, command buffer, barrier, rendering, copy, and draw bindings.
namespace vulkan;

// Dynamic rendering parameters for one stored color attachment.
struct ColorPass {
  width: u32,
  height: u32,
  layout: i32,
  load_op: i32,
}

// Packed sub-rectangle copy geometry for buffer-to-image updates.
struct CopyRect {
  pitch: u32,
  x: i32,
  y: i32,
  width: u32,
  height: u32,
}

// Packed image layout and pipeline-scope transition for batched barrier calls.
struct ImageBarrier {
  image: Image,
  old_layout: i32,
  new_layout: i32,
  source: Scope,
  destination: Scope,
}

extern fn destroy_command_pool(device: Device, pool: CommandPool, allocator: u64 = 0) = "vkDestroyCommandPool";

extern fn reset_commands(device: Device, pool: CommandPool, flags: u32 = 0) -> i32 = "vkResetCommandPool";

extern fn reset_cmd(cmd: CommandBuffer, flags: u32 = 0) -> i32 = "vkResetCommandBuffer";

extern fn end_commands(cmd: CommandBuffer) -> i32 = "vkEndCommandBuffer";

extern fn end_rendering(cmd: CommandBuffer) = "vkCmdEndRendering";

extern fn bind_pipeline(cmd: CommandBuffer, bind_point: i32, pipeline: Pipeline) = "vkCmdBindPipeline";

extern fn push_constants(
  cmd: CommandBuffer,
  layout: PipelineLayout,
  stages: u32,
  offset: u32,
  size: u32,
  data: const f32&,
) = "vkCmdPushConstants";

extern fn draw(
  cmd: CommandBuffer,
  vertices: u32,
  instances: u32 = 1,
  first_vertex: u32 = 0,
  first_instance: u32 = 0,
) = "vkCmdDraw";

extern fn create_command_pool(device: Device, family: u32, pool: CommandPool&) -> i32 = "shim_vk_create_command_pool";

extern fn create_resettable_pool(
  device: Device, family: u32, pool: CommandPool&,
) -> i32 = "shim_vk_create_resettable_pool";

extern fn allocate_command_buffer(
  device: Device, pool: CommandPool, cmd: CommandBuffer&,
) -> i32 = "shim_vk_allocate_command_buffer";

extern fn begin_reusable(cmd: CommandBuffer) -> i32 = "shim_vk_begin_reusable";

extern fn begin_commands(cmd: CommandBuffer) -> i32 = "shim_vk_begin_commands";

extern fn image_barrier(
  cmd: CommandBuffer,
  image: Image,
  old_layout: i32,
  new_layout: i32,
  source: const Scope&,
  destination: const Scope&,
) = "shim_vk_image_barrier";

extern fn buffer_barrier(
  cmd: CommandBuffer,
  buffer: Buffer,
  source: const Scope&,
  destination: const Scope&,
) = "shim_vk_buffer_barrier";

extern fn begin_color_rendering(
  cmd: CommandBuffer,
  view: ImageView,
  pass: const ColorPass&,
  color: const f32[4]&,
) = "shim_vk_begin_color_rendering";

extern fn clear_color_rect(
  cmd: CommandBuffer,
  x: i32,
  y: i32,
  width: u32,
  height: u32,
  color: const f32[4]&,
) = "shim_vk_clear_color_rect";

extern fn copy_image_to_buffer(
  cmd: CommandBuffer,
  image: Image,
  layout: i32,
  buffer: Buffer,
  width: u32,
  height: u32,
) = "shim_vk_copy_image_to_buffer";

extern fn copy_buffer_to_image(
  cmd: CommandBuffer,
  buffer: Buffer,
  image: Image,
  layout: i32,
  width: u32,
  height: u32,
) = "shim_vk_copy_buffer_to_image";

extern fn copy_buffer_rect(
  cmd: CommandBuffer,
  buffer: Buffer,
  image: Image,
  layout: i32,
  region: const CopyRect&,
) = "shim_vk_copy_buffer_rect";

extern fn copy_color_image(
  cmd: CommandBuffer,
  src: Image,
  dst: Image,
  width: u32,
  height: u32,
) = "shim_vk_copy_color_image";

extern fn set_viewport(cmd: CommandBuffer, width: u32, height: u32) = "shim_vk_set_viewport";

extern fn set_scissor(cmd: CommandBuffer, x: i32, y: i32, width: u32, height: u32) = "shim_vk_set_scissor";

extern fn push_effect(cmd: CommandBuffer, layout: PipelineLayout, address: u64) = "shim_vk_push_effect";

extern fn push_sampler(
  cmd: CommandBuffer,
  layout: PipelineLayout,
  sampler: Sampler,
  view: ImageView,
) = "shim_vk_push_sampler";

extern fn image_barriers2(
  cmd: CommandBuffer, first: const ImageBarrier&, second: const ImageBarrier&,
) = "shim_vk_image_barriers2";
