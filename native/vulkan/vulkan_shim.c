#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#define VK_USE_PLATFORM_WAYLAND_KHR
#include <vulkan/vulkan.h>

#define DISPATCH(type, value) ((type)(uintptr_t)(value))
#define DISPATCH_TOKEN(value) ((uint64_t)(uintptr_t)(value))
#if VK_USE_64_BIT_PTR_DEFINES
#define HANDLE(type, value) DISPATCH(type, value)
#define HANDLE_TOKEN(value) DISPATCH_TOKEN(value)
#else
#define HANDLE(type, value) ((type)(value))
#define HANDLE_TOKEN(value) ((uint64_t)(value))
#endif

static_assert(VK_MAX_MEMORY_TYPES == 32);
static_assert(VK_MAX_PHYSICAL_DEVICE_NAME_SIZE == 256);
static_assert(VK_MAX_DRIVER_NAME_SIZE == 256);
static_assert(VK_MAX_DRIVER_INFO_SIZE == 256);

struct shim_vk_scope {
  uint64_t stage;
  uint64_t access;
};

static_assert(sizeof(struct shim_vk_scope) == 16);

static const VkImageSubresourceRange color_range
    = { .aspectMask = VK_IMAGE_ASPECT_COLOR_BIT, .levelCount = 1, .layerCount = 1 };

int32_t shim_vk_create_instance(uint32_t version, uint32_t nested, uint64_t* out)
{
  const VkApplicationInfo app = {
    .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
    .apiVersion = version,
  };

  const char* extensions[] = { VK_KHR_SURFACE_EXTENSION_NAME, VK_KHR_WAYLAND_SURFACE_EXTENSION_NAME,
                               VK_KHR_GET_SURFACE_CAPABILITIES_2_EXTENSION_NAME,
                               VK_KHR_SURFACE_MAINTENANCE_1_EXTENSION_NAME };
  const VkInstanceCreateInfo info = {
    .enabledExtensionCount = nested ? 4 : 0,
    .ppEnabledExtensionNames = extensions,
    .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
    .pApplicationInfo = &app,
  };

  VkInstance instance;
  const VkResult result = vkCreateInstance(&info, nullptr, &instance);

  if (result == VK_SUCCESS) {
    *out = DISPATCH_TOKEN(instance);
  }

  return result;
}

void shim_vk_destroy_instance(uint64_t instance)
{
  vkDestroyInstance(DISPATCH(VkInstance, instance), nullptr);
}

int32_t shim_vk_physical_device_count(uint64_t instance, uint32_t* count)
{
  return vkEnumeratePhysicalDevices(DISPATCH(VkInstance, instance), count, nullptr);
}

int32_t shim_vk_physical_devices(uint64_t instance, uint32_t* count, uint64_t* out)
{
  VkPhysicalDevice* devices = calloc(*count, sizeof(*devices));
  if (devices == nullptr) {
    return VK_ERROR_OUT_OF_HOST_MEMORY;
  }

  const VkResult result
      = vkEnumeratePhysicalDevices(DISPATCH(VkInstance, instance), count, devices);

  if (result == VK_SUCCESS) {
    for (uint32_t i = 0; i < *count; ++i) {
      out[i] = DISPATCH_TOKEN(devices[i]);
    }
  }

  free(devices);

  return result;
}

struct shim_vk_properties {
  uint32_t version;
  uint32_t framebuffer_width;
  uint32_t framebuffer_height;
  char name[VK_MAX_PHYSICAL_DEVICE_NAME_SIZE];
  char driver[VK_MAX_DRIVER_NAME_SIZE];
  char info[VK_MAX_DRIVER_INFO_SIZE];
};

static_assert(sizeof(struct shim_vk_properties) == 780);

void shim_vk_physical_properties(uint64_t physical, void* out)
{
  const VkPhysicalDevice dev = DISPATCH(VkPhysicalDevice, physical);

  VkPhysicalDeviceProperties props = { };
  vkGetPhysicalDeviceProperties(dev, &props);

  struct shim_vk_properties result = {
    .version = props.apiVersion,
    .framebuffer_width = props.limits.maxFramebufferWidth,
    .framebuffer_height = props.limits.maxFramebufferHeight,
  };

  memcpy(result.name, props.deviceName, sizeof(result.name));

  if (props.apiVersion >= VK_API_VERSION_1_2) {
    VkPhysicalDeviceDriverProperties driver = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_DRIVER_PROPERTIES,
    };

    VkPhysicalDeviceProperties2 props2 = {
      .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_PROPERTIES_2,
      .pNext = &driver,
    };

    vkGetPhysicalDeviceProperties2(dev, &props2);

    memcpy(result.driver, driver.driverName, sizeof(result.driver));
    memcpy(result.info, driver.driverInfo, sizeof(result.info));
  }

  memcpy(out, &result, sizeof(result));
}

struct shim_vk_features {
  uint32_t rendering;
  uint32_t sync;
  uint32_t timeline;
};

static_assert(sizeof(struct shim_vk_features) == 12);

void shim_vk_device_features(uint64_t physical, void* out)
{
  VkPhysicalDeviceTimelineSemaphoreFeatures timeline = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TIMELINE_SEMAPHORE_FEATURES,
  };
  VkPhysicalDeviceVulkan13Features core = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
    .pNext = &timeline,
  };

  VkPhysicalDeviceFeatures2 features = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2,
    .pNext = &core,
  };

  vkGetPhysicalDeviceFeatures2(DISPATCH(VkPhysicalDevice, physical), &features);
  const struct shim_vk_features result = {
    .rendering = core.dynamicRendering,
    .sync = core.synchronization2,
    .timeline = timeline.timelineSemaphore,
  };
  memcpy(out, &result, sizeof(result));
}

void shim_vk_queue_family_count(uint64_t physical, uint32_t* count)
{
  vkGetPhysicalDeviceQueueFamilyProperties(DISPATCH(VkPhysicalDevice, physical), count, nullptr);
}

int32_t shim_vk_queue_family_flags(uint64_t physical, uint32_t* count, uint32_t* out)
{
  VkQueueFamilyProperties* families = calloc(*count, sizeof(*families));

  if (families == nullptr) {
    return VK_ERROR_OUT_OF_HOST_MEMORY;
  }

  vkGetPhysicalDeviceQueueFamilyProperties(DISPATCH(VkPhysicalDevice, physical), count, families);

  for (uint32_t i = 0; i < *count; ++i) {
    out[i] = families[i].queueFlags;
  }

  free(families);

  return VK_SUCCESS;
}

uint32_t shim_vk_memory_type_flags(uint64_t physical, uint32_t* out)
{
  VkPhysicalDeviceMemoryProperties props;

  vkGetPhysicalDeviceMemoryProperties(DISPATCH(VkPhysicalDevice, physical), &props);

  for (uint32_t i = 0; i < props.memoryTypeCount; ++i) {
    out[i] = props.memoryTypes[i].propertyFlags;
  }

  return props.memoryTypeCount;
}

int32_t shim_vk_create_device(uint64_t physical, uint32_t family, const void* features,
                              uint32_t nested, uint64_t* out)
{
  struct shim_vk_features requested;
  memcpy(&requested, features, sizeof(requested));
  const float priority = 1.0f;

  const VkDeviceQueueCreateInfo queue = {
    .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
    .queueFamilyIndex = family,
    .queueCount = 1,
    .pQueuePriorities = &priority,
  };

  const char* extensions[]
      = { VK_KHR_SWAPCHAIN_EXTENSION_NAME, VK_KHR_SWAPCHAIN_MAINTENANCE_1_EXTENSION_NAME };
  VkPhysicalDeviceSwapchainMaintenance1FeaturesKHR maintenance = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SWAPCHAIN_MAINTENANCE_1_FEATURES_KHR,
    .swapchainMaintenance1 = nested,
  };
  VkPhysicalDeviceTimelineSemaphoreFeatures timeline = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_TIMELINE_SEMAPHORE_FEATURES,
    .pNext = nested ? &maintenance : nullptr,
    .timelineSemaphore = requested.timeline,
  };
  const VkPhysicalDeviceVulkan13Features core = {
    .pNext = &timeline,
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
    .synchronization2 = requested.sync,
    .dynamicRendering = requested.rendering,
  };

  const VkDeviceCreateInfo info = {
    .enabledExtensionCount = nested ? 2 : 0,
    .ppEnabledExtensionNames = extensions,
    .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
    .pNext = &core,
    .queueCreateInfoCount = 1,
    .pQueueCreateInfos = &queue,
  };

  VkDevice device;

  const VkResult result
      = vkCreateDevice(DISPATCH(VkPhysicalDevice, physical), &info, nullptr, &device);

  if (result == VK_SUCCESS) {
    *out = DISPATCH_TOKEN(device);
  }

  return result;
}

void shim_vk_destroy_device(uint64_t device)
{
  vkDestroyDevice(DISPATCH(VkDevice, device), nullptr);
}

void shim_vk_get_queue(uint64_t device, uint32_t family, uint64_t* out)
{
  VkQueue queue;
  vkGetDeviceQueue(DISPATCH(VkDevice, device), family, 0, &queue);
  *out = DISPATCH_TOKEN(queue);
}

int32_t shim_vk_image_limits(uint64_t physical, int32_t format, uint32_t usage, uint32_t* width,
                             uint32_t* height)
{
  VkImageFormatProperties props;

  const VkResult result = vkGetPhysicalDeviceImageFormatProperties(
      DISPATCH(VkPhysicalDevice, physical), (VkFormat)format, VK_IMAGE_TYPE_2D,
      VK_IMAGE_TILING_OPTIMAL, usage, 0, &props);

  if (result == VK_SUCCESS) {
    *width = props.maxExtent.width;
    *height = props.maxExtent.height;
  }

  return result;
}

int32_t shim_vk_create_color_image(uint64_t device, int32_t format, uint32_t usage, uint32_t width,
                                   uint32_t height, uint64_t* out)
{
  const VkImageCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_IMAGE_CREATE_INFO,
    .imageType = VK_IMAGE_TYPE_2D,
    .format = (VkFormat)format,
    .extent = { width, height, 1 },
    .mipLevels = 1,
    .arrayLayers = 1,
    .samples = VK_SAMPLE_COUNT_1_BIT,
    .tiling = VK_IMAGE_TILING_OPTIMAL,
    .usage = usage,
    .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
    .initialLayout = VK_IMAGE_LAYOUT_UNDEFINED,
  };

  VkImage image;

  const VkResult result = vkCreateImage(DISPATCH(VkDevice, device), &info, nullptr, &image);
  if (result == VK_SUCCESS) {
    *out = HANDLE_TOKEN(image);
  }

  return result;
}

void shim_vk_destroy_image(uint64_t device, uint64_t image)
{
  vkDestroyImage(DISPATCH(VkDevice, device), HANDLE(VkImage, image), nullptr);
}

void shim_vk_image_requirements(uint64_t device, uint64_t image, uint64_t* size, uint32_t* types)
{
  VkMemoryRequirements req;

  vkGetImageMemoryRequirements(DISPATCH(VkDevice, device), HANDLE(VkImage, image), &req);

  *size = req.size;
  *types = req.memoryTypeBits;
}

int32_t shim_vk_bind_image_memory(uint64_t device, uint64_t image, uint64_t memory)
{
  return vkBindImageMemory(DISPATCH(VkDevice, device), HANDLE(VkImage, image),
                           HANDLE(VkDeviceMemory, memory), 0);
}

int32_t shim_vk_create_color_view(uint64_t device, uint64_t image, int32_t format, int32_t alpha,
                                  uint64_t* out)
{
  const VkImageViewCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_IMAGE_VIEW_CREATE_INFO,
    .image = HANDLE(VkImage, image),
    .viewType = VK_IMAGE_VIEW_TYPE_2D,
    .components.a = (VkComponentSwizzle)alpha,
    .format = (VkFormat)format,
    .subresourceRange = color_range,
  };

  VkImageView view;

  const VkResult result = vkCreateImageView(DISPATCH(VkDevice, device), &info, nullptr, &view);

  if (result == VK_SUCCESS) {
    *out = HANDLE_TOKEN(view);
  }

  return result;
}

void shim_vk_destroy_image_view(uint64_t device, uint64_t view)
{
  vkDestroyImageView(DISPATCH(VkDevice, device), HANDLE(VkImageView, view), nullptr);
}

int32_t shim_vk_create_buffer(uint64_t device, uint64_t size, uint32_t usage, uint64_t* out)
{
  const VkBufferCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_BUFFER_CREATE_INFO,
    .size = size,
    .usage = usage,
    .sharingMode = VK_SHARING_MODE_EXCLUSIVE,
  };

  VkBuffer buffer;

  const VkResult result = vkCreateBuffer(DISPATCH(VkDevice, device), &info, nullptr, &buffer);
  if (result == VK_SUCCESS) {
    *out = HANDLE_TOKEN(buffer);
  }

  return result;
}

void shim_vk_destroy_buffer(uint64_t device, uint64_t buffer)
{
  vkDestroyBuffer(DISPATCH(VkDevice, device), HANDLE(VkBuffer, buffer), nullptr);
}

void shim_vk_buffer_requirements(uint64_t device, uint64_t buffer, uint64_t* size, uint32_t* types)
{
  VkMemoryRequirements req;

  vkGetBufferMemoryRequirements(DISPATCH(VkDevice, device), HANDLE(VkBuffer, buffer), &req);

  *size = req.size;
  *types = req.memoryTypeBits;
}

int32_t shim_vk_bind_buffer_memory(uint64_t device, uint64_t buffer, uint64_t memory)
{
  return vkBindBufferMemory(DISPATCH(VkDevice, device), HANDLE(VkBuffer, buffer),
                            HANDLE(VkDeviceMemory, memory), 0);
}

int32_t shim_vk_allocate_memory(uint64_t device, uint64_t size, uint32_t index, uint64_t* out)
{
  const VkMemoryAllocateInfo info = {
    .sType = VK_STRUCTURE_TYPE_MEMORY_ALLOCATE_INFO,
    .allocationSize = size,
    .memoryTypeIndex = index,
  };

  VkDeviceMemory memory;

  const VkResult result = vkAllocateMemory(DISPATCH(VkDevice, device), &info, nullptr, &memory);

  if (result == VK_SUCCESS) {
    *out = HANDLE_TOKEN(memory);
  }

  return result;
}

void shim_vk_free_memory(uint64_t device, uint64_t memory)
{
  vkFreeMemory(DISPATCH(VkDevice, device), HANDLE(VkDeviceMemory, memory), nullptr);
}

int32_t shim_vk_map_memory(uint64_t device, uint64_t memory, uint64_t* out)
{
  void* mapped;

  const VkResult result = vkMapMemory(DISPATCH(VkDevice, device), HANDLE(VkDeviceMemory, memory), 0,
                                      VK_WHOLE_SIZE, 0, &mapped);

  if (result == VK_SUCCESS) {
    *out = DISPATCH_TOKEN(mapped);
  }

  return result;
}

int32_t shim_vk_invalidate_memory(uint64_t device, uint64_t memory)
{
  const VkMappedMemoryRange range = {
    .sType = VK_STRUCTURE_TYPE_MAPPED_MEMORY_RANGE,
    .memory = HANDLE(VkDeviceMemory, memory),
    .size = VK_WHOLE_SIZE,
  };

  return vkInvalidateMappedMemoryRanges(DISPATCH(VkDevice, device), 1, &range);
}

void shim_vk_unmap_memory(uint64_t device, uint64_t memory)
{
  vkUnmapMemory(DISPATCH(VkDevice, device), HANDLE(VkDeviceMemory, memory));
}

void shim_vk_copy_mapped_bytes(uint64_t mapped, uint8_t* out, uint64_t size)
{
  memcpy(out, DISPATCH(const void*, mapped), size);
}

int32_t shim_vk_create_command_pool(uint64_t device, uint32_t family, uint64_t* out)
{
  const VkCommandPoolCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_COMMAND_POOL_CREATE_INFO,
    .queueFamilyIndex = family,
  };

  VkCommandPool pool;

  const VkResult result = vkCreateCommandPool(DISPATCH(VkDevice, device), &info, nullptr, &pool);

  if (result == VK_SUCCESS) {
    *out = HANDLE_TOKEN(pool);
  }

  return result;
}

void shim_vk_destroy_command_pool(uint64_t device, uint64_t pool)
{
  vkDestroyCommandPool(DISPATCH(VkDevice, device), HANDLE(VkCommandPool, pool), nullptr);
}

int32_t shim_vk_allocate_command_buffer(uint64_t device, uint64_t pool, uint64_t* out)
{
  const VkCommandBufferAllocateInfo info = {
    .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_ALLOCATE_INFO,
    .commandPool = HANDLE(VkCommandPool, pool),
    .level = VK_COMMAND_BUFFER_LEVEL_PRIMARY,
    .commandBufferCount = 1,
  };

  VkCommandBuffer cmd;

  const VkResult result = vkAllocateCommandBuffers(DISPATCH(VkDevice, device), &info, &cmd);
  if (result == VK_SUCCESS) {
    *out = DISPATCH_TOKEN(cmd);
  }

  return result;
}

int32_t shim_vk_begin_commands(uint64_t cmd)
{
  const VkCommandBufferBeginInfo info = {
    .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_BEGIN_INFO,
    .flags = VK_COMMAND_BUFFER_USAGE_ONE_TIME_SUBMIT_BIT,
  };

  return vkBeginCommandBuffer(DISPATCH(VkCommandBuffer, cmd), &info);
}

int32_t shim_vk_end_commands(uint64_t cmd)
{
  return vkEndCommandBuffer(DISPATCH(VkCommandBuffer, cmd));
}

void shim_vk_image_barrier(uint64_t cmd, uint64_t image, int32_t old_layout, int32_t new_layout,
                           const void* src, const void* dst)
{
  struct shim_vk_scope source, destination;

  memcpy(&source, src, sizeof(source));
  memcpy(&destination, dst, sizeof(destination));

  const VkImageMemoryBarrier2 barrier = {
    .sType = VK_STRUCTURE_TYPE_IMAGE_MEMORY_BARRIER_2,
    .srcStageMask = source.stage,
    .srcAccessMask = source.access,
    .dstStageMask = destination.stage,
    .dstAccessMask = destination.access,
    .oldLayout = (VkImageLayout)old_layout,
    .newLayout = (VkImageLayout)new_layout,
    .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
    .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
    .image = HANDLE(VkImage, image),
    .subresourceRange = color_range,
  };

  const VkDependencyInfo dependency = {
    .sType = VK_STRUCTURE_TYPE_DEPENDENCY_INFO,
    .imageMemoryBarrierCount = 1,
    .pImageMemoryBarriers = &barrier,
  };

  vkCmdPipelineBarrier2(DISPATCH(VkCommandBuffer, cmd), &dependency);
}

void shim_vk_buffer_barrier(uint64_t cmd, uint64_t buffer, const void* src, const void* dst)
{
  struct shim_vk_scope source, destination;

  memcpy(&source, src, sizeof(source));
  memcpy(&destination, dst, sizeof(destination));

  const VkBufferMemoryBarrier2 barrier = {
    .sType = VK_STRUCTURE_TYPE_BUFFER_MEMORY_BARRIER_2,
    .srcStageMask = source.stage,
    .srcAccessMask = source.access,
    .dstStageMask = destination.stage,
    .dstAccessMask = destination.access,
    .srcQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
    .dstQueueFamilyIndex = VK_QUEUE_FAMILY_IGNORED,
    .buffer = HANDLE(VkBuffer, buffer),
    .size = VK_WHOLE_SIZE,
  };

  const VkDependencyInfo dependency = {
    .sType = VK_STRUCTURE_TYPE_DEPENDENCY_INFO,
    .bufferMemoryBarrierCount = 1,
    .pBufferMemoryBarriers = &barrier,
  };

  vkCmdPipelineBarrier2(DISPATCH(VkCommandBuffer, cmd), &dependency);
}

struct shim_vk_color_pass {
  uint32_t width;
  uint32_t height;
  int32_t layout;
  int32_t load_op;
};

static_assert(sizeof(struct shim_vk_color_pass) == 16);

void shim_vk_begin_color_rendering(uint64_t cmd, uint64_t view,
                                   const struct shim_vk_color_pass* pass, const float* color)
{
  VkRenderingAttachmentInfo attachment = {
    .sType = VK_STRUCTURE_TYPE_RENDERING_ATTACHMENT_INFO,
    .imageView = HANDLE(VkImageView, view),
    .imageLayout = (VkImageLayout)pass->layout,
    .loadOp = (VkAttachmentLoadOp)pass->load_op,
    .storeOp = VK_ATTACHMENT_STORE_OP_STORE,
  };

  memcpy(attachment.clearValue.color.float32, color, sizeof(attachment.clearValue.color.float32));

  const VkRenderingInfo info = {
    .sType = VK_STRUCTURE_TYPE_RENDERING_INFO,
    .renderArea.extent = { pass->width, pass->height },
    .layerCount = 1,
    .colorAttachmentCount = 1,
    .pColorAttachments = &attachment,
  };

  vkCmdBeginRendering(DISPATCH(VkCommandBuffer, cmd), &info);
}

void shim_vk_clear_color_rect(uint64_t cmd, int32_t x, int32_t y, uint32_t width, uint32_t height,
                              const float* color)
{
  VkClearAttachment attachment = { .aspectMask = VK_IMAGE_ASPECT_COLOR_BIT };

  memcpy(attachment.clearValue.color.float32, color, sizeof(attachment.clearValue.color.float32));

  const VkClearRect rect = { .rect = { { x, y }, { width, height } }, .layerCount = 1 };

  vkCmdClearAttachments(DISPATCH(VkCommandBuffer, cmd), 1, &attachment, 1, &rect);
}

void shim_vk_end_rendering(uint64_t cmd)
{
  vkCmdEndRendering(DISPATCH(VkCommandBuffer, cmd));
}

void shim_vk_copy_image_to_buffer(uint64_t cmd, uint64_t image, int32_t layout, uint64_t buffer,
                                  uint32_t width, uint32_t height)
{
  const VkBufferImageCopy copy = { .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
                                   .imageExtent = { width, height, 1 } };

  vkCmdCopyImageToBuffer(DISPATCH(VkCommandBuffer, cmd), HANDLE(VkImage, image),
                         (VkImageLayout)layout, HANDLE(VkBuffer, buffer), 1, &copy);
}

int32_t shim_vk_create_timeline(uint64_t device, uint64_t initial, uint64_t* out)
{
  const VkSemaphoreTypeCreateInfo type = {
    .sType = VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO,
    .semaphoreType = VK_SEMAPHORE_TYPE_TIMELINE,
    .initialValue = initial,
  };
  const VkSemaphoreCreateInfo info
      = { .sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO, .pNext = &type };
  VkSemaphore semaphore;
  const VkResult result = vkCreateSemaphore(DISPATCH(VkDevice, device), &info, nullptr, &semaphore);
  if (result == VK_SUCCESS) *out = HANDLE_TOKEN(semaphore);
  return result;
}

int32_t shim_vk_signal_timeline(uint64_t device, uint64_t semaphore, uint64_t value)
{
  const VkSemaphoreSignalInfo info = {
    .sType = VK_STRUCTURE_TYPE_SEMAPHORE_SIGNAL_INFO,
    .semaphore = HANDLE(VkSemaphore, semaphore),
    .value = value,
  };
  return vkSignalSemaphore(DISPATCH(VkDevice, device), &info);
}

int32_t shim_vk_submit_wait(uint64_t queue, uint64_t semaphore, uint64_t value, uint64_t stage,
                            uint64_t fence)
{
  const VkSemaphoreSubmitInfo wait = {
    .sType = VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO,
    .semaphore = HANDLE(VkSemaphore, semaphore),
    .value = value,
    .stageMask = stage,
  };
  const VkSubmitInfo2 info = {
    .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO_2,
    .waitSemaphoreInfoCount = 1,
    .pWaitSemaphoreInfos = &wait,
  };
  return vkQueueSubmit2(DISPATCH(VkQueue, queue), 1, &info, HANDLE(VkFence, fence));
}

int32_t shim_vk_create_fence(uint64_t device, uint64_t* out)
{
  const VkFenceCreateInfo info = { .sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO };

  VkFence fence;

  const VkResult result = vkCreateFence(DISPATCH(VkDevice, device), &info, nullptr, &fence);
  if (result == VK_SUCCESS) {
    *out = HANDLE_TOKEN(fence);
  }

  return result;
}

void shim_vk_destroy_fence(uint64_t device, uint64_t fence)
{
  vkDestroyFence(DISPATCH(VkDevice, device), HANDLE(VkFence, fence), nullptr);
}

int32_t shim_vk_submit(uint64_t queue, uint64_t cmd, uint64_t fence, uint64_t signal)
{
  const VkCommandBufferSubmitInfo command = {
    .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_SUBMIT_INFO,
    .commandBuffer = DISPATCH(VkCommandBuffer, cmd),
  };

  const VkSemaphoreSubmitInfo completed = {
    .sType = VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO,
    .semaphore = HANDLE(VkSemaphore, signal),
    .stageMask = VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT,
  };
  const VkSubmitInfo2 info = {
    .signalSemaphoreInfoCount = signal ? 1 : 0,
    .pSignalSemaphoreInfos = &completed,
    .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO_2,
    .commandBufferInfoCount = 1,
    .pCommandBufferInfos = &command,
  };

  return vkQueueSubmit2(DISPATCH(VkQueue, queue), 1, &info, HANDLE(VkFence, fence));
}

int32_t shim_vk_wait_fence(uint64_t device, uint64_t fence, uint64_t timeout)
{
  const VkFence native = HANDLE(VkFence, fence);
  return vkWaitForFences(DISPATCH(VkDevice, device), 1, &native, VK_TRUE, timeout);
}

int32_t shim_vk_wayland_surface(uint64_t instance, uint64_t display, uint64_t surface,
                                uint64_t* out)
{
  const VkWaylandSurfaceCreateInfoKHR info = {
    .sType = VK_STRUCTURE_TYPE_WAYLAND_SURFACE_CREATE_INFO_KHR,
    .display = DISPATCH(struct wl_display*, display),
    .surface = DISPATCH(struct wl_surface*, surface),
  };
  VkSurfaceKHR result;
  VkResult status
      = vkCreateWaylandSurfaceKHR(DISPATCH(VkInstance, instance), &info, nullptr, &result);
  if (status == VK_SUCCESS) *out = HANDLE_TOKEN(result);
  return status;
}

void shim_vk_destroy_surface(uint64_t instance, uint64_t surface)
{
  vkDestroySurfaceKHR(DISPATCH(VkInstance, instance), HANDLE(VkSurfaceKHR, surface), nullptr);
}

int32_t shim_vk_surface_support(uint64_t physical, uint32_t family, uint64_t surface,
                                uint32_t* supported)
{
  return vkGetPhysicalDeviceSurfaceSupportKHR(DISPATCH(VkPhysicalDevice, physical), family,
                                              HANDLE(VkSurfaceKHR, surface), supported);
}

int32_t shim_vk_device_extensions(uint64_t physical, uint32_t* count, void* out)
{
  static_assert(sizeof(VkExtensionProperties) == 260);
  return vkEnumerateDeviceExtensionProperties(DISPATCH(VkPhysicalDevice, physical), nullptr, count,
                                              out);
}

uint32_t shim_vk_maintenance_feature(uint64_t physical)
{
  VkPhysicalDeviceSwapchainMaintenance1FeaturesKHR maintenance = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SWAPCHAIN_MAINTENANCE_1_FEATURES_KHR,
  };
  VkPhysicalDeviceFeatures2 features = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2,
    .pNext = &maintenance,
  };
  vkGetPhysicalDeviceFeatures2(DISPATCH(VkPhysicalDevice, physical), &features);
  return maintenance.swapchainMaintenance1;
}

int32_t shim_vk_surface_formats(uint64_t physical, uint64_t surface, uint32_t* count, void* out)
{
  static_assert(sizeof(VkSurfaceFormatKHR) == 8);
  return vkGetPhysicalDeviceSurfaceFormatsKHR(DISPATCH(VkPhysicalDevice, physical),
                                              HANDLE(VkSurfaceKHR, surface), count, out);
}

int32_t shim_vk_surface_caps(uint64_t physical, uint64_t surface, void* out)
{
  static_assert(sizeof(VkSurfaceCapabilitiesKHR) == 52);
  return vkGetPhysicalDeviceSurfaceCapabilitiesKHR(DISPATCH(VkPhysicalDevice, physical),
                                                   HANDLE(VkSurfaceKHR, surface), out);
}

struct shim_swapchain {
  uint32_t count;
  int32_t format;
  uint32_t width, height, usage, transform, alpha;
  int32_t mode;
  uint32_t clipped;
};

int32_t shim_vk_swapchain(uint64_t device, uint64_t surface, const void* input, uint64_t old,
                          uint64_t* out)
{
  struct shim_swapchain config;
  memcpy(&config, input, sizeof(config));
  const VkSwapchainCreateInfoKHR info = {
    .sType = VK_STRUCTURE_TYPE_SWAPCHAIN_CREATE_INFO_KHR,
    .surface = HANDLE(VkSurfaceKHR, surface),
    .minImageCount = config.count,
    .imageFormat = config.format,
    .imageColorSpace = VK_COLOR_SPACE_SRGB_NONLINEAR_KHR,
    .imageExtent = { config.width, config.height },
    .imageArrayLayers = 1,
    .imageUsage = config.usage,
    .imageSharingMode = VK_SHARING_MODE_EXCLUSIVE,
    .preTransform = config.transform,
    .compositeAlpha = config.alpha,
    .presentMode = config.mode,
    .clipped = config.clipped,
    .oldSwapchain = HANDLE(VkSwapchainKHR, old),
  };
  VkSwapchainKHR chain;
  VkResult status = vkCreateSwapchainKHR(DISPATCH(VkDevice, device), &info, nullptr, &chain);
  if (status == VK_SUCCESS) *out = HANDLE_TOKEN(chain);
  return status;
}

void shim_vk_destroy_swapchain(uint64_t device, uint64_t swapchain)
{
  vkDestroySwapchainKHR(DISPATCH(VkDevice, device), HANDLE(VkSwapchainKHR, swapchain), nullptr);
}

int32_t shim_vk_swapchain_images(uint64_t device, uint64_t swapchain, uint32_t* count, void* out)
{
  static_assert(sizeof(VkImage) == 8);
  return vkGetSwapchainImagesKHR(DISPATCH(VkDevice, device), HANDLE(VkSwapchainKHR, swapchain),
                                 count, out);
}

int32_t shim_vk_create_semaphore(uint64_t device, uint64_t* out)
{
  const VkSemaphoreCreateInfo info = { .sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO };
  VkSemaphore sem;
  VkResult status = vkCreateSemaphore(DISPATCH(VkDevice, device), &info, nullptr, &sem);
  if (status == VK_SUCCESS) *out = HANDLE_TOKEN(sem);
  return status;
}

void shim_vk_destroy_semaphore(uint64_t device, uint64_t semaphore)
{
  vkDestroySemaphore(DISPATCH(VkDevice, device), HANDLE(VkSemaphore, semaphore), nullptr);
}

int32_t shim_vk_reset_fence(uint64_t device, uint64_t fence)
{
  VkFence native = HANDLE(VkFence, fence);
  return vkResetFences(DISPATCH(VkDevice, device), 1, &native);
}

int32_t shim_vk_reset_commands(uint64_t device, uint64_t pool)
{
  return vkResetCommandPool(DISPATCH(VkDevice, device), HANDLE(VkCommandPool, pool), 0);
}

int32_t shim_vk_acquire(uint64_t device, uint64_t chain, uint64_t timeout, uint64_t fence,
                        uint32_t* index)
{
  return vkAcquireNextImageKHR(DISPATCH(VkDevice, device), HANDLE(VkSwapchainKHR, chain), timeout,
                               VK_NULL_HANDLE, HANDLE(VkFence, fence), index);
}

int32_t shim_vk_present(uint64_t queue, uint64_t chain, uint32_t index, uint64_t ready,
                        uint64_t fence)
{
  const VkFence retired = HANDLE(VkFence, fence);
  const VkSwapchainPresentFenceInfoKHR completion = {
    .sType = VK_STRUCTURE_TYPE_SWAPCHAIN_PRESENT_FENCE_INFO_KHR,
    .swapchainCount = 1,
    .pFences = &retired,
  };
  const VkSwapchainKHR swapchain = HANDLE(VkSwapchainKHR, chain);
  const VkSemaphore wait = HANDLE(VkSemaphore, ready);
  const VkPresentInfoKHR info = {
    .sType = VK_STRUCTURE_TYPE_PRESENT_INFO_KHR,
    .pNext = &completion,
    .waitSemaphoreCount = 1,
    .pWaitSemaphores = &wait,
    .swapchainCount = 1,
    .pSwapchains = &swapchain,
    .pImageIndices = &index,
  };
  return vkQueuePresentKHR(DISPATCH(VkQueue, queue), &info);
}

int32_t shim_vk_extension_count(uint64_t physical, uint32_t* count)
{
  return shim_vk_device_extensions(physical, count, nullptr);
}

int32_t shim_vk_format_count(uint64_t physical, uint64_t surface, uint32_t* count)
{
  return shim_vk_surface_formats(physical, surface, count, nullptr);
}

int32_t shim_vk_image_count(uint64_t device, uint64_t chain, uint32_t* count)
{
  return shim_vk_swapchain_images(device, chain, count, nullptr);
}

void shim_vk_write_mapped_bytes(uint64_t mapped, uint64_t offset, const uint8_t* data,
                                uint64_t size)
{
  memcpy(DISPATCH(uint8_t*, mapped) + offset, data, size);
}

int32_t shim_vk_flush_memory(uint64_t device, uint64_t memory)
{
  const VkMappedMemoryRange range = {
    .sType = VK_STRUCTURE_TYPE_MAPPED_MEMORY_RANGE,
    .memory = HANDLE(VkDeviceMemory, memory),
    .size = VK_WHOLE_SIZE,
  };
  return vkFlushMappedMemoryRanges(DISPATCH(VkDevice, device), 1, &range);
}

void shim_vk_copy_buffer_to_image(uint64_t cmd, uint64_t buffer, uint64_t image, int32_t layout,
                                  uint32_t width, uint32_t height)
{
  const VkBufferImageCopy copy = { .imageSubresource = { VK_IMAGE_ASPECT_COLOR_BIT, 0, 0, 1 },
                                   .imageExtent = { width, height, 1 } };
  vkCmdCopyBufferToImage(DISPATCH(VkCommandBuffer, cmd), HANDLE(VkBuffer, buffer),
                         HANDLE(VkImage, image), (VkImageLayout)layout, 1, &copy);
}

int32_t shim_vk_create_shader(uint64_t device, const uint8_t* code, uint64_t size, uint64_t* out)
{
  // embedded byte strings need not be aligned for SPIR-V words
  if (!size || size > SIZE_MAX || size % sizeof(uint32_t)) return VK_ERROR_INITIALIZATION_FAILED;
  uint32_t* words = malloc(size);
  if (!words) return VK_ERROR_OUT_OF_HOST_MEMORY;
  memcpy(words, code, size);
  const VkShaderModuleCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_SHADER_MODULE_CREATE_INFO,
    .codeSize = size,
    .pCode = words,
  };
  VkShaderModule shader;
  VkResult status = vkCreateShaderModule(DISPATCH(VkDevice, device), &info, nullptr, &shader);
  free(words);
  if (status == VK_SUCCESS) *out = HANDLE_TOKEN(shader);
  return status;
}

void shim_vk_destroy_shader(uint64_t device, uint64_t shader)
{
  vkDestroyShaderModule(DISPATCH(VkDevice, device), HANDLE(VkShaderModule, shader), nullptr);
}

int32_t shim_vk_create_sampler(uint64_t device, int32_t filter, int32_t address, uint64_t* out)
{
  const VkSamplerCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_SAMPLER_CREATE_INFO,
    .magFilter = (VkFilter)filter,
    .minFilter = (VkFilter)filter,
    .addressModeU = (VkSamplerAddressMode)address,
    .addressModeV = (VkSamplerAddressMode)address,
    .addressModeW = (VkSamplerAddressMode)address,
  };
  VkSampler sampler;
  VkResult status = vkCreateSampler(DISPATCH(VkDevice, device), &info, nullptr, &sampler);
  if (status == VK_SUCCESS) *out = HANDLE_TOKEN(sampler);
  return status;
}

void shim_vk_destroy_sampler(uint64_t device, uint64_t sampler)
{
  vkDestroySampler(DISPATCH(VkDevice, device), HANDLE(VkSampler, sampler), nullptr);
}

int32_t shim_vk_create_sampler_layout(uint64_t device, uint64_t* out)
{
  const VkDescriptorSetLayoutBinding binding = {
    .descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
    .descriptorCount = 1,
    .stageFlags = VK_SHADER_STAGE_FRAGMENT_BIT,
  };
  const VkDescriptorSetLayoutCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_LAYOUT_CREATE_INFO,
    .bindingCount = 1,
    .pBindings = &binding,
  };
  VkDescriptorSetLayout layout;
  VkResult status
      = vkCreateDescriptorSetLayout(DISPATCH(VkDevice, device), &info, nullptr, &layout);
  if (status == VK_SUCCESS) *out = HANDLE_TOKEN(layout);
  return status;
}

void shim_vk_destroy_set_layout(uint64_t device, uint64_t layout)
{
  vkDestroyDescriptorSetLayout(DISPATCH(VkDevice, device), HANDLE(VkDescriptorSetLayout, layout),
                               nullptr);
}

int32_t shim_vk_create_sampler_pool(uint64_t device, uint32_t count, uint64_t* out)
{
  const VkDescriptorPoolSize size = { VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER, count };
  const VkDescriptorPoolCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_POOL_CREATE_INFO,
    .maxSets = count,
    .poolSizeCount = 1,
    .pPoolSizes = &size,
  };
  VkDescriptorPool pool;
  VkResult status = vkCreateDescriptorPool(DISPATCH(VkDevice, device), &info, nullptr, &pool);
  if (status == VK_SUCCESS) *out = HANDLE_TOKEN(pool);
  return status;
}

void shim_vk_destroy_descriptor_pool(uint64_t device, uint64_t pool)
{
  vkDestroyDescriptorPool(DISPATCH(VkDevice, device), HANDLE(VkDescriptorPool, pool), nullptr);
}

int32_t shim_vk_allocate_set(uint64_t device, uint64_t pool, uint64_t layout, uint64_t* out)
{
  const VkDescriptorSetLayout bindings = HANDLE(VkDescriptorSetLayout, layout);
  const VkDescriptorSetAllocateInfo info = {
    .sType = VK_STRUCTURE_TYPE_DESCRIPTOR_SET_ALLOCATE_INFO,
    .descriptorPool = HANDLE(VkDescriptorPool, pool),
    .descriptorSetCount = 1,
    .pSetLayouts = &bindings,
  };
  VkDescriptorSet set;
  VkResult status = vkAllocateDescriptorSets(DISPATCH(VkDevice, device), &info, &set);
  if (status == VK_SUCCESS) *out = HANDLE_TOKEN(set);
  return status;
}

void shim_vk_write_sampler(uint64_t device, uint64_t descriptor, uint64_t sampler, uint64_t view,
                           int32_t layout)
{
  const VkDescriptorImageInfo image = {
    .sampler = HANDLE(VkSampler, sampler),
    .imageView = HANDLE(VkImageView, view),
    .imageLayout = (VkImageLayout)layout,
  };
  const VkWriteDescriptorSet write = {
    .sType = VK_STRUCTURE_TYPE_WRITE_DESCRIPTOR_SET,
    .dstSet = HANDLE(VkDescriptorSet, descriptor),
    .descriptorCount = 1,
    .descriptorType = VK_DESCRIPTOR_TYPE_COMBINED_IMAGE_SAMPLER,
    .pImageInfo = &image,
  };
  vkUpdateDescriptorSets(DISPATCH(VkDevice, device), 1, &write, 0, nullptr);
}

int32_t shim_vk_create_pipeline_layout(uint64_t device, uint64_t bindings, uint32_t vertex_bytes,
                                       uint64_t* out)
{
  const VkDescriptorSetLayout set = HANDLE(VkDescriptorSetLayout, bindings);
  const VkPushConstantRange range = { VK_SHADER_STAGE_VERTEX_BIT, 0, vertex_bytes };
  const VkPipelineLayoutCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_PIPELINE_LAYOUT_CREATE_INFO,
    .setLayoutCount = 1,
    .pSetLayouts = &set,
    .pushConstantRangeCount = 1,
    .pPushConstantRanges = &range,
  };
  VkPipelineLayout layout;
  VkResult status = vkCreatePipelineLayout(DISPATCH(VkDevice, device), &info, nullptr, &layout);
  if (status == VK_SUCCESS) *out = HANDLE_TOKEN(layout);
  return status;
}

void shim_vk_destroy_pipeline_layout(uint64_t device, uint64_t layout)
{
  vkDestroyPipelineLayout(DISPATCH(VkDevice, device), HANDLE(VkPipelineLayout, layout), nullptr);
}

struct shim_vk_color_config {
  int32_t format, topology, src, dst;
};

static_assert(sizeof(struct shim_vk_color_config) == 16);

int32_t shim_vk_create_color_pipeline(uint64_t device, uint64_t layout, uint64_t vertex,
                                      uint64_t fragment, const void* config, uint64_t* out)
{
  struct shim_vk_color_config state;
  memcpy(&state, config, sizeof(state));
  const VkFormat color = (VkFormat)state.format;
  const VkPipelineRenderingCreateInfo rendering = {
    .sType = VK_STRUCTURE_TYPE_PIPELINE_RENDERING_CREATE_INFO,
    .colorAttachmentCount = 1,
    .pColorAttachmentFormats = &color,
  };
  const VkPipelineShaderStageCreateInfo stages[] = {
    { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
      .stage = VK_SHADER_STAGE_VERTEX_BIT,
      .module = HANDLE(VkShaderModule, vertex),
      .pName = "main" },
    { .sType = VK_STRUCTURE_TYPE_PIPELINE_SHADER_STAGE_CREATE_INFO,
      .stage = VK_SHADER_STAGE_FRAGMENT_BIT,
      .module = HANDLE(VkShaderModule, fragment),
      .pName = "main" },
  };
  const VkPipelineVertexInputStateCreateInfo input = {
    .sType = VK_STRUCTURE_TYPE_PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO,
  };
  const VkPipelineInputAssemblyStateCreateInfo assembly = {
    .sType = VK_STRUCTURE_TYPE_PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
    .topology = (VkPrimitiveTopology)state.topology,
  };
  const VkPipelineViewportStateCreateInfo viewport = {
    .sType = VK_STRUCTURE_TYPE_PIPELINE_VIEWPORT_STATE_CREATE_INFO,
    .viewportCount = 1,
    .scissorCount = 1,
  };
  const VkPipelineRasterizationStateCreateInfo raster = {
    .sType = VK_STRUCTURE_TYPE_PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
    .lineWidth = 1.0f,
  };
  const VkPipelineMultisampleStateCreateInfo sampling = {
    .sType = VK_STRUCTURE_TYPE_PIPELINE_MULTISAMPLE_STATE_CREATE_INFO,
    .rasterizationSamples = VK_SAMPLE_COUNT_1_BIT,
  };
  const VkPipelineColorBlendAttachmentState attachment = {
    .blendEnable = VK_TRUE,
    .srcColorBlendFactor = (VkBlendFactor)state.src,
    .dstColorBlendFactor = (VkBlendFactor)state.dst,
    .srcAlphaBlendFactor = (VkBlendFactor)state.src,
    .dstAlphaBlendFactor = (VkBlendFactor)state.dst,
    .colorWriteMask = VK_COLOR_COMPONENT_R_BIT | VK_COLOR_COMPONENT_G_BIT | VK_COLOR_COMPONENT_B_BIT
        | VK_COLOR_COMPONENT_A_BIT,
  };
  const VkPipelineColorBlendStateCreateInfo blend = {
    .sType = VK_STRUCTURE_TYPE_PIPELINE_COLOR_BLEND_STATE_CREATE_INFO,
    .attachmentCount = 1,
    .pAttachments = &attachment,
  };
  const VkDynamicState states[] = { VK_DYNAMIC_STATE_VIEWPORT, VK_DYNAMIC_STATE_SCISSOR };
  const VkPipelineDynamicStateCreateInfo dynamic = {
    .sType = VK_STRUCTURE_TYPE_PIPELINE_DYNAMIC_STATE_CREATE_INFO,
    .dynamicStateCount = 2,
    .pDynamicStates = states,
  };
  const VkGraphicsPipelineCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_GRAPHICS_PIPELINE_CREATE_INFO,
    .pNext = &rendering,
    .stageCount = 2,
    .pStages = stages,
    .pVertexInputState = &input,
    .pInputAssemblyState = &assembly,
    .pViewportState = &viewport,
    .pRasterizationState = &raster,
    .pMultisampleState = &sampling,
    .pColorBlendState = &blend,
    .pDynamicState = &dynamic,
    .layout = HANDLE(VkPipelineLayout, layout),
  };
  VkPipeline pipeline;
  VkResult status = vkCreateGraphicsPipelines(DISPATCH(VkDevice, device), VK_NULL_HANDLE, 1, &info,
                                              nullptr, &pipeline);
  if (status == VK_SUCCESS) *out = HANDLE_TOKEN(pipeline);
  return status;
}

void shim_vk_destroy_pipeline(uint64_t device, uint64_t pipeline)
{
  vkDestroyPipeline(DISPATCH(VkDevice, device), HANDLE(VkPipeline, pipeline), nullptr);
}

void shim_vk_bind_graphics_pipeline(uint64_t cmd, uint64_t pipeline)
{
  vkCmdBindPipeline(DISPATCH(VkCommandBuffer, cmd), VK_PIPELINE_BIND_POINT_GRAPHICS,
                    HANDLE(VkPipeline, pipeline));
}

void shim_vk_set_viewport(uint64_t cmd, uint32_t width, uint32_t height)
{
  const VkViewport viewport = { .width = (float)width, .height = (float)height, .maxDepth = 1.0f };
  vkCmdSetViewport(DISPATCH(VkCommandBuffer, cmd), 0, 1, &viewport);
}

void shim_vk_set_scissor(uint64_t cmd, int32_t x, int32_t y, uint32_t width, uint32_t height)
{
  const VkRect2D rect = { { x, y }, { width, height } };
  vkCmdSetScissor(DISPATCH(VkCommandBuffer, cmd), 0, 1, &rect);
}

void shim_vk_bind_graphics_set(uint64_t cmd, uint64_t layout, uint64_t descriptor)
{
  const VkDescriptorSet set = HANDLE(VkDescriptorSet, descriptor);
  vkCmdBindDescriptorSets(DISPATCH(VkCommandBuffer, cmd), VK_PIPELINE_BIND_POINT_GRAPHICS,
                          HANDLE(VkPipelineLayout, layout), 0, 1, &set, 0, nullptr);
}

void shim_vk_push_vertex_constants(uint64_t cmd, uint64_t layout, const float* data, uint32_t size)
{
  vkCmdPushConstants(DISPATCH(VkCommandBuffer, cmd), HANDLE(VkPipelineLayout, layout),
                     VK_SHADER_STAGE_VERTEX_BIT, 0, size, data);
}

void shim_vk_draw(uint64_t cmd, uint32_t vertices)
{
  vkCmdDraw(DISPATCH(VkCommandBuffer, cmd), vertices, 1, 0, 0);
}
