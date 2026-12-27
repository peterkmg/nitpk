#include "vulkan_shim.h"

int32_t shim_vk_drm_device(uint64_t physical, void* major_out, void* minor_out)
{
  VkPhysicalDeviceDrmPropertiesEXT drm
      = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRM_PROPERTIES_EXT };
  VkPhysicalDeviceProperties2 props
      = { .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2, .pNext = &drm };
  vkGetPhysicalDeviceProperties2(VK_DISPATCH(VkPhysicalDevice, physical), &props);
  uint32_t major_id = drm.renderMajor;
  uint32_t minor_id = drm.renderMinor;
  memcpy(major_out, &major_id, sizeof(major_id));
  memcpy(minor_out, &minor_id, sizeof(minor_id));
  return drm.hasRender;
}

uint32_t shim_vk_dma_features(uint64_t physical, int32_t format, uint64_t modifier)
{
  VkPhysicalDeviceImageDrmFormatModifierInfoEXT mod = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_DRM_FORMAT_MODIFIER_INFO_EXT,
    .drmFormatModifier = modifier,
  };
  VkPhysicalDeviceExternalImageFormatInfo external = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_IMAGE_FORMAT_INFO,
    .pNext = &mod,
    .handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,
  };
  VkPhysicalDeviceImageFormatInfo2 fmt = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_IMAGE_FORMAT_INFO_2,
    .pNext = &external,
    .format = format,
    .type = VK_IMAGE_TYPE_2D,
    .tiling = VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT,
    .usage = VK_IMAGE_USAGE_SAMPLED_BIT,
  };
  VkExternalImageFormatProperties ext
      = { .sType = VK_STRUCTURE_TYPE_EXTERNAL_IMAGE_FORMAT_PROPERTIES };
  VkImageFormatProperties2 info
      = { .sType = VK_STRUCTURE_TYPE_IMAGE_FORMAT_PROPERTIES_2, .pNext = &ext };
  VkResult status = vkGetPhysicalDeviceImageFormatProperties2(
      VK_DISPATCH(VkPhysicalDevice, physical), &fmt, &info);
  return status == VK_SUCCESS ? ext.externalMemoryProperties.externalMemoryFeatures : 0;
}

int32_t shim_vk_dma_image(
    uint64_t device, int32_t format, uint32_t width, uint32_t height, uint32_t stride, void* out)
{
  VkSubresourceLayout plane = { .rowPitch = stride };
  VkImageDrmFormatModifierExplicitCreateInfoEXT mod = {
    .sType = VK_STRUCTURE_TYPE_IMAGE_DRM_FORMAT_MODIFIER_EXPLICIT_CREATE_INFO_EXT,
    .drmFormatModifier = 0,
    .drmFormatModifierPlaneCount = 1,
    .pPlaneLayouts = &plane,
  };
  VkExternalMemoryImageCreateInfo external = {
    .sType = VK_STRUCTURE_TYPE_EXTERNAL_MEMORY_IMAGE_CREATE_INFO,
    .pNext = &mod,
    .handleTypes = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,
  };
  VkImageCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
    .pNext = &external,
    .imageType = VK_IMAGE_TYPE_2D,
    .format = format,
    .extent = { width, height, 1 },
    .mipLevels = 1,
    .arrayLayers = 1,
    .samples = VK_SAMPLE_COUNT_1_BIT,
    .tiling = VK_IMAGE_TILING_DRM_FORMAT_MODIFIER_EXT,
    .usage = VK_IMAGE_USAGE_SAMPLED_BIT,
  };
  VkImage image;
  VkResult status = vkCreateImage(VK_DISPATCH(VkDevice, device), &info, nullptr, &image);
  if (status == VK_SUCCESS) shim_vk_store_u64(out, VK_TOKEN(image));
  return status;
}

uint32_t shim_vk_dma_types(uint64_t device, int32_t fd)
{
  VkDevice dev = VK_DISPATCH(VkDevice, device);
  PFN_vkGetMemoryFdPropertiesKHR query
      = (PFN_vkGetMemoryFdPropertiesKHR)vkGetDeviceProcAddr(dev, "vkGetMemoryFdPropertiesKHR");
  VkMemoryFdPropertiesKHR props = { .sType = VK_STRUCTURE_TYPE_MEMORY_FD_PROPERTIES_KHR };
  if (!query
      || query(dev, VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT, fd, &props) != VK_SUCCESS)
    return 0;
  return props.memoryTypeBits;
}

int32_t shim_vk_dma_memory(
    uint64_t device, uint64_t image, uint64_t size, uint32_t index, int32_t fd, void* out)
{
  VkMemoryDedicatedAllocateInfo dedicated = {
    .sType = VK_STRUCTURE_TYPE_MEMORY_DEDICATED_ALLOCATE_INFO,
    .image = VK_DISPATCH(VkImage, image),
  };
  VkImportMemoryFdInfoKHR imp = {
    .sType = VK_STRUCTURE_TYPE_IMPORT_MEMORY_FD_INFO_KHR,
    .pNext = &dedicated,
    .handleType = VK_EXTERNAL_MEMORY_HANDLE_TYPE_DMA_BUF_BIT_EXT,
    .fd = fd,
  };
  VkMemoryAllocateInfo alloc = {
    .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
    .pNext = &imp,
    .allocationSize = size,
    .memoryTypeIndex = index,
  };
  VkDeviceMemory memory;
  VkResult status = vkAllocateMemory(VK_DISPATCH(VkDevice, device), &alloc, nullptr, &memory);
  if (status == VK_SUCCESS) shim_vk_store_u64(out, VK_TOKEN(memory));
  return status;
}

static void foreign_barrier(uint64_t cmd, uint64_t image, uint32_t family, bool acquire)
{
  VkImageMemoryBarrier2 barrier = {
    .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2,
    .srcStageMask = acquire ? VK_PIPELINE_STAGE_2_NONE : VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT,
    .srcAccessMask = acquire ? 0 : VK_ACCESS_2_SHADER_SAMPLED_READ_BIT,
    .dstStageMask = acquire ? VK_PIPELINE_STAGE_2_FRAGMENT_SHADER_BIT : VK_PIPELINE_STAGE_2_NONE,
    .dstAccessMask = acquire ? VK_ACCESS_2_SHADER_SAMPLED_READ_BIT : 0,
    .oldLayout = acquire ? VK_IMAGE_LAYOUT_GENERAL : VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL,
    .newLayout = acquire ? VK_IMAGE_LAYOUT_SHADER_READ_ONLY_OPTIMAL : VK_IMAGE_LAYOUT_GENERAL,
    .srcQueueFamilyIndex = acquire ? VK_QUEUE_FAMILY_FOREIGN_EXT : family,
    .dstQueueFamilyIndex = acquire ? family : VK_QUEUE_FAMILY_FOREIGN_EXT,
    .image = VK_DISPATCH(VkImage, image),
    .subresourceRange = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 1, 0, 1 },
  };
  VkDependencyInfo deps
      = { .sType = VK_STRUCTURE_TYPE_DEPENDENCY_INFO,
          .imageMemoryBarrierCount = 1,
          .pImageMemoryBarriers = &barrier };
  vkCmdPipelineBarrier2(VK_DISPATCH(VkCommandBuffer, cmd), &deps);
}

void shim_vk_dma_acquire(uint64_t cmd, uint64_t image, uint32_t family)
{
  foreign_barrier(cmd, image, family, true);
}

void shim_vk_dma_release(uint64_t cmd, uint64_t image, uint32_t family)
{
  foreign_barrier(cmd, image, family, false);
}
