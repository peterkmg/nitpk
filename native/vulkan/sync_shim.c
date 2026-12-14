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

int32_t shim_vk_submit_wait(uint64_t queue, uint64_t semaphore, uint64_t value, uint64_t stage,
                            uint64_t fence)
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
