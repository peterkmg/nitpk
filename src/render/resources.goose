// Device requests and common renderer lifetime.
namespace render;

import os;

import .submit;
import .target_set;
import native.linux;
import native.vulkan;
import src.core.state;
import src.scene.latch;

namespace vk = vulkan;

// Allocates command pools, command buffers, and synchronization primitives for output.
fn open_frame_pools(device: const Device&, out: Renderer&) -> bool {
  let handle = device.handle;
  guard check_result("vkCreateFence", vk::create_fence(handle, out.rendered)) &&
    check_result("vkCreateResettablePool", vk::create_resettable_pool(handle, device.family, out.gfx_pool)) &&
    check_result("allocate graphics command", vk::allocate_command_buffer(handle, out.gfx_pool, out.gfx_cmd)) else {
      return false;
  }

  if device.dma != 0 {
    guard check_result("vkCreateSemaphore", vk::create_semaphore(handle, out.dma_done_sem)) &&
      check_result("vkCreateResettablePool", vk::create_resettable_pool(handle, device.transfer, out.dma_pool)) &&
      check_result("vkCreateResettablePool", vk::create_resettable_pool(handle, device.transfer, out.replay_pool)) &&
      check_result("allocate transfer command", vk::allocate_command_buffer(handle, out.dma_pool, out.dma_cmd)) else {
        return false;
    }
  }

  if device.sync_fd_supported {
    if vk::create_export_semaphore(handle, out.ep_sem) != vk::SUCCESS {
      out.ep_sem = 0;
      log::warn("render", "semaphore export unavailable, polling the render fence");
    }
  }
  return true;
}

// Opens a Vulkan device for a render loop with optional dedicated DMA queue and SYNC_FD support.
//
// **Parameters**
//
// - `device` — Empty device owner populated on success.
// - `enable_dma` — Request a dedicated transfer-only DMA queue when supported by the GPU.
// - `display` — Optional parent connection.
// - `surface` — Optional window for presentation support.
//
// **Returns**
//
// `true` when the device is opened and ready.
// `false` on unsupported hardware or initialization failure.
fn open_render_device(device: Device&, enable_dma: bool = true, display: u64 = 0, surface: u64 = 0) -> bool {
  let req = DeviceRequests {
    timeline: false,
    calibrate: true,
    enable_dma: enable_dma,
    enable_sync_fd: true,
  };
  return open_device_with(device, display, surface, req);
}

// Opens frame resources shared by all target generations of the same format.
//
// **Parameters**
//
// - `device` — Backend device.
// - `out` — Empty renderer.
// - `state` — Protocol state for rolling back partial setup.
// - `format` — Attachment format.
//
// **Returns**
//
// True on success, false after rolling back incomplete setup.
fn open_renderer(device: const Device&, out: Renderer&, state: core::State&, format: i32) -> bool {
  guard !out.active else { return false; }
  out.out_gen = 0;
  defer if !out.active { close_renderer(device, out, -1, state); }

  out.format = format;
  guard open_pipeline(device, out.pipeline, format) && open_frame_pools(device, out) else { return false; }

  if log::frame_trace_enabled() {
    emit_trace_caps(device.timestamps, out.trace_summary.trace_bytes);
    if device.host_query_reset && device.timestamps.valid_bits > 0 && device.timestamps.period_ns > 0.0 {
      if vk::create_timestamp_pool(device.handle, TIMESTAMP_QUERIES, out.query_pool) != vk::SUCCESS {
        out.query_pool = 0;
      } else {
        vk::reset_host(device.handle, out.query_pool, 0, TIMESTAMP_QUERIES);
        out.query_dirty = false;
      }
    }
  }

  out.active = true;
  out.ready = true;
  return true;
}

// Retires any in-flight GPU work, materializes surviving direct images, frees Vulkan resources,
// and resets `out` to an empty state safe for repeated close or reopen.
//
// **Parameters**
//
// - `device` — Logical Vulkan device.
// - `out` — Shared output to tear down.
// - `epfd` — Epoll instance monitoring `out.sync_fd`, or `-1`.
// - `state` — Core compositor state owning direct slot descriptors and image pins.
fn close_renderer(device: const Device&, out: Renderer&, epfd: i32, state: core::State&) {
  if out.sync_fd >= 0 {
    if epfd >= 0 { let _ = linux::epoll_ctl(epfd, linux::EPOLL_CTL_DEL, out.sync_fd, 0, 0); }
    linux::close_fd(out.sync_fd);
    out.sync_fd = -1;
  }

  if out.submitted && device.handle != 0 && out.rendered != 0 {
    let _ = vk::wait_fence(device.handle, out.rendered, vk::WAIT_FOREVER);
    out.submitted = false;
    if log::frame_trace_enabled() && out.trace.active {
      out.trace.observed_ns = clock_ns();
      resolve_gpu_timestamps(device, out.query_pool, out.trace, out.trace_summary);
      out.trace_summary.frames_completed += 1;
      out.trace_summary.replaced_total += out.trace.handoff.replaced;
      emit_frame_trace(out.trace, out.trace_summary.trace_bytes);
      out.trace = FrameTrace {};
    }
  }

  if out.active_slot >= 0 && out.active_slot < core::DIRECT_SLOT_COUNT {
    state.direct_slots.slots[out.active_slot].in_flight = false;
    out.active_slot = -1;
  }
  if core::is_set(out.pin) {
    let _ = core::release_shm_image(state, out.pin);
    out.pin = core::Handle {};
  }

  // detach or materialize surviving direct images before unmapping staging allocations
  core::detach_direct_shm_images(state);
  for i in core::DIRECT_SLOT_COUNT { state.direct_slots.slots[i] = core::DirectSlot {}; }
  state.direct_slots.enabled = false;

  let handle = device.handle;
  if handle != 0 {
    if out.active && log::frame_trace_enabled() {
      if out.trace.active { out.trace_summary.frames_unresolved += 1; }
      emit_trace_summary(out.trace_summary);
    }

    if out.active {
      log::info("render", "command cache") {
        it.uint("replays", out.replays)
        .uint("copies", out.copies)
        .uint("restores", out.restores)
        .uint("vram_copies", out.vram_copies);
      };
    }

    if out.query_pool != 0 { vk::destroy_query_pool(handle, out.query_pool); }
    for i in core::DIRECT_SLOT_COUNT { close_direct_staging(device, out.direct[i]); }
    close_direct_staging(device, out.fallback);
    close_texture(device, out.texture);
    release_targets(device, out);
    close_pipeline(device, out.pipeline);
    vk::destroy_command_pool(handle, out.replay_pool);
    vk::destroy_command_pool(handle, out.dma_pool);
    vk::destroy_command_pool(handle, out.gfx_pool);
    vk::destroy_semaphore(handle, out.ep_sem);
    vk::destroy_semaphore(handle, out.dma_done_sem);
    vk::destroy_fence(handle, out.rendered);
  }

  reset_renderer(out);
}

// Clears all handles, caches, and counters on a closed `Renderer` so repeated close or reopen is safe.
fn reset_renderer(out: Renderer&) {
  out.active = false;
  out.format = 0;
  out.signal = 0;
  out.redraw = false;
  out.gfx_pool = 0;
  out.gfx_cmd = 0;
  out.dma_pool = 0;
  out.dma_cmd = 0;
  out.replay_pool = 0;
  out.query_pool = 0;
  out.rendered = 0;
  out.dma_done_sem = 0;
  out.ep_sem = 0;
  out.ep_sem_dirty = false;
  out.sync_fd = -1;
  out.active_slot = -1;
  out.pin = core::Handle {};
  out.last = scene::Snapshot {};
  out.tex_surface = core::Handle {};
  out.tex_image = core::Handle {};
  out.tex_commit = 0;
  out.tex_epoch = 0;
  out.saved = 0;
  out.saved_surface = core::Handle {};
  out.saved_image = core::Handle {};
  out.saved_commit = 0;
  out.saved_epoch = 0;
  out.saved_width = 0;
  out.saved_height = 0;
  out.epoch = 0;
  out.serial = 0;
  out.out_gen = 1;
  out.ready = true;
  out.fallback_used = false;
  out.submitted = false;
  out.fence_dirty = false;
  out.query_dirty = true;
  out.dma_cmd_dirty = false;
  out.gfx_cmd_dirty = false;
  out.replays = 0;
  out.copies = 0;
  out.restores = 0;
  out.vram_copies = 0;
  out.trace = FrameTrace {};
  out.trace_summary = TraceSummary {};
}
