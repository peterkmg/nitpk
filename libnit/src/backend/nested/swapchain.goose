// One outstanding submission for the nested output. Only the worker touches these objects.
namespace nested;

import os;

import native.vulkan;
import src.render.device;

namespace vk = vulkan;

// Next action for the output after an acquisition or presentation attempt.
enum FrameResult {
  Queued,
  Retry,
  Recreate,
  Failed,
}

// A view belongs to the worker for the lifetime of the swapchain.
struct Attachment {
  image: vk::Image,
  view: vk::ImageView = 0,
  layout: i32 = vk::LAYOUT_PRESENT,
  width: u32,
  height: u32,
}

// Swapchain images are borrowed. Their views and synchronization objects are ours.
root struct Presenter {
  format: i32 = 0,
  chain: vk::Swapchain = 0,
  width: u32 = 0,
  height: u32 = 0,
  out_gen: u64 = 0,
  serial: u64 = 0,
  targets: Attachment[>..] = [],
  acquired: vk::Fence = 0,
  retired: vk::Fence = 0,
  ready: vk::Semaphore = 0,
  queued: bool = false,
  trace: render::AcquisitionTrace = render::AcquisitionTrace {},
}

// Allocates the acquisition and presentation synchronization shared across resizes.
//
// **Parameters**
//
// - `device` — Present-capable device.
// - `out` — Empty presenter owned by the caller on success.
//
// **Returns**
//
// `true` when ready to create a swapchain, `false` on allocation failure.
fn open_presenter(device: const render::Device&, out: Presenter&) -> bool {
  let handle = device.handle;
  var opened = false;
  defer if !opened { device.close_presenter(out); }

  guard render::check_result("vkCreateFence", vk::create_fence(handle, out.acquired)) else { return false; }
  guard render::check_result("vkCreateFence", vk::create_fence(handle, out.retired)) else { return false; }
  guard render::check_result("vkCreateSemaphore", vk::create_semaphore(handle, out.ready)) else { return false; }

  opened = true;
  return true;
}

// Waits for the presentation engine to retire its semaphore wait.
//
// **Parameters**
//
// - `device` — Logical device and timestamp capabilities.
// - `out` — Presenter with zero or one outstanding frame.
//
// **Returns**
//
// `true` when the presentation wait has retired, `false` on a driver failure.
fn retire_presentation(device: const render::Device&, out: Presenter&) -> bool {

  if out.queued {
    let tracing = log::frame_trace_enabled();
    let t0 = if tracing { clock_ns() } else { 0 };

    guard render::check_result("present fence", vk::wait_fence(device.handle, out.retired, vk::WAIT_FOREVER)) else {
      return false;
    }

    if tracing { out.trace.retire_prev_ns += clock_ns() - t0; }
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
fn close_presenter(device: const render::Device&, out: Presenter&) {
  let handle = device.handle;
  device.retire_presentation(out);

  vk::destroy_semaphore(handle, out.ready);
  vk::destroy_fence(handle, out.acquired);
  vk::destroy_fence(handle, out.retired);

  close_swapchain(handle, out);
}

// Records swapchain creation timing and emits the trace output record when tracing is active.
//
// **Parameters**
//
// - `out` — Presenter whose output generation was just incremented.
// - `config` — Newly applied swapchain extent and format.
// - `count` — Number of borrowed swapchain images.
// - `start_ns` — Monotonic timestamp captured at the start of `replace_swapchain`.
fn record_swapchain_trace(out: Presenter&, config: const vk::SwapchainConfig&, count: u32, start_ns: i64) {
  let dur = clock_ns() - start_ns;
  out.trace.recreate_ns += dur;

  var ignored: u64 = 0;

  render::emit_trace_output(
    render::OutputTrace {
      out_gen: out.out_gen,
      width: config.width,
      height: config.height,
      images: count,
      format: config.format,
      recreate_ns: dur,
    }, ignored);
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
fn replace_swapchain(device: const render::Device&, out: Presenter&, width: u32, height: u32) -> bool {
  guard !out.queued else { return false; }

  let tracing = log::frame_trace_enabled();
  let t0 = if tracing { clock_ns() } else { 0 };

  let handle = device.handle;
  var config = vk::SwapchainConfig {};
  guard render::surface_config(device.physical, device.surface, width, height, config) else { return false; }

  out.format = config.format;

  var next: vk::Swapchain = 0;
  let result = vk::create_swapchain(handle, device.surface, config, out.chain, next);

  // the old chain is retired even when creation fails
  close_swapchain(handle, out);
  guard render::check_result("vkCreateSwapchainKHR", result) else { return false; }

  out.chain = next;
  out.width = width;
  out.height = height;

  var count: u32 = 0;
  let counted = vk::image_count(handle, next, count);
  guard render::check_result("vkGetSwapchainImagesKHR", counted) && count > 0 else { return false; }

  var images: vk::Image[>..] = [];

  let fetched = vk::swapchain_images(handle, next, count, images);
  guard render::check_result("vkGetSwapchainImagesKHR", fetched) else { return false; }

  for image in images[..count as i64] {
    var target = Attachment { image: image, width: config.width, height: config.height };

    let created = vk::create_color_view(handle, image, config.format, vk::SWIZZLE_IDENTITY, target.view);
    guard render::check_result("vkCreateImageView", created) else { return false; }

    out.targets.push(target);
  }

  out.out_gen += 1;

  if tracing {
    out.record_swapchain_trace(config, count, t0);
  }

  log::info("nested", "opened FIFO swapchain") {
    it.uint("family", device.family)
      .int("format", config.format)
      .uint("width", config.width)
      .uint("height", config.height)
      .uint("images", count);
  };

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
  log::debug("nested", operation) {
    it.int("ns", clock_ns() - start)
      .int("result", result);

    if index {
      it.uint("image", index);
    }
  };
}

// Acquires the next swapchain image without blocking, updates retry trace counters, and
// waits for the acquisition fence when an image is returned.
//
// **Parameters**
//
// - `handle` — Logical device.
// - `out` — Presenter owning the swapchain and acquisition fence.
// - `tracing` — Whether frame stage tracing is active.
// - `index` — Receives the acquired image index on success.
// - `suboptimal` — Set to `true` when acquisition returned `VK_SUBOPTIMAL_KHR`.
//
// **Returns**
//
// `Queued` when an image is ready to record, or `Retry`/`Recreate`/`Failed`.
fn acquire_swapchain_image(
  handle: vk::Device,
  out: Presenter&,
  tracing: bool,
  index: u32&,
  suboptimal: bool&,
) -> FrameResult {
  if tracing && out.trace.acq_retry_start_ns != 0 {
    out.trace.acq_retry_wait_ns += clock_ns() - out.trace.acq_retry_start_ns;
    out.trace.acq_retry_start_ns = 0;
  }

  let start = if tracing || log::enabled(log::Level.Debug) { clock_ns() } else { 0 };
  let acquired = vk::acquire(handle, out.chain, 0, out.acquired, index);
  let acq_end = if tracing { clock_ns() } else { 0 };

  if tracing {
    out.trace.acq_call_ns += acq_end - start;
  }

  if !has_image(acquired) {
    log_call("acquire", start, acquired);

    if acquired == vk::NOT_READY || acquired == vk::TIMEOUT {
      if tracing {
        out.trace.acq_retries += 1;
        out.trace.acq_retry_start_ns = acq_end;
      }

      return FrameResult.Retry;
    }

    if acquired == vk::OUT_OF_DATE { return FrameResult.Recreate; }
    render::log_result("vkAcquireNextImageKHR", acquired);

    return FrameResult.Failed;
  }

  log_call("acquire", start, acquired, index);
  suboptimal = acquired == vk::SUBOPTIMAL;

  // wait only after a successful acquisition, before accessing the preserved contents
  let fence0 = if tracing { clock_ns() } else { 0 };

  guard render::check_result("acquire fence", vk::wait_fence(handle, out.acquired, vk::WAIT_FOREVER)) else {
    return FrameResult.Failed;
  }

  guard render::check_result("vkResetFences", vk::reset_fence(handle, out.acquired)) else {
    return FrameResult.Failed;
  }

  if tracing {
    out.trace.acq_fence_ns = clock_ns() - fence0;
  }

  return FrameResult.Queued;
}

// Enqueues the image after the renderer has signaled its submission on the control socket.
//
// **Parameters**
//
// - `device` — Device with the externally serialized graphics queue.
// - `out` — Owner of the acquired image and presentation fence.
// - `index` — Acquired swapchain index.
// - `suboptimal` — Whether acquisition requested a later replacement.
//
// **Returns**
//
// Queued on success, Recreate for an obsolete swapchain or Failed on driver error.
fn present(device: const render::Device&, out: Presenter&, index: u32, suboptimal: bool) -> FrameResult {
  guard !out.queued && out.chain != 0 && index < out.targets.len as u32 else {
    return FrameResult.Failed;
  }

  guard render::check_result("vkResetFences", vk::reset_fence(device.handle, out.retired)) else {
    return FrameResult.Failed;
  }

  let tracing = log::frame_trace_enabled();
  let before = if tracing || log::enabled(log::Level.Debug) { clock_ns() } else { 0 };
  let result = vk::present(device.queue, out.chain, index, out.ready, out.retired);
  let pres1 = if tracing { clock_ns() } else { 0 };

  log_call("present", before, result, index);
  out.serial += 1;

  if tracing {
    log::info("nested", "trace_present") {
      it.uint("out_gen", out.out_gen).uint("frame", out.serial).uint("image", index)
        .int("present_call_ns", pres1 - before).int("present_res", result);
    };
  }

  out.queued = has_present_wait(result);

  if result == vk::OUT_OF_DATE || result == vk::SUBOPTIMAL { return FrameResult.Recreate; }
  guard render::check_result("vkQueuePresentKHR", result) else { return FrameResult.Failed; }

  return if suboptimal { FrameResult.Recreate } else { FrameResult.Queued };
}
