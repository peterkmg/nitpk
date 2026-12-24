// Vulkan fence, semaphore, timeline, and queue submission bindings.
namespace vulkan;

// Extended queue submission descriptor supporting up to two signal semaphores and one wait semaphore.
struct SubmitDesc {
  cmd: CommandBuffer = 0,
  fence: Fence = 0,
  sig1: Semaphore = 0,
  sig2: Semaphore = 0,
  wait_sem: Semaphore = 0,
  wait_stage: u64 = 0,
}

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
  queue: Queue,
  sem: Semaphore,
  value: u64,
  stage: u64,
  fence: Fence,
) -> i32 = "shim_vk_submit_wait";

extern fn create_export_semaphore(device: Device, out: Semaphore&) -> i32 = "shim_vk_create_export_semaphore";

extern fn get_semaphore_fd(
  device: Device,
  fn_token: u64,
  sem: Semaphore,
  out_fd: i32&,
) -> i32 = "shim_vk_get_semaphore_fd";

extern fn submit_ex(queue: Queue, desc: const SubmitDesc&) -> i32 = "shim_vk_submit_ex";

extern fn queue_wait_idle(queue: Queue) -> i32 = "vkQueueWaitIdle";

extern fn pipe_submit_fn() -> u64 = "shim_vk_pipe_submit_fn";

extern fn pipe_wait_fn() -> u64 = "shim_vk_pipe_wait_fn";
