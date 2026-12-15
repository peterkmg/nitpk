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
  out_gen: u64 = 0,
  targets: Target[>..] = [],
  pool: vk::CommandPool = 0,
  cmd: vk::CommandBuffer = 0,
  query_pool: vk::QueryPool = 0,
  acquired: vk::Fence = 0,
  rendered: vk::Fence = 0,
  retired: vk::Fence = 0,
  ready: vk::Semaphore = 0,
  submitted: bool = false,
  queued: bool = false,
  trace: FrameTrace = FrameTrace {},
  trace_summary: TraceSummary = TraceSummary {},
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

  if !opened {
    close_presenter(device, out);
    return false;
  }

  if log::frame_trace_enabled() {
    emit_trace_caps(device.timestamps, out.trace_summary.trace_bytes);
    if device.timestamps.valid_bits > 0 && device.timestamps.period_ns > 0.0 {
      let qp_res = vk::create_timestamp_pool(handle, TIMESTAMP_QUERIES, out.query_pool);
      if qp_res != vk::SUCCESS {
        log::warn("render", "failed to create timestamp query pool; continuing without GPU timestamps") {
          it.int("result", qp_res);
        };
        out.query_pool = 0;
      }
    }
  }

  return true;
}

// Waits for accepted commands independently of presentation and image reuse.
//
// **Parameters**
//
// - `device` — Logical device and timestamp capabilities.
// - `out` — Presenter with zero or one outstanding submission.
//
// **Returns**
//
// `true` if no GPU reader remains.
// `false` on a fence error.
fn retire_render(device: const Device&, out: Presenter&) -> bool {
  if !out.submitted { return true; }

  let tracing = log::frame_trace_enabled();
  let wait0 = if tracing { clock_ns() } else { 0 };
  guard check_result("render fence", vk::wait_fence(device.handle, out.rendered, vk::WAIT_FOREVER)) else {
    return false;
  }

  let wait1 = if tracing || log::enabled(log::Level.Debug) { clock_ns() } else { 0 };
  out.submitted = false;

  if tracing {
    out.trace.render_fence_ns = wait1 - wait0;
    out.trace.observed_ns = wait1;
    resolve_gpu_timestamps(device, out.query_pool, out.trace, out.trace_summary);
    out.trace_summary.frames_completed += 1;
    out.trace_summary.replaced_total += out.trace.handoff.replaced;
    emit_frame_trace(out.trace, out.trace_summary.trace_bytes);
    out.trace = FrameTrace {};
  }

  log::debug("nested", "render complete") {
    it.uint("frame", out.scene.serial).int("at_ns", wait1);
  };
  return true;
}

// Retires command resources and then the presentation engine's semaphore wait.
//
// **Parameters**
//
// - `device` — Logical device and timestamp capabilities.
// - `out` — Presenter with zero or one outstanding frame.
//
// **Returns**
//
// `true` when both uses have ended, `false` on a driver failure.
fn retire_frame(device: const Device&, out: Presenter&) -> bool {
  guard retire_render(device, out) else { return false; }

  if out.queued {
    let tracing = log::frame_trace_enabled();
    let t0 = if tracing { clock_ns() } else { 0 };
    guard check_result("present fence", vk::wait_fence(device.handle, out.retired, vk::WAIT_FOREVER)) else {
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
  retire_frame(device, out);

  if log::frame_trace_enabled() {
    if out.trace.active { out.trace_summary.frames_unresolved += 1; }
    emit_trace_summary(out.trace_summary);
    out.trace = FrameTrace {};
  }

  if out.query_pool != 0 {
    vk::destroy_query_pool(handle, out.query_pool);
    out.query_pool = 0;
  }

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
  emit_trace_output(
    OutputTrace {
      out_gen: out.out_gen,
      width: config.width,
      height: config.height,
      images: count,
      format: config.format,
      recreate_ns: dur,
    },
    out.trace_summary.trace_bytes,
  );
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

  let tracing = log::frame_trace_enabled();
  let t0 = if tracing { clock_ns() } else { 0 };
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

  let fetched = vk::swapchain_images(handle, next, count, images);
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

  out.out_gen += 1;

  if tracing { record_swapchain_trace(out, config, count, t0); }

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
    it.int("ns", clock_ns() - start).int("result", result);
    if index { it.uint("image", index); }
  };
}

// Records submission and presentation metadata onto the presenter's pending frame trace.
//
// **Parameters**
//
// - `out` — Presenter that just submitted and queued a frame.
// - `coverage` — Recorded logical clear and draw counts.
// - `timing` — Acquired image index, prior revision, and submit/present durations.
fn record_present_trace(out: Presenter&, coverage: Coverage, timing: PresentTiming) {
  let upload_bytes = if out.scene.upload.buffer == 0 {
    0
  } else {
    (out.scene.texture.width as i64) * out.scene.texture.height * 4
  };
  out.trace.active = true;
  out.trace.out_gen = out.out_gen;
  out.trace.frame = out.scene.serial;
  out.trace.commit = out.scene.current.commit;
  out.trace.image = timing.index;
  out.trace.prev = timing.prev_rev;
  out.trace.slot = out.scene.current.surface.slot;
  out.trace.gen = out.scene.current.surface.gen;
  out.trace.cleared = coverage.cleared;
  out.trace.drawn = coverage.drawn;
  out.trace.upload_bytes = upload_bytes;
  out.trace.submit_call_ns = timing.submit_call_ns;
  out.trace.submit_ns = timing.submit_ns;
  out.trace.present_call_ns = timing.present_call_ns;
  out.trace.present_res = timing.present_res;
  out.trace_summary.frames_submitted += 1;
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
  handle: vk::Device, out: Presenter&, tracing: bool, index: u32&, suboptimal: bool&,
) -> FrameResult {
  if tracing && out.trace.acq_retry_start_ns != 0 {
    out.trace.acq_retry_wait_ns += clock_ns() - out.trace.acq_retry_start_ns;
    out.trace.acq_retry_start_ns = 0;
  }

  let start = if tracing || log::enabled(log::Level.Debug) { clock_ns() } else { 0 };
  let acquired = vk::acquire(handle, out.chain, 0, out.acquired, index);
  let acq_end = if tracing { clock_ns() } else { 0 };
  if tracing { out.trace.acq_call_ns += acq_end - start; }

  if !has_image(acquired) {
    log_call("acquire", start, acquired);
    if acquired == vk::NOT_READY || acquired == vk::TIMEOUT {
      if tracing {
        out.trace.acq_retries += 1;
        out.trace_summary.acquire_retries += 1;
        out.trace.acq_retry_start_ns = acq_end;
      }
      return FrameResult.Retry;
    }
    if acquired == vk::OUT_OF_DATE { return FrameResult.Recreate; }

    check_result("vkAcquireNextImageKHR", acquired);
    return FrameResult.Failed;
  }

  log_call("acquire", start, acquired, index);
  suboptimal = acquired == vk::SUBOPTIMAL;

  // wait only after a successful acquisition, before accessing the preserved contents
  let fence0 = if tracing { clock_ns() } else { 0 };
  guard check_result("acquire fence", vk::wait_fence(handle, out.acquired, vk::WAIT_FOREVER)) &&
    check_result("vkResetFences", vk::reset_fence(handle, out.acquired)) else { return FrameResult.Failed; }
  if tracing { out.trace.acq_fence_ns = clock_ns() - fence0; }

  return FrameResult.Queued;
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
  let tracing = log::frame_trace_enabled();
  var index: u32 = 0;
  var suboptimal = false;
  let acq_res = acquire_swapchain_image(handle, out, tracing, index, suboptimal);
  if acq_res != FrameResult.Queued { return acq_res; }

  let rec0 = if tracing { clock_ns() } else { 0 };
  guard check_result("vkResetCommandPool", vk::reset_commands(handle, out.pool)) &&
    check_result("vkBeginCommandBuffer", vk::begin_commands(out.cmd)) else { return FrameResult.Failed; }

  let target .= out.targets[index as i64];
  let prev_rev = target.history.revision;
  let coverage = record_scene(out.cmd, out.scene, target, out.query_pool);

  guard check_result("vkEndCommandBuffer", vk::end_commands(out.cmd)) &&
    check_result("vkResetFences", vk::reset_fence(handle, out.rendered)) &&
    check_result("vkResetFences", vk::reset_fence(handle, out.retired)) else { return FrameResult.Failed; }
  let sub0 = if tracing { clock_ns() } else { 0 };
  if tracing { out.trace.record_ns = sub0 - rec0; }

  let submitted = vk::submit(device.queue, out.cmd, out.rendered, out.ready);
  guard check_result("vkQueueSubmit2", submitted) else { return FrameResult.Failed; }
  let sub1 = if tracing { clock_ns() } else { 0 };

  out.submitted = true;
  out.scene.serial += 1;
  log_submit(out.scene, prev_rev, index, coverage);
  scene::reset_history(target.history, out.scene.serial);

  let before = if tracing || log::enabled(log::Level.Debug) { clock_ns() } else { 0 };
  let result = vk::present(device.queue, out.chain, index, out.ready, out.retired);
  let pres1 = if tracing { clock_ns() } else { 0 };
  log_call("present", before, result, index);

  if tracing {
    record_present_trace(out, coverage, PresentTiming {
      index: index,
      prev_rev: prev_rev,
      submit_call_ns: sub1 - sub0,
      submit_ns: sub1,
      present_call_ns: pres1 - before,
      present_res: result,
    });
  }

  out.queued = has_present_wait(result);

  if result == vk::OUT_OF_DATE || result == vk::SUBOPTIMAL { return FrameResult.Recreate; }
  guard check_result("vkQueuePresentKHR", result) else { return FrameResult.Failed; }

  return if suboptimal { FrameResult.Recreate } else { FrameResult.Queued };
}
