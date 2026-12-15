#include "vulkan_shim.h"

constexpr uint32_t shim_vk_max_timestamp_queries = 8;
constexpr uint32_t shim_vk_max_time_domains = 32;

int32_t shim_vk_create_timestamp_pool(uint64_t device, uint32_t count, void* out)
{
  const VkQueryPoolCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_QUERY_POOL_CREATE_INFO,
    .queryType = VK_QUERY_TYPE_TIMESTAMP,
    .queryCount = count,
  };

  VkQueryPool pool;
  const VkResult result = vkCreateQueryPool(VK_DISPATCH(VkDevice, device), &info, nullptr, &pool);

  if (result == VK_SUCCESS) {
    shim_vk_store_u64(out, VK_TOKEN(pool));
  }

  return result;
}

int32_t shim_vk_read_timestamps(uint64_t device, uint64_t pool, uint32_t first, uint32_t count,
                                void* out_values, void* out_avail)
{
  if (count == 0 || count > shim_vk_max_timestamp_queries) {
    return VK_ERROR_OUT_OF_HOST_MEMORY;
  }

  uint64_t pairs[shim_vk_max_timestamp_queries * 2];
  const VkResult result = vkGetQueryPoolResults(
      VK_DISPATCH(VkDevice, device), VK_HANDLE(VkQueryPool, pool), first, count,
      (size_t)count * 2 * sizeof(uint64_t), pairs, 2 * sizeof(uint64_t),
      VK_QUERY_RESULT_64_BIT | VK_QUERY_RESULT_WITH_AVAILABILITY_BIT);

  if (result == VK_SUCCESS || result == VK_NOT_READY) {
    unsigned char* dst_val = out_values;
    unsigned char* dst_av = out_avail;
    for (uint32_t i = 0; i < count; ++i) {
      shim_vk_store_u64(dst_val + (size_t)i * sizeof(uint64_t), pairs[i * 2]);
      shim_vk_store_u64(dst_av + (size_t)i * sizeof(uint64_t), pairs[i * 2 + 1]);
    }
  }

  return result;
}

int32_t shim_vk_calibrated_domains_supported(uint64_t instance, uint64_t physical, uint32_t use_khr,
                                             void* out_supported)
{
  shim_vk_store_u32(out_supported, 0);

  const VkInstance inst = VK_DISPATCH(VkInstance, instance);
  const VkPhysicalDevice dev = VK_DISPATCH(VkPhysicalDevice, physical);
  const char* name = use_khr ? "vkGetPhysicalDeviceCalibrateableTimeDomainsKHR"
                             : "vkGetPhysicalDeviceCalibrateableTimeDomainsEXT";
  const PFN_vkGetPhysicalDeviceCalibrateableTimeDomainsKHR query_fn
      = (PFN_vkGetPhysicalDeviceCalibrateableTimeDomainsKHR)vkGetInstanceProcAddr(inst, name);
  if (query_fn == nullptr) {
    return VK_SUCCESS;
  }

  uint32_t count = 0;
  VkResult result = query_fn(dev, &count, nullptr);
  if (result != VK_SUCCESS || count == 0) {
    return result;
  }

  if (count > shim_vk_max_time_domains) {
    count = shim_vk_max_time_domains;
  }

  VkTimeDomainKHR domains[shim_vk_max_time_domains];
  result = query_fn(dev, &count, domains);
  if (result != VK_SUCCESS && result != VK_INCOMPLETE) {
    return result;
  }

  bool has_device = false;
  bool has_monotonic = false;
  for (uint32_t i = 0; i < count; ++i) {
    if (domains[i] == VK_TIME_DOMAIN_DEVICE_KHR) {
      has_device = true;
    }
    if (domains[i] == VK_TIME_DOMAIN_CLOCK_MONOTONIC_KHR) {
      has_monotonic = true;
    }
  }

  shim_vk_store_u32(out_supported, (has_device && has_monotonic) ? 1u : 0u);
  return VK_SUCCESS;
}

uint64_t shim_vk_load_calibrated_fn(uint64_t device, uint32_t use_khr)
{
  const char* name = use_khr ? "vkGetCalibratedTimestampsKHR" : "vkGetCalibratedTimestampsEXT";
  const PFN_vkVoidFunction fn = vkGetDeviceProcAddr(VK_DISPATCH(VkDevice, device), name);
  return (uint64_t)(uintptr_t)fn;
}

int32_t shim_vk_get_calibrated_timestamps(uint64_t device, uint64_t fn_token,
                                          void* out_device_ticks, void* out_host_ns,
                                          void* out_max_dev_ns)
{
  if (fn_token == 0) {
    return VK_ERROR_EXTENSION_NOT_PRESENT;
  }

  const PFN_vkGetCalibratedTimestampsKHR get_ts
      = (PFN_vkGetCalibratedTimestampsKHR)(uintptr_t)fn_token;
  const VkCalibratedTimestampInfoKHR infos[2] = {
    {
        .sType = VK_STRUCTURE_TYPE_CALIBRATED_TIMESTAMP_INFO_KHR,
        .timeDomain = VK_TIME_DOMAIN_DEVICE_KHR,
    },
    {
        .sType = VK_STRUCTURE_TYPE_CALIBRATED_TIMESTAMP_INFO_KHR,
        .timeDomain = VK_TIME_DOMAIN_CLOCK_MONOTONIC_KHR,
    },
  };

  uint64_t values[2] = { 0, 0 };
  uint64_t max_dev = 0;
  const VkResult result = get_ts(VK_DISPATCH(VkDevice, device), 2, infos, values, &max_dev);

  if (result == VK_SUCCESS) {
    shim_vk_store_u64(out_device_ticks, values[0]);
    shim_vk_store_u64(out_host_ns, values[1]);
    shim_vk_store_u64(out_max_dev_ns, max_dev);
  }

  return result;
}
