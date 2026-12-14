// Vulkan fence, semaphore, timeline, and queue submission bindings.
namespace vulkan;

extern fn destroy_fence(device: Device, fence: Fence, allocator: u64 = 0) = "vkDestroyFence";

extern fn destroy_semaphore(device: Device, sem: Semaphore, allocator: u64 = 0) = "vkDestroySemaphore";

extern fn create_fence(device: Device, fence: Fence&) -> i32 = "shim_vk_create_fence";

extern fn wait_fence(device: Device, fence: Fence, timeout: u64) -> i32 = "shim_vk_wait_fence";

extern fn reset_fence(device: Device, fence: Fence) -> i32 = "shim_vk_reset_fence";

extern fn create_semaphore(device: Device, out: Semaphore&) -> i32 = "shim_vk_create_semaphore";

extern fn create_timeline(device: Device, initial: u64, out: Semaphore&) -> i32 = "shim_vk_create_timeline";

extern fn signal_timeline(device: Device, sem: Semaphore, value: u64) -> i32 = "shim_vk_signal_timeline";

extern fn submit(queue: Queue, cmd: CommandBuffer, fence: Fence, signal: Semaphore) -> i32 = "shim_vk_submit";

extern fn submit_wait(
  queue: Queue, sem: Semaphore, value: u64, stage: u64, fence: Fence,
) -> i32 = "shim_vk_submit_wait";
