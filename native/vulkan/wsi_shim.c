#include "vulkan_shim.h"

static_assert(sizeof(VkSurfaceFormatKHR) == 8);
static_assert(sizeof(VkSurfaceCapabilitiesKHR) == 52);

struct shim_swapchain {
  uint32_t count;
  int32_t format;
  uint32_t width;
  uint32_t height;
  uint32_t usage;
  uint32_t transform;
  uint32_t alpha;
  int32_t mode;
  uint32_t clipped;
};

static_assert(sizeof(struct shim_swapchain) == 36);

int32_t shim_vk_wayland_surface(uint64_t instance, uint64_t display, uint64_t surface, void* out)
{
  const VkWaylandSurfaceCreateInfoKHR info = {
    .sType = VK_STRUCTURE_TYPE_WAYLAND_SURFACE_CREATE_INFO_KHR,
    .display = VK_DISPATCH(struct wl_display*, display),
    .surface = VK_DISPATCH(struct wl_surface*, surface),
  };

  VkSurfaceKHR result;
  const VkResult status
      = vkCreateWaylandSurfaceKHR(VK_DISPATCH(VkInstance, instance), &info, nullptr, &result);

  if (status == VK_SUCCESS) {
    shim_vk_store_u64(out, VK_TOKEN(result));
  }

  return status;
}

int32_t shim_vk_surface_support(uint64_t physical, uint32_t family, uint64_t surface,
                                void* supported_out)
{
  VkBool32 supported = VK_FALSE;
  const VkResult result
      = vkGetPhysicalDeviceSurfaceSupportKHR(VK_DISPATCH(VkPhysicalDevice, physical), family,
                                             VK_HANDLE(VkSurfaceKHR, surface), &supported);

  if (result == VK_SUCCESS) {
    shim_vk_store_u32(supported_out, supported);
  }

  return result;
}

int32_t shim_vk_surface_caps(uint64_t physical, uint64_t surface, void* out)
{
  VkSurfaceCapabilitiesKHR caps;
  const VkResult result = vkGetPhysicalDeviceSurfaceCapabilitiesKHR(
      VK_DISPATCH(VkPhysicalDevice, physical), VK_HANDLE(VkSurfaceKHR, surface), &caps);

  if (result == VK_SUCCESS) {
    memcpy(out, &caps, sizeof(caps));
  }

  return result;
}

int32_t shim_vk_format_count(uint64_t physical, uint64_t surface, void* count_out)
{
  uint32_t count = 0;
  const VkResult result = vkGetPhysicalDeviceSurfaceFormatsKHR(
      VK_DISPATCH(VkPhysicalDevice, physical), VK_HANDLE(VkSurfaceKHR, surface), &count, nullptr);

  if (result == VK_SUCCESS) {
    shim_vk_store_u32(count_out, count);
  }

  return result;
}

int32_t shim_vk_surface_formats(uint64_t physical, uint64_t surface, void* count_io, void* out,
                                uint64_t out_bytes)
{
  uint32_t count = shim_vk_load_u32(count_io);
  const uint64_t needed
      = (uint64_t)count * sizeof(VkSurfaceFormatKHR) + alignof(VkSurfaceFormatKHR) - 1;
  if (out_bytes < needed) {
    return VK_ERROR_OUT_OF_HOST_MEMORY;
  }

  VkSurfaceFormatKHR* aligned = shim_vk_align_ptr(out, alignof(VkSurfaceFormatKHR));
  const VkResult result = vkGetPhysicalDeviceSurfaceFormatsKHR(
      VK_DISPATCH(VkPhysicalDevice, physical), VK_HANDLE(VkSurfaceKHR, surface), &count, aligned);

  if (result == VK_SUCCESS || result == VK_INCOMPLETE) {
    if (aligned != out) {
      memmove(out, aligned, (size_t)count * sizeof(VkSurfaceFormatKHR));
    }

    shim_vk_store_u32(count_io, count);
  }

  return result;
}

int32_t shim_vk_swapchain(uint64_t device, uint64_t surface, const void* input, uint64_t old,
                          void* out)
{
  struct shim_swapchain config;
  memcpy(&config, input, sizeof(config));

  const VkSwapchainCreateInfoKHR info = {
    .sType = VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR,
    .surface = VK_HANDLE(VkSurfaceKHR, surface),
    .minImageCount = config.count,
    .imageFormat = (VkFormat)config.format,
    .imageColorSpace = VK_COLOR_SPACE_SRGB_NONLINEAR_KHR,
    .imageExtent = { config.width, config.height },
    .imageArrayLayers = 1,
    .imageUsage = config.usage,
    .imageSharingMode = VK_SHARING_MODE_EXCLUSIVE,
    .preTransform = (VkSurfaceTransformFlagBitsKHR)config.transform,
    .compositeAlpha = (VkCompositeAlphaFlagBitsKHR)config.alpha,
    .presentMode = (VkPresentModeKHR)config.mode,
    .clipped = config.clipped,
    .oldSwapchain = VK_HANDLE(VkSwapchainKHR, old),
  };

  VkSwapchainKHR chain;
  const VkResult status
      = vkCreateSwapchainKHR(VK_DISPATCH(VkDevice, device), &info, nullptr, &chain);

  if (status == VK_SUCCESS) {
    shim_vk_store_u64(out, VK_TOKEN(chain));
  }

  return status;
}

int32_t shim_vk_image_count(uint64_t device, uint64_t chain, void* count_out)
{
  uint32_t count = 0;
  const VkResult result = vkGetSwapchainImagesKHR(
      VK_DISPATCH(VkDevice, device), VK_HANDLE(VkSwapchainKHR, chain), &count, nullptr);

  if (result == VK_SUCCESS) {
    shim_vk_store_u32(count_out, count);
  }

  return result;
}

int32_t shim_vk_swapchain_images(uint64_t device, uint64_t chain, void* count_io, void* out,
                                 uint64_t out_bytes)
{
  uint32_t count = shim_vk_load_u32(count_io);
  const uint64_t needed = (uint64_t)count * sizeof(VkImage) + alignof(VkImage) - 1;
  if (out_bytes < needed) {
    return VK_ERROR_OUT_OF_HOST_MEMORY;
  }

  VkImage* aligned = shim_vk_align_ptr(out, alignof(VkImage));
  const VkResult result = vkGetSwapchainImagesKHR(
      VK_DISPATCH(VkDevice, device), VK_HANDLE(VkSwapchainKHR, chain), &count, aligned);

  if (result == VK_SUCCESS || result == VK_INCOMPLETE) {
    unsigned char* dst = out;
    for (uint32_t i = 0; i < count; ++i) {
      shim_vk_store_u64(dst + (size_t)i * sizeof(uint64_t), VK_TOKEN(aligned[i]));
    }

    shim_vk_store_u32(count_io, count);
  }

  return result;
}

int32_t shim_vk_acquire(uint64_t device, uint64_t chain, uint64_t timeout, uint64_t fence,
                        void* index_out)
{
  uint32_t index = 0;
  const VkResult result
      = vkAcquireNextImageKHR(VK_DISPATCH(VkDevice, device), VK_HANDLE(VkSwapchainKHR, chain),
                              timeout, VK_NULL_HANDLE, VK_HANDLE(VkFence, fence), &index);

  if (result == VK_SUCCESS || result == VK_SUBOPTIMAL_KHR) {
    shim_vk_store_u32(index_out, index);
  }

  return result;
}

int32_t shim_vk_present(uint64_t queue, uint64_t chain, uint32_t index, uint64_t ready,
                        uint64_t fence)
{
  const VkFence retired = VK_HANDLE(VkFence, fence);
  const VkSwapchainPresentFenceInfoKHR completion = {
    .sType = VK_STRUCTURE_TYPE_SWAPCHAIN_PRESENT_FENCE_INFO_KHR,
    .swapchainCount = 1,
    .pFences = &retired,
  };
  const VkSwapchainKHR swapchain = VK_HANDLE(VkSwapchainKHR, chain);
  const VkSemaphore wait = VK_HANDLE(VkSemaphore, ready);
  const VkPresentInfoKHR info = {
    .sType = VK_STRUCTURE_TYPE_PRESENT_INFO_KHR,
    .pNext = &completion,
    .waitSemaphoreCount = 1,
    .pWaitSemaphores = &wait,
    .swapchainCount = 1,
    .pSwapchains = &swapchain,
    .pImageIndices = &index,
  };

  return vkQueuePresentKHR(VK_DISPATCH(VkQueue, queue), &info);
}
