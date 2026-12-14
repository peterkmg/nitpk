// One outstanding submission for the nested output. Only the worker touches these objects.
namespace render;

import os;

import .composition;
import .target;
import src.scene.damage;

namespace vk = vulkan;

// Next action for the output after an acquisition or presentation attempt.
enum FrameResult {
  Queued,
  Retry,
  Recreate,
  Failed,
}

// Swapchain images are borrowed. Their views and synchronization objects are ours.
root struct Presenter {
  scene: Composition = Composition {},
  chain: vk::Swapchain = 0,
  width: u32 = 0,
  height: u32 = 0,
  targets: Target[>..] = [],
  pool: vk::CommandPool = 0,
  cmd: vk::CommandBuffer = 0,
  acquired: vk::Fence = 0,
  rendered: vk::Fence = 0,
  retired: vk::Fence = 0,
  ready: vk::Semaphore = 0,
  submitted: bool = false,
  queued: bool = false,
}

// Allocates the command buffer and synchronization shared across resizes.
//
// **Parameters**
//
// - `device` — Present-capable device.
// - `out` — Empty presenter owned by the caller on success.
//
// **Returns**
//
// `true` when ready to create a swapchain, `false` on allocation failure.
fn open_presenter(device: const Device&, out: Presenter&) -> bool {
  let handle = device.handle;
  let opened = check_result("vkCreateCommandPool", vk::create_command_pool(handle, device.family, out.pool)) &&
    check_result("vkAllocateCommandBuffers", vk::allocate_command_buffer(handle, out.pool, out.cmd)) &&
    check_result("vkCreateFence", vk::create_fence(handle, out.acquired)) &&
    check_result("vkCreateFence", vk::create_fence(handle, out.rendered)) &&
    check_result("vkCreateFence", vk::create_fence(handle, out.retired)) &&
    check_result("vkCreateSemaphore", vk::create_semaphore(handle, out.ready));

  if !opened { close_presenter(device, out); }
  return opened;
}

// Waits for accepted commands independently of presentation and image reuse.
//
// **Parameters**
//
// - `handle` — Logical device.
// - `out` — Presenter with zero or one outstanding submission.
//
// **Returns**
//
// `true` if no GPU reader remains.
// `false` on a fence error.
fn retire_render(handle: vk::Device, out: Presenter&) -> bool {
  if !out.submitted { return true; }
  guard check_result("render fence", vk::wait_fence(handle, out.rendered, vk::WAIT_FOREVER)) else { return false; }
  out.submitted = false;

  if log::enabled(log::Level.Debug) {
    var line = log::begin(log::Level.Debug, "nested");
    log::text(line, "render complete");
    log::kv_u64(line, "frame", out.scene.serial);
    log::kv_i64(line, "at_ns", clock_ns());
    log::finish(line);
  }
  return true;
}

// Retires command resources and then the presentation engine's semaphore wait.
//
// **Parameters**
//
// - `handle` — Logical device.
// - `out` — Presenter with zero or one outstanding frame.
//
// **Returns**
//
// `true` when both uses have ended, `false` on a driver failure.
fn retire_frame(handle: vk::Device, out: Presenter&) -> bool {
  guard retire_render(handle, out) else { return false; }

  if out.queued {
    guard check_result("present fence", vk::wait_fence(handle, out.retired, vk::WAIT_FOREVER)) else { return false; }

    out.queued = false;
    log::debug("nested", "present resources retired");
  }

  return true;
}

// Destroys only the owned views and swapchain after retirement.
//
// **Parameters**
//
// - `handle` — Logical device.
// - `out` — Retired or partially created swapchain.
fn close_swapchain(handle: vk::Device, out: Presenter&) {
  for &target in out.targets {
    scene::reset_history(target.history, 0);
    vk::destroy_image_view(handle, target.view);
  }

  out.targets.clear();

  if out.chain != 0 {
    vk::destroy_swapchain(handle, out.chain);
    out.chain = 0;
    log::debug("nested", "destroyed swapchain");
  }
}

// Drains submitted work while the surface and parent connection are still alive.
//
// **Parameters**
//
// - `device` — Present-capable device.
// - `out` — Presenter at shutdown, including partial setup.
fn close_presenter(device: const Device&, out: Presenter&) {
  let handle = device.handle;
  retire_frame(handle, out);
  close_upload(device, out.scene.upload);
  close_texture(device, out.scene.texture);
  close_pipeline(device, out.scene.pipeline);
  vk::destroy_command_pool(handle, out.pool);
  vk::destroy_semaphore(handle, out.ready);
  vk::destroy_fence(handle, out.acquired);
  vk::destroy_fence(handle, out.rendered);
  vk::destroy_fence(handle, out.retired);
  close_swapchain(handle, out);
}

// Replaces a retired swapchain and wraps each borrowed image in an attachment view.
//
// **Parameters**
//
// - `device` — Owner of the Vulkan surface.
// - `out` — Idle presenter, closed by the caller on failure.
// - `width` — Requested width in pixels.
// - `height` — Requested height in pixels.
//
// **Returns**
//
// `true` for a complete set of views, `false` if setup failed.
fn replace_swapchain(device: const Device&, out: Presenter&, width: u32, height: u32) -> bool {
  guard !out.submitted && !out.queued else { return false; }

  let handle = device.handle;
  var config = vk::SwapchainConfig {};
  guard surface_config(device.physical, device.surface, width, height, config) else { return false; }

  guard configure_pipeline(device, out.scene, config.format) else { return false; }

  var next: vk::Swapchain = 0;
  let result = vk::create_swapchain(handle, device.surface, config, out.chain, next);

  // the old chain is retired even when creation fails
  close_swapchain(handle, out);
  guard check_result("vkCreateSwapchainKHR", result) else { return false; }

  out.chain = next;
  out.width = width;
  out.height = height;

  var count: u32 = 0;
  let counted = vk::image_count(handle, next, count);
  guard check_result("vkGetSwapchainImagesKHR", counted) && count > 0 else { return false; }

  var images: vk::Image[>..] = [];
  images.resize(count as i64, 0);

  let fetched = vk::swapchain_images(handle, next, count, images[0]);
  guard check_result("vkGetSwapchainImagesKHR", fetched) else { return false; }

  for image in images[..count as i64] {
    var target = Target {
      image: image,
      width: config.width,
      height: config.height
    };

    let created = vk::create_color_view(handle, image, config.format, vk::SWIZZLE_IDENTITY, target.view);
    guard check_result("vkCreateImageView", created) else { return false; }

    out.targets.push(target);
  }

  if log::enabled(log::Level.Info) {
    var line = log::begin(log::Level.Info, "nested");
    log::text(line, "opened FIFO swapchain");
    log::kv_u64(line, "family", device.family);
    log::kv_i64(line, "format", config.format);
    log::kv_u64(line, "width", config.width);
    log::kv_u64(line, "height", config.height);
    log::kv_u64(line, "images", count);
    log::finish(line);
  }

  return true;
}

// Classifies an acquire result before any fence wait or image access.
//
// **Parameters**
//
// - `result` — Status from vkAcquireNextImageKHR.
//
// **Returns**
//
// `true` when an image was acquired, `false` for a retry, resize or failure.
fn has_image(result: i32) -> bool {
  result == vk::SUCCESS || result == vk::SUBOPTIMAL
}

// Determines whether the presentation wait was enqueued, including rejected presents.
//
// **Parameters**
//
// - `result` — Single-swapchain vkQueuePresentKHR result.
//
// **Returns**
//
// `true` when the present fence must retire, `false` for unqueued failures.
fn has_present_wait(result: i32) -> bool {
  result == vk::SUCCESS || result == vk::SUBOPTIMAL || result == vk::OUT_OF_DATE || result == vk::SURFACE_LOST
}

// Records the duration of a host call without attributing display time to it.
//
// **Parameters**
//
// - `operation` — Driver operation.
// - `start` — Monotonic time before the call.
// - `result` — Driver return code.
// - `index` — Image index when available.
fn log_call(operation: const u8[:], start: i64, result: i32, index: const u32? = null) {
  guard log::enabled(log::Level.Debug);

  let duration = clock_ns() - start;
  var line = log::begin(log::Level.Debug, "nested");
  log::text(line, operation);
  log::kv_i64(line, "ns", duration);
  log::kv_i64(line, "result", result);
  if index { log::kv_u64(line, "image", index); }

  log::finish(line);
}

// Repairs the acquired image and queues one FIFO presentation.
//
// **Parameters**
//
// - `device` — Present-capable device.
// - `out` — Idle presenter with a current swapchain.
//
// **Returns**
//
// `Queued` for a queued frame, `Retry` if no image was available.
// `Recreate` on a stale swapchain, `Failed` on a terminal error.
fn present_scene(device: const Device&, out: Presenter&) -> FrameResult {
  guard !out.submitted && !out.queued && out.chain != 0 && out.scene.serial < 0xFFFFFFFFFFFFFFFF else {
    return FrameResult.Failed;
  }

  let handle = device.handle;
  var index: u32 = 0;
  let start = clock_ns();
  let acquired = vk::acquire(handle, out.chain, 0, out.acquired, index);

  guard has_image(acquired) else {
    log_call("acquire", start, acquired);
    if acquired == vk::NOT_READY || acquired == vk::TIMEOUT { return FrameResult.Retry; }
    if acquired == vk::OUT_OF_DATE { return FrameResult.Recreate; }

    check_result("vkAcquireNextImageKHR", acquired);
    return FrameResult.Failed;
  }

  log_call("acquire", start, acquired, index);

  // wait only after a successful acquisition, before accessing the preserved contents
  guard check_result("acquire fence", vk::wait_fence(handle, out.acquired, vk::WAIT_FOREVER)) &&
    check_result("vkResetFences", vk::reset_fence(handle, out.acquired)) &&
    check_result("vkResetCommandPool", vk::reset_commands(handle, out.pool)) &&
    check_result("vkBeginCommandBuffer", vk::begin_commands(out.cmd)) else { return FrameResult.Failed; }

  let target .= out.targets[index as i64];
  let coverage = record_scene(out.cmd, out.scene, target);

  guard check_result("vkEndCommandBuffer", vk::end_commands(out.cmd)) &&
    check_result("vkResetFences", vk::reset_fence(handle, out.rendered)) &&
    check_result("vkResetFences", vk::reset_fence(handle, out.retired)) else { return FrameResult.Failed; }

  let submitted = vk::submit(device.queue, out.cmd, out.rendered, out.ready);
  guard check_result("vkQueueSubmit2", submitted) else { return FrameResult.Failed; }

  out.submitted = true;
  out.scene.serial += 1;
  log_submit(out.scene, target.history.revision, index, coverage);
  scene::reset_history(target.history, out.scene.serial);

  let before = clock_ns();
  let result = vk::present(device.queue, out.chain, index, out.ready, out.retired);
  log_call("present", before, result, index);

  out.queued = has_present_wait(result);

  if result == vk::OUT_OF_DATE || result == vk::SUBOPTIMAL { return FrameResult.Recreate; }
  guard check_result("vkQueuePresentKHR", result) else { return FrameResult.Failed; }

  return if acquired == vk::SUBOPTIMAL { FrameResult.Recreate } else { FrameResult.Queued };
}
