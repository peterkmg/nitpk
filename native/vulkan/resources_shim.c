#include "vulkan_shim.h"

struct shim_vk_image_desc {
  int32_t format;
  uint32_t usage;
  uint32_t width;
  uint32_t height;
  uint32_t transfer;
};

static_assert(sizeof(struct shim_vk_image_desc) == 20);

int32_t shim_vk_create_color_image_desc(uint64_t device, const void* desc_in, void* out)
{
  struct shim_vk_image_desc d;
  memcpy(&d, desc_in, sizeof(d));
  const uint32_t families[2] = { 0, d.transfer };
  const VkImageCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
    .imageType = VK_IMAGE_TYPE_2D,
    .format = (VkFormat)d.format,
    .extent = { d.width, d.height, 1 },
    .mipLevels = 1,
    .arrayLayers = 1,
    .samples = VK_SAMPLE_COUNT_1_BIT,
    .tiling = VK_IMAGE_TILING_OPTIMAL,
    .usage = d.usage,
    .sharingMode = d.transfer ? VK_SHARING_MODE_CONCURRENT : VK_SHARING_MODE_EXCLUSIVE,
    .queueFamilyIndexCount = d.transfer ? 2 : 0,
    .pQueueFamilyIndices = d.transfer ? families : nullptr,
    .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
  };

  VkImage image;
  const VkResult result = vkCreateImage(VK_DISPATCH(VkDevice, device), &info, nullptr, &image);

  if (result == VK_SUCCESS) {
    shim_vk_store_u64(out, VK_TOKEN(image));
  }

  return result;
}

int32_t shim_vk_create_color_image(uint64_t device, int32_t format, uint32_t usage, uint32_t width,
                                   uint32_t height, void* out)
{
  const struct shim_vk_image_desc d = { format, usage, width, height, 0 };
  return shim_vk_create_color_image_desc(device, &d, out);
}

void shim_vk_image_requirements(uint64_t device, uint64_t image, void* size_out, void* types_out)
{
  VkMemoryRequirements req;
  vkGetImageMemoryRequirements(VK_DISPATCH(VkDevice, device), VK_HANDLE(VkImage, image), &req);

  shim_vk_store_u64(size_out, req.size);
  shim_vk_store_u32(types_out, req.memoryTypeBits);
}

int32_t shim_vk_create_color_view(uint64_t device, uint64_t image, int32_t format, int32_t alpha,
                                  void* out)
{
  const VkImageViewCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
    .image = VK_HANDLE(VkImage, image),
    .viewType = VK_IMAGE_VIEW_TYPE_2D,
    .format = (VkFormat)format,
    .components.a = (VkComponentSwizzle)alpha,
    .subresourceRange = shim_vk_color_range,
  };

  VkImageView view;
  const VkResult result = vkCreateImageView(VK_DISPATCH(VkDevice, device), &info, nullptr, &view);

  if (result == VK_SUCCESS) {
    shim_vk_store_u64(out, VK_TOKEN(view));
  }

  return result;
}

int32_t shim_vk_create_buffer(uint64_t device, uint64_t size, uint32_t usage, void* out,
                              uint32_t transfer)
{
  const uint32_t families[2] = { 0, transfer };
  const VkBufferCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
    .size = size,
    .usage = usage,
    .sharingMode = transfer ? VK_SHARING_MODE_CONCURRENT : VK_SHARING_MODE_EXCLUSIVE,
    .queueFamilyIndexCount = transfer ? 2 : 0,
    .pQueueFamilyIndices = transfer ? families : nullptr,
  };

  VkBuffer buffer;
  const VkResult result = vkCreateBuffer(VK_DISPATCH(VkDevice, device), &info, nullptr, &buffer);

  if (result == VK_SUCCESS) {
    shim_vk_store_u64(out, VK_TOKEN(buffer));
  }

  return result;
}

void shim_vk_buffer_requirements(uint64_t device, uint64_t buffer, void* size_out, void* types_out)
{
  VkMemoryRequirements req;
  vkGetBufferMemoryRequirements(VK_DISPATCH(VkDevice, device), VK_HANDLE(VkBuffer, buffer), &req);

  shim_vk_store_u64(size_out, req.size);
  shim_vk_store_u32(types_out, req.memoryTypeBits);
}

int32_t shim_vk_allocate_memory(uint64_t device, uint64_t size, uint32_t index, void* out)
{
  const VkMemoryAllocateInfo info = {
    .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
    .allocationSize = size,
    .memoryTypeIndex = index,
  };

  VkDeviceMemory memory;
  const VkResult result = vkAllocateMemory(VK_DISPATCH(VkDevice, device), &info, nullptr, &memory);

  if (result == VK_SUCCESS) {
    shim_vk_store_u64(out, VK_TOKEN(memory));
  }

  return result;
}

int32_t shim_vk_map_memory(uint64_t device, uint64_t memory, void* out)
{
  void* mapped;
  const VkResult result
      = vkMapMemory(VK_DISPATCH(VkDevice, device), VK_HANDLE(VkDeviceMemory, memory), 0,
                    VK_WHOLE_SIZE, 0, &mapped);

  if (result == VK_SUCCESS) {
    shim_vk_store_u64(out, VK_TOKEN(mapped));
  }

  return result;
}

int32_t shim_vk_invalidate_memory(uint64_t device, uint64_t memory)
{
  const VkMappedMemoryRange range = {
    .sType = VK_STRUCTURE_TYPE_MAPPED_MEMORY_RANGE,
    .memory = VK_HANDLE(VkDeviceMemory, memory),
    .size = VK_WHOLE_SIZE,
  };

  return vkInvalidateMappedMemoryRanges(VK_DISPATCH(VkDevice, device), 1, &range);
}

int32_t shim_vk_flush_memory(uint64_t device, uint64_t memory)
{
  const VkMappedMemoryRange range = {
    .sType = VK_STRUCTURE_TYPE_MAPPED_MEMORY_RANGE,
    .memory = VK_HANDLE(VkDeviceMemory, memory),
    .size = VK_WHOLE_SIZE,
  };

  return vkFlushMappedMemoryRanges(VK_DISPATCH(VkDevice, device), 1, &range);
}

void shim_vk_copy_mapped_bytes(uint64_t mapped, uint8_t* out, uint64_t size)
{
  memcpy(out, VK_DISPATCH(const void*, mapped), (size_t)size);
}

void shim_vk_write_mapped_bytes(uint64_t mapped, uint64_t offset, const uint8_t* data,
                                uint64_t size)
{
  memcpy(VK_DISPATCH(uint8_t*, mapped) + offset, data, (size_t)size);
}
