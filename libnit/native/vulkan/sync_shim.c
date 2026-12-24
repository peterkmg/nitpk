#include "vulkan_shim.h"

int32_t shim_vk_create_fence(uint64_t device, void* out)
{
  const VkFenceCreateInfo info = { .sType = VK_STRUCTURE_TYPE_FENCE_CREATE_INFO };

  VkFence fence;
  const VkResult result = vkCreateFence(VK_DISPATCH(VkDevice, device), &info, nullptr, &fence);

  if (result == VK_SUCCESS) {
    shim_vk_store_u64(out, VK_TOKEN(fence));
  }

  return result;
}

int32_t shim_vk_wait_fence(uint64_t device, uint64_t fence, uint64_t timeout)
{
  const VkFence native = VK_HANDLE(VkFence, fence);
  return vkWaitForFences(VK_DISPATCH(VkDevice, device), 1, &native, VK_TRUE, timeout);
}

int32_t shim_vk_reset_fence(uint64_t device, uint64_t fence)
{
  const VkFence native = VK_HANDLE(VkFence, fence);
  return vkResetFences(VK_DISPATCH(VkDevice, device), 1, &native);
}

int32_t shim_vk_create_semaphore(uint64_t device, void* out)
{
  const VkSemaphoreCreateInfo info = { .sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO };

  VkSemaphore sem;
  const VkResult status = vkCreateSemaphore(VK_DISPATCH(VkDevice, device), &info, nullptr, &sem);

  if (status == VK_SUCCESS) {
    shim_vk_store_u64(out, VK_TOKEN(sem));
  }

  return status;
}

int32_t shim_vk_create_timeline(uint64_t device, uint64_t initial, void* out)
{
  const VkSemaphoreTypeCreateInfo type = {
    .sType = VK_STRUCTURE_TYPE_SEMAPHORE_TYPE_CREATE_INFO,
    .semaphoreType = VK_SEMAPHORE_TYPE_TIMELINE,
    .initialValue = initial,
  };

  const VkSemaphoreCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO,
    .pNext = &type,
  };

  VkSemaphore semaphore;
  const VkResult result
      = vkCreateSemaphore(VK_DISPATCH(VkDevice, device), &info, nullptr, &semaphore);

  if (result == VK_SUCCESS) {
    shim_vk_store_u64(out, VK_TOKEN(semaphore));
  }

  return result;
}

int32_t shim_vk_signal_timeline(uint64_t device, uint64_t semaphore, uint64_t value)
{
  const VkSemaphoreSignalInfo info = {
    .sType = VK_STRUCTURE_TYPE_SEMAPHORE_SIGNAL_INFO,
    .semaphore = VK_HANDLE(VkSemaphore, semaphore),
    .value = value,
  };

  return vkSignalSemaphore(VK_DISPATCH(VkDevice, device), &info);
}

int32_t shim_vk_submit(uint64_t queue, uint64_t cmd, uint64_t fence, uint64_t signal)
{
  const VkCommandBufferSubmitInfo command = {
    .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_SUBMIT_INFO,
    .commandBuffer = VK_DISPATCH(VkCommandBuffer, cmd),
  };

  const VkSemaphoreSubmitInfo completed = {
    .sType = VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO,
    .semaphore = VK_HANDLE(VkSemaphore, signal),
    .stageMask = VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT,
  };

  const VkSubmitInfo2 info = {
    .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO_2,
    .commandBufferInfoCount = 1,
    .pCommandBufferInfos = &command,
    .signalSemaphoreInfoCount = signal ? 1 : 0,
    .pSignalSemaphoreInfos = &completed,
  };

  return vkQueueSubmit2(VK_DISPATCH(VkQueue, queue), 1, &info, VK_HANDLE(VkFence, fence));
}

int32_t shim_vk_submit_wait(
    uint64_t queue, uint64_t semaphore, uint64_t value, uint64_t stage, uint64_t fence)
{
  const VkSemaphoreSubmitInfo wait = {
    .sType = VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO,
    .semaphore = VK_HANDLE(VkSemaphore, semaphore),
    .value = value,
    .stageMask = stage,
  };

  const VkSubmitInfo2 info = {
    .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO_2,
    .waitSemaphoreInfoCount = 1,
    .pWaitSemaphoreInfos = &wait,
  };

  return vkQueueSubmit2(VK_DISPATCH(VkQueue, queue), 1, &info, VK_HANDLE(VkFence, fence));
}

int32_t shim_vk_create_export_semaphore(uint64_t device, void* out)
{
  const VkExportSemaphoreCreateInfo export_info = {
    .sType = VK_STRUCTURE_TYPE_EXPORT_SEMAPHORE_CREATE_INFO,
    .handleTypes = VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT,
  };

  const VkSemaphoreCreateInfo info = {
    .sType = VK_STRUCTURE_TYPE_SEMAPHORE_CREATE_INFO,
    .pNext = &export_info,
  };

  VkSemaphore sem;
  const VkResult status = vkCreateSemaphore(VK_DISPATCH(VkDevice, device), &info, nullptr, &sem);

  if (status == VK_SUCCESS) {
    shim_vk_store_u64(out, VK_TOKEN(sem));
  }

  return status;
}

int32_t shim_vk_get_semaphore_fd(uint64_t device, uint64_t fn_token, uint64_t sem, void* out_fd)
{
  if (fn_token == 0) {
    return VK_ERROR_EXTENSION_NOT_PRESENT;
  }

  const PFN_vkGetSemaphoreFdKHR get_fd = (PFN_vkGetSemaphoreFdKHR)(uintptr_t)fn_token;
  const VkSemaphoreGetFdInfoKHR info = {
    .sType = VK_STRUCTURE_TYPE_SEMAPHORE_GET_FD_INFO_KHR,
    .semaphore = VK_HANDLE(VkSemaphore, sem),
    .handleType = VK_EXTERNAL_SEMAPHORE_HANDLE_TYPE_SYNC_FD_BIT,
  };

  int fd = -1;
  const VkResult result = get_fd(VK_DISPATCH(VkDevice, device), &info, &fd);
  if (result == VK_SUCCESS) {
    shim_vk_store_u32(out_fd, (uint32_t)fd);
  }

  return result;
}

struct shim_vk_submit_desc {
  uint64_t cmd;
  uint64_t fence;
  uint64_t sig1;
  uint64_t sig2;
  uint64_t wait_sem;
  uint64_t wait_stage;
};

static_assert(sizeof(struct shim_vk_submit_desc) == 48);

int32_t shim_vk_submit_ex(uint64_t queue, const void* desc_in)
{
  struct shim_vk_submit_desc d;
  memcpy(&d, desc_in, sizeof(d));

  const VkSemaphoreSubmitInfo wait_info = {
    .sType = VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO,
    .semaphore = VK_HANDLE(VkSemaphore, d.wait_sem),
    .stageMask = d.wait_stage ? d.wait_stage : VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT,
  };

  const VkCommandBufferSubmitInfo command = {
    .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_SUBMIT_INFO,
    .commandBuffer = VK_DISPATCH(VkCommandBuffer, d.cmd),
  };

  VkSemaphoreSubmitInfo sigs[2];
  uint32_t nsig = 0;

  if (d.sig1) {
    sigs[nsig++] = (VkSemaphoreSubmitInfo) {
      .sType = VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO,
      .semaphore = VK_HANDLE(VkSemaphore, d.sig1),
      .stageMask = VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT,
    };
  }

  if (d.sig2) {
    sigs[nsig++] = (VkSemaphoreSubmitInfo) {
      .sType = VK_STRUCTURE_TYPE_SEMAPHORE_SUBMIT_INFO,
      .semaphore = VK_HANDLE(VkSemaphore, d.sig2),
      .stageMask = VK_PIPELINE_STAGE_2_ALL_COMMANDS_BIT,
    };
  }

  const VkSubmitInfo2 info = {
    .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO_2,
    .waitSemaphoreInfoCount = d.wait_sem ? 1 : 0,
    .pWaitSemaphoreInfos = d.wait_sem ? &wait_info : nullptr,
    .commandBufferInfoCount = 1,
    .pCommandBufferInfos = &command,
    .signalSemaphoreInfoCount = nsig,
    .pSignalSemaphoreInfos = nsig ? sigs : nullptr,
  };

  return vkQueueSubmit2(VK_DISPATCH(VkQueue, queue), 1, &info, VK_HANDLE(VkFence, d.fence));
}

static int32_t pipe_submit_cmd_now(uint64_t queue, uint64_t cmd)
{
  if (!queue || !cmd) {
    return VK_ERROR_UNKNOWN;
  }

  const VkCommandBufferSubmitInfo command = {
    .sType = VK_STRUCTURE_TYPE_COMMAND_BUFFER_SUBMIT_INFO,
    .commandBuffer = VK_DISPATCH(VkCommandBuffer, cmd),
  };

  const VkSubmitInfo2 info = {
    .sType = VK_STRUCTURE_TYPE_SUBMIT_INFO_2,
    .commandBufferInfoCount = 1,
    .pCommandBufferInfos = &command,
  };

  return vkQueueSubmit2(VK_DISPATCH(VkQueue, queue), 1, &info, VK_NULL_HANDLE);
}

static int32_t pipe_queue_wait_idle_now(uint64_t queue)
{
  if (!queue) {
    return VK_ERROR_UNKNOWN;
  }

  return vkQueueWaitIdle(VK_DISPATCH(VkQueue, queue));
}

uint64_t shim_vk_pipe_submit_fn(void)
{
  return (uint64_t)(uintptr_t)&pipe_submit_cmd_now;
}

uint64_t shim_vk_pipe_wait_fn(void)
{
  return (uint64_t)(uintptr_t)&pipe_queue_wait_idle_now;
}
