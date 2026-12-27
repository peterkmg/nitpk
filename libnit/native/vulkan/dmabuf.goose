// Vulkan explicit DRM modifier images and dedicated DMA-BUF allocations.
namespace vulkan;

extern fn drm_device(physical: PhysicalDevice, major_id: u32&, minor_id: u32&) -> i32 = "shim_vk_drm_device";

extern fn dma_features(physical: PhysicalDevice, format: i32, modifier: u64) -> u32 = "shim_vk_dma_features";

extern fn dma_image(
  device: Device,
  format: i32,
  width: u32,
  height: u32,
  stride: u32,
  out: Image&
) -> i32 = "shim_vk_dma_image";

extern fn dma_types(device: Device, fd: i32) -> u32 = "shim_vk_dma_types";

extern fn dma_memory(
  device: Device,
  image: Image,
  size: u64,
  index: u32,
  fd: i32,
  out: Memory&
) -> i32 = "shim_vk_dma_memory";

extern fn dma_acquire(cmd: CommandBuffer, image: Image, family: u32) = "shim_vk_dma_acquire";

extern fn dma_release(cmd: CommandBuffer, image: Image, family: u32) = "shim_vk_dma_release";
