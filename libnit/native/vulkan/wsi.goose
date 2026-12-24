// Vulkan Wayland surface, swapchain, acquire, and presentation bindings.
namespace vulkan;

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

extern fn destroy_surface(instance: Instance, surface: Surface, allocator: u64 = 0) = "vkDestroySurfaceKHR";

extern fn destroy_swapchain(device: Device, chain: Swapchain, allocator: u64 = 0) = "vkDestroySwapchainKHR";

extern fn wayland_surface(
  instance: Instance,
  display: u64,
  surface: u64,
  out: Surface&,
) -> i32 = "shim_vk_wayland_surface";

extern fn surface_support(
  physical: PhysicalDevice,
  family: u32,
  surface: Surface,
  supported: u32&,
) -> i32 = "shim_vk_surface_support";

extern fn surface_caps(physical: PhysicalDevice, surface: Surface, caps: Capabilities&) -> i32 = "shim_vk_surface_caps";

extern fn format_count(physical: PhysicalDevice, surface: Surface, count: u32&) -> i32 = "shim_vk_format_count";

extern fn surface_formats_raw(
  physical: PhysicalDevice,
  surface: Surface,
  count: u32&,
  first: SurfaceFormat&,
  bytes: u64,
) -> i32 = "shim_vk_surface_formats";

extern fn create_swapchain(
  device: Device,
  surface: Surface,
  config: const SwapchainConfig&,
  old: Swapchain,
  out: Swapchain&,
) -> i32 = "shim_vk_swapchain";

extern fn image_count(device: Device, chain: Swapchain, count: u32&) -> i32 = "shim_vk_image_count";

extern fn swapchain_images_raw(
  device: Device,
  chain: Swapchain,
  count: u32&,
  first: Image&,
  bytes: u64,
) -> i32 = "shim_vk_swapchain_images";

extern fn acquire(device: Device, chain: Swapchain, timeout: u64, fence: Fence, index: u32&) -> i32 = "shim_vk_acquire";

extern fn present(
  queue: Queue,
  chain: Swapchain,
  index: u32,
  ready: Semaphore,
  fence: Fence,
) -> i32 = "shim_vk_present";

// Queries supported surface formats into a caller-owned Goose buffer with alignment slack.
//
// **Parameters**
//
// - `physical` — Candidate or selected physical device.
// - `surface` — Live Vulkan surface.
// - `count` — Input capacity and output format count.
// - `formats` — Caller-owned array resized to hold the returned format pairs.
//
// **Returns**
//
// `SUCCESS`, `INCOMPLETE`, or the Vulkan error code.
fn surface_formats(
  physical: PhysicalDevice,
  surface: Surface,
  count: u32&,
  formats: SurfaceFormat[>..]&,
) -> i32 {
  guard count > 0 else {
    formats.clear();
    return SUCCESS;
  }

  let slots = (count as i64) + 1;
  formats.resize(slots, SurfaceFormat {});

  let status = surface_formats_raw(physical, surface, count, formats[0], (slots * 8) as u64);
  if status == SUCCESS || status == INCOMPLETE {
    formats.resize(count as i64, SurfaceFormat {});
  }

  return status;
}

// Queries swapchain image handles into a caller-owned Goose buffer with alignment slack.
//
// **Parameters**
//
// - `device` — Logical device owning the swapchain.
// - `chain` — Live swapchain handle.
// - `count` — Input capacity and output image count.
// - `images` — Caller-owned array resized to hold the returned image handles.
//
// **Returns**
//
// `SUCCESS`, `INCOMPLETE`, or the Vulkan error code.
fn swapchain_images(device: Device, chain: Swapchain, count: u32&, images: Image[>..]&) -> i32 {
  guard count > 0 else {
    images.clear();
    return SUCCESS;
  }

  let slots = (count as i64) + 1;
  images.resize(slots, 0);

  let status = swapchain_images_raw(device, chain, count, images[0], (slots * 8) as u64);
  if status == SUCCESS || status == INCOMPLETE {
    images.resize(count as i64, 0);
  }

  return status;
}
