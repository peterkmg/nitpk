// Device requests and common renderer lifetime.
namespace render;

import os;

import .submit;
import .target_set;
import native.vulkan;
import src.ds.handle;
import src.platform.os;
import src.scene.latch;
import src.wayland.state;

namespace vk = vulkan;

// Allocates command pools, command buffers, and synchronization primitives for output.
fn open_frame_pools(device: const Device&, out: Renderer&) -> bool {
  let handle = device.handle;

  guard check_result("vkCreateFence", vk::create_fence(handle, out.rendered)) else { return false; }
  guard check_result("vkCreateResettablePool", vk::create_resettable_pool(handle, device.family, out.gfx_pool)) else {
    return false;
  }
  guard check_result("allocate graphics command", vk::allocate_command_buffer(handle, out.gfx_pool, out.gfx_cmd)) else {
    return false;
  }

  let gfx_rp_res = vk::create_resettable_pool(handle, device.family, out.gfx_replay_pool);
  guard check_result("vkCreateResettablePool", gfx_rp_res) else { return false; }

  if device.dma != 0 {
    guard check_result("vkCreateSemaphore", vk::create_semaphore(handle, out.dma_done_sem)) else { return false; }

    let dma_pool_res = vk::create_resettable_pool(handle, device.transfer, out.dma_pool);
    guard check_result("vkCreateResettablePool", dma_pool_res) else { return false; }

    let replay_pool_res = vk::create_resettable_pool(handle, device.transfer, out.replay_pool);
    guard check_result("vkCreateResettablePool", replay_pool_res) else { return false; }

    let pipe_pool_res = vk::create_resettable_pool(handle, device.transfer, out.pipe_pool);
    guard check_result("vkCreateResettablePool", pipe_pool_res) else { return false; }

    let dma_cmd_res = vk::allocate_command_buffer(handle, out.dma_pool, out.dma_cmd);
    guard check_result("allocate transfer command", dma_cmd_res) else { return false; }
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
fn open_render_device(
  device: Device&,
  enable_dma: bool = true,
  display: u64 = 0,
  surface: u64 = 0,
  calibrate: bool = true,
) -> bool {
  let req = DeviceRequests {
    timeline: false,
    calibrate: calibrate,
    enable_dma: enable_dma,
    enable_sync_fd: true,
  };

  return device.open_device_with(display, surface, req);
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
fn open_renderer(device: const Device&, out: Renderer&, state: wayland::State&, format: i32) -> bool {
  guard !out.active else { return false; }

  out.out_gen = 0;
  defer if !out.active {
    device.close_renderer(out, -1, state);
  }

  out.format = format;
  guard device.open_pipeline(out.pipeline, format) && device.open_frame_pools(out) else { return false; }

  if log::frame_trace_enabled() {
    device.timestamps.emit_trace_caps(out.trace_summary.trace_bytes);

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

// Detaches and closes `out.sync_fd` if armed, returning whether a descriptor was closed.
inline fn close_sync_fd(out: Renderer&, epfd: i32) -> bool {
  if out.sync_fd < 0 { return false; }
  if epfd >= 0 { let _ = platform::poll_del(epfd, out.sync_fd); }
  platform::close_fd(out.sync_fd);
  out.sync_fd = -1;
  return true;
}

// Resolves GPU timestamps, updates summary counters, emits the completed frame trace, and resets it.
fn finish_retired_trace(device: const Device&, out: Renderer&, observed_ns: i64) {
  out.trace.observed_ns = observed_ns;
  device.resolve_gpu_timestamps(out.query_pool, out.trace, out.trace_summary);
  out.trace_summary.frames_completed += 1;
  out.trace_summary.replaced_total += out.trace.handoff.replaced;
  out.trace.emit_frame_trace(out.trace_summary.trace_bytes);
  out.trace = FrameTrace {};
}

// Destroys all Vulkan handles owned by `out` after GPU work is confirmed retired or device is lost.
fn destroy_renderer_vulkan(device: const Device&, out: Renderer&) {
  let handle = device.handle;
  if out.query_pool != 0 { vk::destroy_query_pool(handle, out.query_pool); }
  for i in wayland::DIRECT_SLOT_COUNT { device.close_direct_staging(out.direct[i]); }
  device.close_direct_staging(out.fallback);
  device.close_effects(out.effects);
  device.close_layers(out);
  device.close_texture(out.texture);
  device.clear_spares(out.spares);
  device.release_targets(out);
  device.close_pipeline(out.pipeline);

  vk::destroy_command_pool(handle, out.pipe_pool);
  vk::destroy_command_pool(handle, out.replay_pool);
  vk::destroy_command_pool(handle, out.dma_pool);
  vk::destroy_command_pool(handle, out.gfx_replay_pool);
  vk::destroy_command_pool(handle, out.gfx_pool);
  vk::destroy_semaphore(handle, out.ep_sem);
  vk::destroy_semaphore(handle, out.dma_done_sem);
  vk::destroy_fence(handle, out.rendered);
}

// Retires any in-flight GPU work using `WaitFence`/`WaitIdle` and frees Vulkan resources only when
// retirement is confirmed or the device is lost. Preserves ownership and returns `false` otherwise.
fn close_renderer_with<WaitFence, WaitIdle>(
  device: const Device&,
  out: Renderer&,
  epfd: i32,
  state: wayland::State&,
) -> bool {
  let _ = out.close_sync_fd(epfd);
  let _ = device.disarm_pipe_upload_with(out, state, WaitIdle);

  var gfx_retired = !out.submitted;
  if out.submitted && device.handle != 0 && out.rendered != 0 {
    let st = WaitFence(device.handle, out.rendered, vk::WAIT_FOREVER);
    if st == vk::SUCCESS || st == vk::ERROR_DEVICE_LOST {
      if st == vk::ERROR_DEVICE_LOST {
        let _ = check_result("close fence wait", st);
        out.device_lost = true;
      }
      out.submitted = false;
      gfx_retired = true;
      state.release_pins(out.painted(), false);
      if log::frame_trace_enabled() && out.trace.active {
        device.finish_retired_trace(out, clock_ns());
      }
    } else {
      let _ = check_result("close fence wait", st);
    }
  }

  let dma_retired = !state.direct_slots.pipe.active && !out.dma_unretired;
  if !(gfx_retired && dma_retired) && !out.device_lost {
    state.direct_slots.enabled = false;
    state.direct_slots.pipe.enabled = false;
    state.direct_slots.pipe.drain_failed = true;
    log::error("render", "gpu retirement unconfirmed during teardown; preserving renderer handles");
    return false;
  }

  state.detach_direct_shm_images();
  for i in wayland::DIRECT_SLOT_COUNT { state.direct_slots.slots[i] = wayland::DirectSlot {}; }
  state.direct_slots.enabled = false;
  state.direct_slots.pipe = wayland::PipeUpload {};

  if device.handle != 0 {
    if out.active && log::frame_trace_enabled() {
      if out.trace.active { out.trace_summary.frames_unresolved += 1; }
      out.trace_summary.emit_trace_summary();
    }

    if out.active {
      log::info("render", "command cache") {
        it.uint("replays", out.replays)
          .uint("copies", out.copies)
          .uint("restores", out.restores)
          .uint("vram_copies", out.vram_copies);
      };
    }

    if state.dma_device != 0 { device.close_imports(out, state); }
    device.destroy_renderer_vulkan(out);
  }

  out.reset_renderer();
  return true;
}

// Retires in-flight GPU work and frees Vulkan resources, returning whether teardown confirmed retirement.
//
// **Parameters**
//
// - `device` — Logical Vulkan device.
// - `out` — Shared output to tear down.
// - `epfd` — Epoll instance monitoring `out.sync_fd`, or `-1`.
// - `state` — Core compositor state owning direct slot descriptors and image pins.
//
// **Returns**
//
// `true` when all GPU work retired (or device was lost) and child resources were destroyed,
// `false` when retirement could not be confirmed and handle ownership was preserved.
fn close_renderer_checked(device: const Device&, out: Renderer&, epfd: i32, state: wayland::State&) -> bool {
  return device.close_renderer_with(out, epfd, state, vk::wait_fence, vk::queue_wait_idle);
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
fn close_renderer(device: const Device&, out: Renderer&, epfd: i32, state: wayland::State&) {
  let _ = device.close_renderer_checked(out, epfd, state);
}

// Clears all handles, caches, and counters on a closed `Renderer` so repeated close or reopen is safe.
fn reset_renderer(out: Renderer&) {
  out.active = false;
  out.format = 0;
  out.signal = 0;
  out.redraw = false;
  out.gfx_pool = 0;
  out.gfx_cmd = 0;
  out.gfx_replay_pool = 0;
  out.dma_pool = 0;
  out.dma_cmd = 0;
  out.replay_pool = 0;
  out.pipe_pool = 0;
  out.pipe_cmds = default<vk::CommandBuffer[16]>();
  out.pipe_recorded = default<bool[2]>();
  out.pipe_w = 0;
  out.pipe_h = 0;
  out.pipe_format = wayland::ShmFormat.Argb8888;
  out.query_pool = 0;
  out.rendered = 0;
  out.dma_done_sem = 0;
  out.ep_sem = 0;
  out.ep_sem_dirty = false;
  out.sync_fd = -1;
  out.revision = 0;
  out.scale120 = scene::SCALE_DENOM;
  out.upload_bytes = 0;
  out.snapshots_a.clear();
  out.snapshots_b.clear();
  out.painted_b = false;
  out.quads.clear();
  out.styles.clear();
  out.last = scene::Snapshot {};
  out.tex_surface = ds::Handle {};
  out.tex_image = ds::Handle {};
  out.tex_commit = 0;
  out.tex_epoch = 0;
  out.saved = 0;
  out.saved_surface = ds::Handle {};
  out.saved_image = ds::Handle {};
  out.saved_commit = 0;
  out.saved_epoch = 0;
  out.saved_width = 0;
  out.saved_height = 0;
  out.epoch = 1;
  out.serial = 0;
  out.out_gen = 1;
  out.ready = true;
  out.fallback_used = false;
  out.submitted = false;
  out.pipe_drain_failed = false;
  out.dma_unretired = false;
  out.device_lost = false;
  out.fence_dirty = false;
  out.query_dirty = true;
  out.dma_cmd_dirty = false;
  out.gfx_cmd_dirty = false;
  out.replays = 0;
  out.pipe_hits = 0;
  out.copies = 0;
  out.restores = 0;
  out.vram_copies = 0;
  out.trace = FrameTrace {};
  out.trace_summary = TraceSummary {};
}
