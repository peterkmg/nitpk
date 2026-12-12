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
const LAYOUT_UNDEFINED: i32 = 0;
const LAYOUT_COLOR_ATTACHMENT: i32 = 2;
const LAYOUT_TRANSFER_SRC: i32 = 6;
const STAGE_NONE: u64 = 0;
const STAGE_COLOR_OUTPUT: u64 = 0x400;
const STAGE_HOST: u64 = 0x4000;
const STAGE_COPY: u64 = 0x100000000;
const ACCESS_NONE: u64 = 0;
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

extern fn create_instance(version: u32, instance: Instance&) -> i32 = "shim_vk_create_instance";

extern fn destroy_instance(instance: Instance) = "shim_vk_destroy_instance";

extern fn physical_device_count(instance: Instance, count: u32&) -> i32 = "shim_vk_physical_device_count";

extern fn physical_devices(
  instance: Instance,
  count: u32&,
  devices: PhysicalDevice&,
) -> i32 = "shim_vk_physical_devices";

extern fn physical_properties(physical: PhysicalDevice, out: Properties&) = "shim_vk_physical_properties";

extern fn device_features(physical: PhysicalDevice, rendering: u32&, sync: u32&) = "shim_vk_device_features";

extern fn queue_family_count(physical: PhysicalDevice, count: u32&) = "shim_vk_queue_family_count";

extern fn queue_family_flags(physical: PhysicalDevice, count: u32&, flags: u32&) -> i32 = "shim_vk_queue_family_flags";

extern fn memory_type_flags(physical: PhysicalDevice, flags: u32[32]&) -> u32 = "shim_vk_memory_type_flags";

extern fn create_device(
  physical: PhysicalDevice,
  family: u32,
  rendering: u32,
  sync: u32,
  device: Device&,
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
  width: u32,
  height: u32,
  layout: i32,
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

extern fn submit(queue: Queue, cmd: CommandBuffer, fence: Fence) -> i32 = "shim_vk_submit";

extern fn wait_fence(device: Device, fence: Fence, timeout: u64) -> i32 = "shim_vk_wait_fence";
