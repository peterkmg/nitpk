// Vulkan 1.3 loader bindings and C record conversions.
namespace vulkan;

// Handles cross the C boundary as u64 tokens. Only the shim interprets them.
type Instance = u64;
type PhysicalDevice = u64;
type Device = u64;
type Queue = u64;
type Image = u64;
type ImageView = u64;
type Buffer = u64;
type Memory = u64;
type CommandPool = u64;
type CommandBuffer = u64;
type Fence = u64;

const WAIT_FOREVER: u64 = 0xffffffffffffffff;
const SUCCESS: i32 = 0;
const INCOMPLETE: i32 = 5;
const API_1_3: u32 = (1 << 22) | (3 << 12);
const FORMAT_RGBA8_UNORM: i32 = 37;
const QUEUE_GRAPHICS: u32 = 1;
const IMAGE_TRANSFER_SRC: u32 = 1;
const IMAGE_COLOR_ATTACHMENT: u32 = 0x10;
const BUFFER_TRANSFER_DST: u32 = 2;
const MEMORY_DEVICE_LOCAL: u32 = 1;
const MEMORY_HOST_VISIBLE: u32 = 2;
const MEMORY_HOST_COHERENT: u32 = 4;
const LOAD_OP_LOAD: i32 = 0;
const LOAD_OP_CLEAR: i32 = 1;
const LAYOUT_UNDEFINED: i32 = 0;
const LAYOUT_COLOR_ATTACHMENT: i32 = 2;
const LAYOUT_TRANSFER_SRC: i32 = 6;
const STAGE_NONE: u64 = 0;
const STAGE_COLOR_OUTPUT: u64 = 0x400;
const STAGE_ALL_COMMANDS: u64 = 0x10000;
const STAGE_HOST: u64 = 0x4000;
const STAGE_COPY: u64 = 0x100000000;
const ACCESS_NONE: u64 = 0;
const ACCESS_COLOR_READ: u64 = 0x80;
const ACCESS_COLOR_WRITE: u64 = 0x100;
const ACCESS_TRANSFER_READ: u64 = 0x800;
const ACCESS_TRANSFER_WRITE: u64 = 0x1000;
const ACCESS_HOST_READ: u64 = 0x2000;

// Vulkan fixes these three string capacities at 256 bytes including the terminator.
struct Properties {
  version: u32 = 0,
  framebuffer_width: u32 = 0,
  framebuffer_height: u32 = 0,
  name: u8[256] = [0; 256],
  driver: u8[256] = [0; 256],
  info: u8[256] = [0; 256],
}

// Synchronization2 stage and access masks passed together to the barrier shims.
struct Scope {
  stage: u64,
  access: u64,
}

const UNUSED = Scope {
  STAGE_NONE,
  ACCESS_NONE
};

const COLOR_WRITE = Scope {
  STAGE_COLOR_OUTPUT,
  ACCESS_COLOR_WRITE
};

const COLOR_BLEND = Scope {
  STAGE_COLOR_OUTPUT,
  ACCESS_COLOR_READ | ACCESS_COLOR_WRITE
};

const COPY_READ = Scope {
  STAGE_COPY,
  ACCESS_TRANSFER_READ
};

const COPY_WRITE = Scope {
  STAGE_COPY,
  ACCESS_TRANSFER_WRITE
};

const HOST_READ = Scope {
  STAGE_HOST,
  ACCESS_HOST_READ
};

// Checks for Vulkan 1.3 or later in the standard API variant.
//
// **Parameters**
//
// - `version` — Packed Vulkan API version.
//
// **Returns**
//
// `true` for a supported version, `false` otherwise.
fn supports_1_3(version: u32) -> bool {
  (version >> 29) == 0 && version >= API_1_3
}

// Borrows the text in a fixed-size Vulkan property.
//
// **Parameters**
//
// - `bytes` — Property bytes, possibly NUL-padded.
//
// **Returns**
//
// Slice up to the first NUL, or the whole input if none occurs.
fn property_text(bytes: const u8[:]) -> const u8[:] {
  for byte, i in bytes {
    if byte == 0 { return bytes[..i]; }
  }

  return bytes;
}

extern fn instance_version(version: u32&) -> i32 = "vkEnumerateInstanceVersion";

extern fn create_instance(version: u32, nested: u32, instance: Instance&) -> i32 = "shim_vk_create_instance";

extern fn destroy_instance(instance: Instance) = "shim_vk_destroy_instance";

extern fn physical_device_count(instance: Instance, count: u32&) -> i32 = "shim_vk_physical_device_count";

extern fn physical_devices(
  instance: Instance, count: u32&, devices: PhysicalDevice&,
) -> i32 = "shim_vk_physical_devices";

extern fn physical_properties(physical: PhysicalDevice, out: Properties&) = "shim_vk_physical_properties";

// Core device features queried before selecting a graphics queue.
struct Features {
  rendering: u32 = 0,
  sync: u32 = 0,
  timeline: u32 = 0,
}

extern fn device_features(physical: PhysicalDevice, out: Features&) = "shim_vk_device_features";

extern fn queue_family_count(physical: PhysicalDevice, count: u32&) = "shim_vk_queue_family_count";

extern fn queue_family_flags(physical: PhysicalDevice, count: u32&, flags: u32&) -> i32 = "shim_vk_queue_family_flags";

extern fn memory_type_flags(physical: PhysicalDevice, flags: u32[32]&) -> u32 = "shim_vk_memory_type_flags";

extern fn create_device(
  physical: PhysicalDevice, family: u32, features: const Features&, nested: u32, device: Device&,
) -> i32 = "shim_vk_create_device";

extern fn destroy_device(device: Device) = "shim_vk_destroy_device";

extern fn get_queue(device: Device, family: u32, queue: Queue&) = "shim_vk_get_queue";

extern fn image_limits(
  physical: PhysicalDevice,
  format: i32,
  usage: u32,
  width: u32&,
  height: u32&,
) -> i32 = "shim_vk_image_limits";

extern fn create_color_image(
  device: Device,
  format: i32,
  usage: u32,
  width: u32,
  height: u32,
  image: Image&,
) -> i32 = "shim_vk_create_color_image";

extern fn destroy_image(device: Device, image: Image) = "shim_vk_destroy_image";

extern fn image_requirements(device: Device, image: Image, size: u64&, types: u32&) = "shim_vk_image_requirements";

extern fn bind_image_memory(device: Device, image: Image, memory: Memory) -> i32 = "shim_vk_bind_image_memory";

extern fn create_color_view(
  device: Device,
  image: Image,
  format: i32,
  alpha: i32,
  view: ImageView&,
) -> i32 = "shim_vk_create_color_view";

extern fn destroy_image_view(device: Device, view: ImageView) = "shim_vk_destroy_image_view";

extern fn create_buffer(device: Device, size: u64, usage: u32, buffer: Buffer&) -> i32 = "shim_vk_create_buffer";

extern fn destroy_buffer(device: Device, buffer: Buffer) = "shim_vk_destroy_buffer";

extern fn buffer_requirements(device: Device, buffer: Buffer, size: u64&, types: u32&) = "shim_vk_buffer_requirements";

extern fn bind_buffer_memory(device: Device, buffer: Buffer, memory: Memory) -> i32 = "shim_vk_bind_buffer_memory";

extern fn allocate_memory(device: Device, size: u64, index: u32, memory: Memory&) -> i32 = "shim_vk_allocate_memory";

extern fn free_memory(device: Device, memory: Memory) = "shim_vk_free_memory";

extern fn map_memory(device: Device, memory: Memory, mapped: u64&) -> i32 = "shim_vk_map_memory";

extern fn invalidate_memory(device: Device, memory: Memory) -> i32 = "shim_vk_invalidate_memory";

extern fn unmap_memory(device: Device, memory: Memory) = "shim_vk_unmap_memory";

extern fn copy_mapped_bytes(mapped: u64, out: u8&, size: u64) = "shim_vk_copy_mapped_bytes";

extern fn create_command_pool(device: Device, family: u32, pool: CommandPool&) -> i32 = "shim_vk_create_command_pool";

extern fn destroy_command_pool(device: Device, pool: CommandPool) = "shim_vk_destroy_command_pool";

extern fn allocate_command_buffer(
  device: Device,
  pool: CommandPool,
  cmd: CommandBuffer&,
) -> i32 = "shim_vk_allocate_command_buffer";

extern fn begin_commands(cmd: CommandBuffer) -> i32 = "shim_vk_begin_commands";

extern fn end_commands(cmd: CommandBuffer) -> i32 = "shim_vk_end_commands";

extern fn image_barrier(
  cmd: CommandBuffer, image: Image, old_layout: i32, new_layout: i32, source: const Scope&, destination: const Scope&,
) = "shim_vk_image_barrier";

extern fn buffer_barrier(
  cmd: CommandBuffer,
  buffer: Buffer,
  source: const Scope&,
  destination: const Scope&,
) = "shim_vk_buffer_barrier";

// Dynamic rendering parameters for one stored color attachment.
struct ColorPass {
  width: u32,
  height: u32,
  layout: i32,
  load_op: i32,
}

extern fn begin_color_rendering(
  cmd: CommandBuffer, view: ImageView, pass: const ColorPass&, color: const f32[4]&,
) = "shim_vk_begin_color_rendering";

extern fn clear_color_rect(
  cmd: CommandBuffer, x: i32, y: i32, width: u32, height: u32, color: const f32[4]&,
) = "shim_vk_clear_color_rect";

extern fn end_rendering(cmd: CommandBuffer) = "shim_vk_end_rendering";

extern fn copy_image_to_buffer(
  cmd: CommandBuffer,
  image: Image,
  layout: i32,
  buffer: Buffer,
  width: u32,
  height: u32,
) = "shim_vk_copy_image_to_buffer";

extern fn create_fence(device: Device, fence: Fence&) -> i32 = "shim_vk_create_fence";

extern fn destroy_fence(device: Device, fence: Fence) = "shim_vk_destroy_fence";

extern fn submit(queue: Queue, cmd: CommandBuffer, fence: Fence, signal: Semaphore) -> i32 = "shim_vk_submit";

extern fn wait_fence(device: Device, fence: Fence, timeout: u64) -> i32 = "shim_vk_wait_fence";

extern fn create_timeline(device: Device, initial: u64, out: Semaphore&) -> i32 = "shim_vk_create_timeline";

extern fn signal_timeline(device: Device, sem: Semaphore, value: u64) -> i32 = "shim_vk_signal_timeline";

extern fn submit_wait(
  queue: Queue, sem: Semaphore, value: u64, stage: u64, fence: Fence,
) -> i32 = "shim_vk_submit_wait";

// Wayland presentation and swapchain maintenance.
type Surface = u64;
type Swapchain = u64;
type Semaphore = u64;

const NOT_READY: i32 = 1;
const TIMEOUT: i32 = 2;
const SUBOPTIMAL: i32 = 1000001003;
const OUT_OF_DATE: i32 = -1000001004;
const SURFACE_LOST: i32 = -1000000000;
const FORMAT_BGRA8_UNORM: i32 = 44;
const LAYOUT_PRESENT: i32 = 1000001002;
const COLOR_SPACE_SRGB_NONLINEAR: i32 = 0;
const VARIABLE_EXTENT: u32 = 0xffffffff;
const ALPHA_OPAQUE: u32 = 1;
const FIFO: i32 = 2;

struct Extension {
  name: u8[256] = [0; 256],
  version: u32 = 0,
}

struct SurfaceFormat {
  format: i32 = 0,
  space: i32 = 0,
}

struct Capabilities {
  min_count: u32 = 0,
  max_count: u32 = 0,
  width: u32 = 0,
  height: u32 = 0,
  min_width: u32 = 0,
  min_height: u32 = 0,
  max_width: u32 = 0,
  max_height: u32 = 0,
  layers: u32 = 0,
  transforms: u32 = 0,
  transform: u32 = 0,
  alpha: u32 = 0,
  usage: u32 = 0,
}

struct SwapchainConfig {
  count: u32 = 0,
  format: i32 = 0,
  width: u32 = 0,
  height: u32 = 0,
  usage: u32 = 0,
  transform: u32 = 0,
  alpha: u32 = 0,
  mode: i32 = 0,
  clipped: u32 = 0,
}

extern fn wayland_surface(
  instance: Instance, display: u64, surface: u64, out: Surface&,
) -> i32 = "shim_vk_wayland_surface";

extern fn destroy_surface(instance: Instance, surface: Surface) = "shim_vk_destroy_surface";

extern fn surface_support(
  physical: PhysicalDevice, family: u32, surface: Surface, supported: u32&,
) -> i32 = "shim_vk_surface_support";

extern fn extension_count(physical: PhysicalDevice, count: u32&) -> i32 = "shim_vk_extension_count";

extern fn device_extensions(
  physical: PhysicalDevice, count: u32&, first: Extension&,
) -> i32 = "shim_vk_device_extensions";

extern fn maintenance_feature(physical: PhysicalDevice) -> u32 = "shim_vk_maintenance_feature";

extern fn surface_caps(physical: PhysicalDevice, surface: Surface, caps: Capabilities&) -> i32 = "shim_vk_surface_caps";

extern fn format_count(physical: PhysicalDevice, surface: Surface, count: u32&) -> i32 = "shim_vk_format_count";

extern fn surface_formats(
  physical: PhysicalDevice,
  surface: Surface,
  count: u32&,
  first: SurfaceFormat&,
) -> i32 = "shim_vk_surface_formats";

extern fn create_swapchain(
  device: Device,
  surface: Surface,
  config: const SwapchainConfig&,
  old: Swapchain,
  out: Swapchain&,
) -> i32 = "shim_vk_swapchain";

extern fn destroy_swapchain(device: Device, chain: Swapchain) = "shim_vk_destroy_swapchain";

extern fn image_count(device: Device, chain: Swapchain, count: u32&) -> i32 = "shim_vk_image_count";

extern fn swapchain_images(
  device: Device,
  chain: Swapchain,
  count: u32&,
  first: Image&,
) -> i32 = "shim_vk_swapchain_images";

extern fn create_semaphore(device: Device, out: Semaphore&) -> i32 = "shim_vk_create_semaphore";

extern fn destroy_semaphore(device: Device, sem: Semaphore) = "shim_vk_destroy_semaphore";

extern fn reset_fence(device: Device, fence: Fence) -> i32 = "shim_vk_reset_fence";

extern fn reset_commands(device: Device, pool: CommandPool) -> i32 = "shim_vk_reset_commands";

extern fn acquire(device: Device, chain: Swapchain, timeout: u64, fence: Fence, index: u32&) -> i32 = "shim_vk_acquire";

extern fn present(
  queue: Queue,
  chain: Swapchain,
  index: u32,
  ready: Semaphore,
  fence: Fence,
) -> i32 = "shim_vk_present";

// Sampled images and graphics pipelines.
type Shader = u64;
type Sampler = u64;
type SetLayout = u64;
type DescriptorPool = u64;
type DescriptorSet = u64;
type PipelineLayout = u64;
type Pipeline = u64;

const IMAGE_TRANSFER_DST: u32 = 2;
const IMAGE_SAMPLED: u32 = 4;
const BUFFER_TRANSFER_SRC: u32 = 1;
const LAYOUT_TRANSFER_DST: i32 = 7;
const LAYOUT_SHADER_READ: i32 = 5;
const SWIZZLE_IDENTITY: i32 = 0;
const SWIZZLE_ONE: i32 = 2;
const FILTER_NEAREST: i32 = 0;
const ADDRESS_CLAMP_TO_EDGE: i32 = 2;
const TOPOLOGY_TRIANGLE_STRIP: i32 = 4;
const BLEND_ONE: i32 = 1;
const BLEND_ONE_MINUS_SRC_ALPHA: i32 = 7;
const STAGE_FRAGMENT: u64 = 0x80;
const ACCESS_SAMPLED_READ: u64 = 0x100000000;
const SAMPLE_READ = Scope {
  STAGE_FRAGMENT,
  ACCESS_SAMPLED_READ
};

extern fn write_mapped_bytes(mapped: u64, offset: u64, data: const u8&, size: u64) = "shim_vk_write_mapped_bytes";

extern fn flush_memory(device: Device, memory: Memory) -> i32 = "shim_vk_flush_memory";

extern fn copy_buffer_to_image(
  cmd: CommandBuffer, buffer: Buffer, image: Image, layout: i32, width: u32, height: u32,
) = "shim_vk_copy_buffer_to_image";

extern fn create_shader(device: Device, code: const u8&, size: u64, out: Shader&) -> i32 = "shim_vk_create_shader";

extern fn destroy_shader(device: Device, shader: Shader) = "shim_vk_destroy_shader";

extern fn create_sampler(device: Device, filter: i32, address: i32, out: Sampler&) -> i32 = "shim_vk_create_sampler";

extern fn destroy_sampler(device: Device, sampler: Sampler) = "shim_vk_destroy_sampler";

extern fn create_sampler_layout(device: Device, out: SetLayout&) -> i32 = "shim_vk_create_sampler_layout";

extern fn destroy_set_layout(device: Device, layout: SetLayout) = "shim_vk_destroy_set_layout";

extern fn create_sampler_pool(device: Device, count: u32, out: DescriptorPool&) -> i32 = "shim_vk_create_sampler_pool";

extern fn destroy_descriptor_pool(device: Device, pool: DescriptorPool) = "shim_vk_destroy_descriptor_pool";

extern fn allocate_set(
  device: Device, pool: DescriptorPool, layout: SetLayout, out: DescriptorSet&,
) -> i32 = "shim_vk_allocate_set";

extern fn write_sampler(
  device: Device, descriptor: DescriptorSet, sampler: Sampler, view: ImageView, layout: i32,
) = "shim_vk_write_sampler";

extern fn create_pipeline_layout(
  device: Device, bindings: SetLayout, vertex_bytes: u32, out: PipelineLayout&,
) -> i32 = "shim_vk_create_pipeline_layout";

extern fn destroy_pipeline_layout(device: Device, layout: PipelineLayout) = "shim_vk_destroy_pipeline_layout";

// Fixed-function state for a single blended color attachment.
struct ColorConfig {
  format: i32,
  topology: i32,
  src: i32,
  dst: i32,
}

extern fn create_color_pipeline(
  device: Device, layout: PipelineLayout, vertex: Shader, fragment: Shader, config: const ColorConfig&, out: Pipeline&,
) -> i32 = "shim_vk_create_color_pipeline";

extern fn destroy_pipeline(device: Device, pipeline: Pipeline) = "shim_vk_destroy_pipeline";

extern fn bind_graphics_pipeline(cmd: CommandBuffer, pipeline: Pipeline) = "shim_vk_bind_graphics_pipeline";

extern fn set_viewport(cmd: CommandBuffer, width: u32, height: u32) = "shim_vk_set_viewport";

extern fn set_scissor(cmd: CommandBuffer, x: i32, y: i32, width: u32, height: u32) = "shim_vk_set_scissor";

extern fn bind_graphics_set(
  cmd: CommandBuffer, layout: PipelineLayout, descriptor: DescriptorSet,
) = "shim_vk_bind_graphics_set";

extern fn push_vertex_constants(
  cmd: CommandBuffer, layout: PipelineLayout, data: const f32&, size: u32,
) = "shim_vk_push_vertex_constants";

extern fn draw(cmd: CommandBuffer, vertices: u32) = "shim_vk_draw";
