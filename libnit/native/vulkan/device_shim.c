#include "vulkan_shim.h"

static_assert(VK_MAX_MEMORY_TYPES == 32);
static_assert(VK_MAX_PHYSICAL_DEVICE_NAME_SIZE == 256);
static_assert(VK_MAX_DRIVER_NAME_SIZE == 256);
static_assert(VK_MAX_DRIVER_INFO_SIZE == 256);
static_assert(sizeof(VkQueueFamilyProperties) == 24);
static_assert(sizeof(VkExtensionProperties) == 260);

struct shim_vk_properties {
  uint32_t version;
  uint32_t framebuffer_width;
  uint32_t framebuffer_height;
  float timestamp_period;
  char name[VK_MAX_PHYSICAL_DEVICE_NAME_SIZE];
  char driver[VK_MAX_DRIVER_NAME_SIZE];
  char info[VK_MAX_DRIVER_INFO_SIZE];
};

static_assert(sizeof(struct shim_vk_properties) == 784);

struct shim_vk_features {
  uint32_t rendering;
  uint32_t sync;
  uint32_t timeline;
  uint32_t swapchain_maintenance1;
  uint32_t host_query_reset;
  uint32_t push_descriptor;
  uint32_t buffer_address;
};

static_assert(sizeof(struct shim_vk_features) == 28);

struct shim_vk_device_config {
  uint32_t family;
  struct shim_vk_features features;
  uint32_t ext_count;
  uint32_t transfer;
};

static_assert(sizeof(struct shim_vk_device_config) == 40);

int32_t shim_vk_instance_version(void* version_out)
{
  uint32_t version = 0;
  const VkResult result = vkEnumerateInstanceVersion(&version);

  if (result == VK_SUCCESS) {
    shim_vk_store_u32(version_out, version);
  }

  return result;
}

int32_t shim_vk_instance_extension_count(void* count_out)
{
  uint32_t count = 0;
  const VkResult result = vkEnumerateInstanceExtensionProperties(nullptr, &count, nullptr);

  if (result == VK_SUCCESS) {
    shim_vk_store_u32(count_out, count);
  }

  return result;
}

int32_t shim_vk_instance_extensions(void* count_io, void* out, uint64_t out_bytes)
{
  uint32_t count = shim_vk_load_u32(count_io);
  const uint64_t needed
      = (uint64_t)count * sizeof(VkExtensionProperties) + alignof(VkExtensionProperties) - 1;

  if (out_bytes < needed) {
    return VK_ERROR_OUT_OF_HOST_MEMORY;
  }

  VkExtensionProperties* aligned = shim_vk_align_ptr(out, alignof(VkExtensionProperties));
  const VkResult result = vkEnumerateInstanceExtensionProperties(nullptr, &count, aligned);

  if (result == VK_SUCCESS || result == VK_INCOMPLETE) {
    if (aligned != out) {
      memmove(out, aligned, (size_t)count * sizeof(VkExtensionProperties));
    }

    shim_vk_store_u32(count_io, count);
  }

  return result;
}

int32_t shim_vk_create_instance(
    uint32_t version, const uint8_t* ext_bytes, uint64_t ext_len, uint32_t ext_count, void* out)
{
  const char* extensions[shim_vk_max_extensions];
  if (!shim_vk_unpack_extensions(
          ext_bytes, ext_len, ext_count, extensions, shim_vk_max_extensions)) {
    return VK_ERROR_EXTENSION_NOT_PRESENT;
  }

  const VkApplicationInfo app = {
    .sType = VK_STRUCTURE_TYPE_APPLICATION_INFO,
    .apiVersion = version,
  };

  const VkInstanceCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_INSTANCE_CREATE_INFO,
    .pApplicationInfo = &app,
    .enabledExtensionCount = ext_count,
    .ppEnabledExtensionNames = ext_count ? extensions : nullptr,
  };

  VkInstance instance;
  const VkResult result = vkCreateInstance(&info, nullptr, &instance);

  if (result == VK_SUCCESS) {
    shim_vk_store_u64(out, VK_TOKEN(instance));
  }

  return result;
}

int32_t shim_vk_physical_device_count(uint64_t instance, void* count_out)
{
  uint32_t count = 0;
  const VkResult result
      = vkEnumeratePhysicalDevices(VK_DISPATCH(VkInstance, instance), &count, nullptr);

  if (result == VK_SUCCESS) {
    shim_vk_store_u32(count_out, count);
  }

  return result;
}

int32_t shim_vk_physical_devices(uint64_t instance, void* count_io, void* out, uint64_t out_bytes)
{
  uint32_t count = shim_vk_load_u32(count_io);
  const uint64_t needed
      = (uint64_t)count * sizeof(VkPhysicalDevice) + alignof(VkPhysicalDevice) - 1;

  if (out_bytes < needed) {
    return VK_ERROR_OUT_OF_HOST_MEMORY;
  }

  VkPhysicalDevice* devices = shim_vk_align_ptr(out, alignof(VkPhysicalDevice));
  const VkResult result
      = vkEnumeratePhysicalDevices(VK_DISPATCH(VkInstance, instance), &count, devices);

  if (result == VK_SUCCESS || result == VK_INCOMPLETE) {
    unsigned char* dst = out;

    for (uint32_t i = 0; i < count; ++i) {
      shim_vk_store_u64(dst + (size_t)i * sizeof(uint64_t), VK_TOKEN(devices[i]));
    }

    shim_vk_store_u32(count_io, count);
  }

  return result;
}

void shim_vk_physical_properties(uint64_t physical, void* out)
{
  const VkPhysicalDevice dev = VK_DISPATCH(VkPhysicalDevice, physical);

  VkPhysicalDeviceProperties props = { };
  vkGetPhysicalDeviceProperties(dev, &props);

  struct shim_vk_properties result = {
    .version = props.apiVersion,
    .framebuffer_width = props.limits.maxFramebufferWidth,
    .framebuffer_height = props.limits.maxFramebufferHeight,
    .timestamp_period = props.limits.timestampPeriod,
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

void shim_vk_device_features(uint64_t physical, void* out)
{
  VkPhysicalDeviceVulkan12Features core12 = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES,
  };

  VkPhysicalDeviceVulkan13Features core13 = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
    .pNext = &core12,
  };

  VkPhysicalDeviceVulkan14Features core14 = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_4_FEATURES,
    .pNext = &core13,
  };

  VkPhysicalDeviceFeatures2 features = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_FEATURES_2,
    .pNext = &core14,
  };

  vkGetPhysicalDeviceFeatures2(VK_DISPATCH(VkPhysicalDevice, physical), &features);

  const struct shim_vk_features result = {
    .rendering = core13.dynamicRendering,
    .sync = core13.synchronization2,
    .timeline = core12.timelineSemaphore,
    .host_query_reset = core12.hostQueryReset,
    .push_descriptor = core14.pushDescriptor,
    .buffer_address = core12.bufferDeviceAddress,
  };

  memcpy(out, &result, sizeof(result));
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

  vkGetPhysicalDeviceFeatures2(VK_DISPATCH(VkPhysicalDevice, physical), &features);

  return maintenance.swapchainMaintenance1;
}

void shim_vk_queue_family_count(uint64_t physical, void* count_out)
{
  uint32_t count = 0;
  vkGetPhysicalDeviceQueueFamilyProperties(
      VK_DISPATCH(VkPhysicalDevice, physical), &count, nullptr);

  shim_vk_store_u32(count_out, count);
}

int32_t shim_vk_queue_family_flags(
    uint64_t physical, void* count_io, void* scratch, uint64_t scratch_bytes, void* out_flags)
{
  uint32_t count = shim_vk_load_u32(count_io);
  const uint64_t needed
      = (uint64_t)count * sizeof(VkQueueFamilyProperties) + alignof(VkQueueFamilyProperties) - 1;

  if (scratch_bytes < needed) {
    return VK_ERROR_OUT_OF_HOST_MEMORY;
  }

  VkQueueFamilyProperties* families = shim_vk_align_ptr(scratch, alignof(VkQueueFamilyProperties));
  vkGetPhysicalDeviceQueueFamilyProperties(
      VK_DISPATCH(VkPhysicalDevice, physical), &count, families);

  unsigned char* dst = out_flags;
  for (uint32_t i = 0; i < count; ++i) {
    shim_vk_store_u32(dst + (size_t)i * sizeof(uint32_t), families[i].queueFlags);
  }

  shim_vk_store_u32(count_io, count);
  return VK_SUCCESS;
}

int32_t shim_vk_queue_timestamp_bits(uint64_t physical, uint32_t family, void* count_io,
                                     void* scratch, uint64_t scratch_bytes, void* out_bits)
{
  uint32_t count = shim_vk_load_u32(count_io);
  const uint64_t needed
      = (uint64_t)count * sizeof(VkQueueFamilyProperties) + alignof(VkQueueFamilyProperties) - 1;

  if (scratch_bytes < needed || family >= count) {
    return VK_ERROR_OUT_OF_HOST_MEMORY;
  }

  VkQueueFamilyProperties* families = shim_vk_align_ptr(scratch, alignof(VkQueueFamilyProperties));
  vkGetPhysicalDeviceQueueFamilyProperties(
      VK_DISPATCH(VkPhysicalDevice, physical), &count, families);

  const uint32_t bits = family < count ? families[family].timestampValidBits : 0;

  shim_vk_store_u32(out_bits, bits);
  shim_vk_store_u32(count_io, count);

  return VK_SUCCESS;
}

int32_t shim_vk_queue_transfer_granularity(
    uint64_t physical, uint32_t family, void* count_io, void* scratch, uint64_t scratch_bytes,
    void* out_extent)
{
  uint32_t count = shim_vk_load_u32(count_io);
  const uint64_t needed
      = (uint64_t)count * sizeof(VkQueueFamilyProperties) + alignof(VkQueueFamilyProperties) - 1;

  if (scratch_bytes < needed || family >= count) {
    return VK_ERROR_OUT_OF_HOST_MEMORY;
  }

  VkQueueFamilyProperties* families = shim_vk_align_ptr(scratch, alignof(VkQueueFamilyProperties));
  vkGetPhysicalDeviceQueueFamilyProperties(
      VK_DISPATCH(VkPhysicalDevice, physical), &count, families);

  uint32_t ext[3] = { 0, 0, 0 };
  if (family < count) {
    ext[0] = families[family].minImageTransferGranularity.width;
    ext[1] = families[family].minImageTransferGranularity.height;
    ext[2] = families[family].minImageTransferGranularity.depth;
  }

  memcpy(out_extent, ext, sizeof(ext));
  shim_vk_store_u32(count_io, count);

  return VK_SUCCESS;
}

uint32_t shim_vk_memory_type_flags(uint64_t physical, void* out_flags)
{
  VkPhysicalDeviceMemoryProperties props;
  vkGetPhysicalDeviceMemoryProperties(VK_DISPATCH(VkPhysicalDevice, physical), &props);

  unsigned char* dst = out_flags;
  for (uint32_t i = 0; i < props.memoryTypeCount; ++i) {
    shim_vk_store_u32(dst + (size_t)i * sizeof(uint32_t), props.memoryTypes[i].propertyFlags);
  }

  return props.memoryTypeCount;
}

int32_t shim_vk_extension_count(uint64_t physical, void* count_out)
{
  uint32_t count = 0;
  const VkResult result = vkEnumerateDeviceExtensionProperties(
      VK_DISPATCH(VkPhysicalDevice, physical), nullptr, &count, nullptr);

  if (result == VK_SUCCESS) {
    shim_vk_store_u32(count_out, count);
  }

  return result;
}

int32_t shim_vk_device_extensions(uint64_t physical, void* count_io, void* out, uint64_t out_bytes)
{
  uint32_t count = shim_vk_load_u32(count_io);
  const uint64_t needed
      = (uint64_t)count * sizeof(VkExtensionProperties) + alignof(VkExtensionProperties) - 1;

  if (out_bytes < needed) {
    return VK_ERROR_OUT_OF_HOST_MEMORY;
  }

  VkExtensionProperties* aligned = shim_vk_align_ptr(out, alignof(VkExtensionProperties));
  const VkResult result = vkEnumerateDeviceExtensionProperties(
      VK_DISPATCH(VkPhysicalDevice, physical), nullptr, &count, aligned);

  if (result == VK_SUCCESS || result == VK_INCOMPLETE) {
    if (aligned != out) {
      memmove(out, aligned, (size_t)count * sizeof(VkExtensionProperties));
    }

    shim_vk_store_u32(count_io, count);
  }

  return result;
}

int32_t shim_vk_create_device(
    uint64_t physical, const void* config_in, const uint8_t* ext_bytes, uint64_t ext_len, void* out)
{
  struct shim_vk_device_config config;
  memcpy(&config, config_in, sizeof(config));

  const char* extensions[shim_vk_max_extensions];
  if (!shim_vk_unpack_extensions(
          ext_bytes, ext_len, config.ext_count, extensions, shim_vk_max_extensions)) {
    return VK_ERROR_EXTENSION_NOT_PRESENT;
  }

  const float priority = 1.0f;
  const VkDeviceQueueCreateInfo queues[2] = {
    {
      .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
      .queueFamilyIndex = config.family,
      .queueCount = 1,
      .pQueuePriorities = &priority,
    },
    {
      .sType = VK_STRUCTURE_TYPE_DEVICE_QUEUE_CREATE_INFO,
      .queueFamilyIndex = config.transfer,
      .queueCount = 1,
      .pQueuePriorities = &priority,
    },
  };

  const uint32_t queue_count = (config.transfer && config.transfer != config.family) ? 2 : 1;

  VkPhysicalDeviceSwapchainMaintenance1FeaturesKHR maintenance = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_SWAPCHAIN_MAINTENANCE_1_FEATURES_KHR,
    .swapchainMaintenance1 = config.features.swapchain_maintenance1,
  };

  VkPhysicalDeviceVulkan12Features core12 = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_2_FEATURES,
    .pNext = config.features.swapchain_maintenance1 ? &maintenance : nullptr,
    .hostQueryReset = config.features.host_query_reset,
    .timelineSemaphore = config.features.timeline,
    .bufferDeviceAddress = config.features.buffer_address,
  };

  VkPhysicalDeviceVulkan13Features core13 = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_3_FEATURES,
    .pNext = &core12,
    .synchronization2 = config.features.sync,
    .dynamicRendering = config.features.rendering,
  };

  const VkPhysicalDeviceVulkan14Features core14 = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_VULKAN_1_4_FEATURES,
    .pNext = &core13,
    .pushDescriptor = config.features.push_descriptor,
  };

  const VkDeviceCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_DEVICE_CREATE_INFO,
    .pNext = &core14,
    .queueCreateInfoCount = queue_count,
    .pQueueCreateInfos = queues,
    .enabledExtensionCount = config.ext_count,
    .ppEnabledExtensionNames = config.ext_count ? extensions : nullptr,
  };

  VkDevice device;
  const VkResult result
      = vkCreateDevice(VK_DISPATCH(VkPhysicalDevice, physical), &info, nullptr, &device);

  if (result == VK_SUCCESS) {
    shim_vk_store_u64(out, VK_TOKEN(device));
  }

  return result;
}

void shim_vk_get_queue(uint64_t device, uint32_t family, void* out)
{
  VkQueue queue;
  vkGetDeviceQueue(VK_DISPATCH(VkDevice, device), family, 0, &queue);

  shim_vk_store_u64(out, VK_TOKEN(queue));
}

int32_t shim_vk_image_limits(
    uint64_t physical, int32_t format, uint32_t usage, void* width_out, void* height_out)
{
  VkImageFormatProperties props;
  const VkResult result = vkGetPhysicalDeviceImageFormatProperties(
      VK_DISPATCH(VkPhysicalDevice, physical), (VkFormat)format, VK_IMAGE_TYPE_2D,
      VK_IMAGE_TILING_OPTIMAL, usage, 0, &props);

  if (result == VK_SUCCESS) {
    shim_vk_store_u32(width_out, props.maxExtent.width);
    shim_vk_store_u32(height_out, props.maxExtent.height);
  }

  return result;
}

uint32_t shim_vk_sync_fd_sem_supported(uint64_t physical)
{
  const VkPhysicalDeviceExternalSemaphoreInfo info = {
    .sType = VK_STRUCTURE_TYPE_PHYSICAL_DEVICE_EXTERNAL_SEMAPHORE_INFO,
    .handleType = VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT,
  };

  VkExternalSemaphoreProperties props = {
    .sType = VK_STRUCTURE_TYPE_EXTERNAL_SEMAPHORE_PROPERTIES,
  };

  vkGetPhysicalDeviceExternalSemaphoreProperties(
      VK_DISPATCH(VkPhysicalDevice, physical), &info, &props);

  return (props.externalSemaphoreFeatures & VK_EXTERNAL_SEMAPHORE_FEATURE_EXPORTABLE_BIT) ? 1u : 0u;
}

uint64_t shim_vk_load_sem_fd_fn(uint64_t device)
{
  const PFN_vkVoidFunction fn
      = vkGetDeviceProcAddr(VK_DISPATCH(VkDevice, device), "vkGetSemaphoreFdKHR");

  return (uint64_t)(uintptr_t)fn;
}
