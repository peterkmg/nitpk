// Vulkan image, image view, buffer, and device memory bindings.
namespace vulkan;

// Color image creation parameters including optional concurrent transfer family sharing.
struct ColorImageDesc {
  format: i32,
  usage: u32,
  width: u32,
  height: u32,
  transfer: u32 = 0,
}

extern fn destroy_image(device: Device, image: Image, allocator: u64 = 0) = "vkDestroyImage";

extern fn destroy_image_view(device: Device, view: ImageView, allocator: u64 = 0) = "vkDestroyImageView";

extern fn destroy_buffer(device: Device, buffer: Buffer, allocator: u64 = 0) = "vkDestroyBuffer";

extern fn free_memory(device: Device, memory: Memory, allocator: u64 = 0) = "vkFreeMemory";

extern fn unmap_memory(device: Device, memory: Memory) = "vkUnmapMemory";

extern fn bind_image_memory(
  device: Device,
  image: Image,
  memory: Memory,
  offset: u64 = 0,
) -> i32 = "vkBindImageMemory";

extern fn bind_buffer_memory(
  device: Device,
  buffer: Buffer,
  memory: Memory,
  offset: u64 = 0,
) -> i32 = "vkBindBufferMemory";

extern fn create_color_image_desc(
  device: Device, desc: const ColorImageDesc&, image: Image&,
) -> i32 = "shim_vk_create_color_image_desc";

extern fn image_requirements(device: Device, image: Image, size: u64&, types: u32&) = "shim_vk_image_requirements";

extern fn create_color_view(
  device: Device,
  image: Image,
  format: i32,
  alpha: i32,
  view: ImageView&,
) -> i32 = "shim_vk_create_color_view";

extern fn create_buffer(
  device: Device,
  size: u64,
  usage: u32,
  buffer: Buffer&,
  transfer: u32 = 0,
) -> i32 = "shim_vk_create_buffer";

extern fn buffer_requirements(device: Device, buffer: Buffer, size: u64&, types: u32&) = "shim_vk_buffer_requirements";

extern fn allocate_memory(
  device: Device,
  size: u64,
  index: u32,
  memory: Memory&,
  addressable: bool = false
) -> i32 = "shim_vk_allocate_memory";

extern fn buffer_address(device: Device, buffer: Buffer) -> u64 = "shim_vk_buffer_address";

extern fn write_effect(mapped: u64, offset: u64, data: const f32&) = "shim_vk_write_effect";

extern fn map_memory(device: Device, memory: Memory, mapped: u64&) -> i32 = "shim_vk_map_memory";

extern fn invalidate_memory(device: Device, memory: Memory) -> i32 = "shim_vk_invalidate_memory";

extern fn flush_memory(device: Device, memory: Memory) -> i32 = "shim_vk_flush_memory";

extern fn copy_mapped_bytes(mapped: u64, out: u8&, size: u64) = "shim_vk_copy_mapped_bytes";

extern fn write_mapped_bytes(mapped: u64, offset: u64, data: const u8&, size: u64) = "shim_vk_write_mapped_bytes";
