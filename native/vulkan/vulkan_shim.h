#ifndef NITPK_VULKAN_SHIM_H
#define NITPK_VULKAN_SHIM_H

#include <stddef.h>
#include <stdint.h>
#include <string.h>
#define VK_USE_PLATFORM_WAYLAND_KHR
#include <vulkan/vulkan.h>

#ifndef VK_API_VERSION_1_4
#error "nitpk requires Vulkan 1.4 headers (VK_API_VERSION_1_4)"
#endif

static_assert(sizeof(void*) == 8, "nitpk assumes 64-bit pointers");
static_assert(VK_USE_64_BIT_PTR_DEFINES == 1, "direct extern handles assume 64-bit Vulkan handles");
static_assert(sizeof(VkInstance) == sizeof(uint64_t));
static_assert(sizeof(VkPhysicalDevice) == sizeof(uint64_t));
static_assert(sizeof(VkDevice) == sizeof(uint64_t));
static_assert(sizeof(VkQueue) == sizeof(uint64_t));
static_assert(sizeof(VkCommandBuffer) == sizeof(uint64_t));
static_assert(sizeof(VkImage) == sizeof(uint64_t));
static_assert(sizeof(VkImageView) == sizeof(uint64_t));
static_assert(sizeof(VkBuffer) == sizeof(uint64_t));
static_assert(sizeof(VkDeviceMemory) == sizeof(uint64_t));
static_assert(sizeof(VkCommandPool) == sizeof(uint64_t));
static_assert(sizeof(VkFence) == sizeof(uint64_t));
static_assert(sizeof(VkSemaphore) == sizeof(uint64_t));
static_assert(sizeof(VkSurfaceKHR) == sizeof(uint64_t));
static_assert(sizeof(VkSwapchainKHR) == sizeof(uint64_t));
static_assert(sizeof(VkShaderModule) == sizeof(uint64_t));
static_assert(sizeof(VkSampler) == sizeof(uint64_t));
static_assert(sizeof(VkDescriptorSetLayout) == sizeof(uint64_t));
static_assert(sizeof(VkDescriptorPool) == sizeof(uint64_t));
static_assert(sizeof(VkDescriptorSet) == sizeof(uint64_t));
static_assert(sizeof(VkPipelineLayout) == sizeof(uint64_t));
static_assert(sizeof(VkPipeline) == sizeof(uint64_t));
static_assert(sizeof(VkQueryPool) == sizeof(uint64_t));
static_assert(sizeof(VkResult) == sizeof(int32_t));

#define VK_DISPATCH(type, value) ((type)(uintptr_t)(value))
#define VK_HANDLE(type, value) ((type)(uintptr_t)(value))
#define VK_TOKEN(value) ((uint64_t)(uintptr_t)(value))

constexpr uint32_t shim_vk_max_extensions = 32;

static const VkImageSubresourceRange shim_vk_color_range
    = { .aspectMask = VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1 };

static inline void* shim_vk_align_ptr(void* base, size_t alignment)
{
  const uintptr_t addr = (uintptr_t)base;
  return (void*)((addr + alignment - 1) & ~(alignment - 1));
}

static inline void shim_vk_store_u64(void* out, uint64_t value)
{
  memcpy(out, &value, sizeof(value));
}

static inline void shim_vk_store_u32(void* out, uint32_t value)
{
  memcpy(out, &value, sizeof(value));
}

static inline uint32_t shim_vk_load_u32(const void* in)
{
  uint32_t value;
  memcpy(&value, in, sizeof(value));
  return value;
}

static inline bool shim_vk_unpack_extensions(const uint8_t* bytes, uint64_t byte_len,
                                             uint32_t count, const char* out_names[],
                                             uint32_t max_names)
{
  if (count == 0) {
    return true;
  }

  if (count > max_names || byte_len == 0) {
    return false;
  }

  uint64_t offset = 0;
  for (uint32_t i = 0; i < count; ++i) {
    if (offset >= byte_len) {
      return false;
    }

    const uint8_t* start = bytes + offset;
    const void* nul = memchr(start, 0, (size_t)(byte_len - offset));
    if (nul == nullptr) {
      return false;
    }

    out_names[i] = (const char*)start;
    offset = (uint64_t)((const uint8_t*)nul - bytes) + 1;
  }

  return true;
}

#endif
