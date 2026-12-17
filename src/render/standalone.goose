// Single-thread event-driven standalone Vulkan output with SYNC_FD epoll retirement.
namespace render;

import os;

import .standalone_record;
import .standalone_submit;
import native.linux;
import native.vulkan;
import src.core.dispatch;
import src.core.state;
import src.geom.geom;
import src.log.log;
import src.runtime.event_loop;
import src.scene.damage;
import src.scene.latch;
import src.wire.server;

namespace vk = vulkan;

// Owns standalone rotating targets, direct WC staging slots, pre-recorded pools, and SYNC_FD.
root struct StandaloneOutput {
  active: bool = false,
  pipeline: QuadPipeline = QuadPipeline {},
  texture: Texture = Texture {},
  targets: Target[3] = [Target {}; 3],
  target_init: bool[3] = [false; 3],
  direct: DirectStaging[2] = [DirectStaging {}; 2],
  fallback: DirectStaging = DirectStaging {},
  gfx_pool: vk::CommandPool = 0,
  gfx_cmds: vk::CommandBuffer[3] = [0; 3],
  dma_pool: vk::CommandPool = 0,
  dma_cmds: vk::CommandBuffer[3] = [0; 3],
  replay_pool: vk::CommandPool = 0,
  replay_cmds: vk::CommandBuffer[6] = [0; 6],
  replay_valid: bool[6] = [false; 6],
  tex_dma_cmds: vk::CommandBuffer[2] = [0; 2],
  tex_dma_valid: bool[2] = [false; 2],
  gfx_replay_pool: vk::CommandPool = 0,
  gfx_replay_cmds: vk::CommandBuffer[3] = [0; 3],
  gfx_replay_valid: bool[3] = [false; 3],
  gfx_replay_cov: Coverage[3] = [Coverage {}; 3],
  query_pool: vk::QueryPool = 0,
  rendered: vk::Fence = 0,
  dma_done_sem: vk::Semaphore = 0,
  ep_sem: vk::Semaphore = 0,
  sync_fd: i32 = -1,
  active_slot: i32 = -1,
  pin: core::Handle = core::Handle {},
  last: scene::Snapshot = scene::Snapshot {},
  saved: vk::Image = 0,
  saved_commit: u64 = 0,
  saved_epoch: u64 = 0,
  epoch: u64 = 0,
  serial: u64 = 0,
  out_gen: u64 = 1,
  ready: bool = true,
  submitted: bool = false,
  replays: u64 = 0,
  copies: u64 = 0,
  restores: u64 = 0,
  vram_copies: u64 = 0,
  trace: FrameTrace = FrameTrace {},
  trace_summary: TraceSummary = TraceSummary {},
}

// Opens a standalone offscreen Vulkan device with optional dedicated DMA queue and SYNC_FD support.
//
// **Parameters**
//
// - `device` — Empty device owner populated on success.
// - `enable_dma` — Request a dedicated transfer-only DMA queue when supported by the GPU.
//
// **Returns**
//
// `true` when the device is opened and ready.
// `false` on unsupported hardware or initialization failure.
fn open_standalone_device(device: Device&, enable_dma: bool = true) -> bool {
  let req = DeviceRequests {
    timeline: false,
    calibrate: true,
    enable_dma: enable_dma,
    enable_sync_fd: true,
  };
  return open_device_with(device, 0, 0, req);
}

// Initializes a standalone offscreen output of size `(width, height)` on an already-opened Vulkan device.
//
// **Parameters**
//
// - `device` — Opened standalone Vulkan device.
// - `out` — Output owner populated on success.
// - `state` — Core compositor state receiving renderer-owned direct staging slot descriptors.
// - `width` — Output target width in pixels.
// - `height` — Output target height in pixels.
//
// **Returns**
//
// `true` on success, `false` after rolling back any partial allocations.
fn open_standalone_output(
  device: const Device&, out: StandaloneOutput&, state: core::State&, width: u32, height: u32,
) -> bool {
  guard width > 0 && height > 0 && width <= device.max_width && height <= device.max_height else {
    log::error("render", "offscreen dimensions exceed device limits") {
      it.uint("width", width).uint("height", height).uint("max_w", device.max_width).uint("max_h", device.max_height);
    };
    return false;
  }

  out.out_gen = 1;
  defer if !out.active { close_standalone_output(device, out, -1, state); }

  let format = if device.dma != 0 { PACKED_TARGET.format } else { OFFSCREEN.format };
  guard open_pipeline(device, out.pipeline, format) && open_standalone_pools(device, out) else { return false; }

  for i in 3 {
    guard open_target(device, out.targets[i], width, height) else { return false; }
  }

  if log::frame_trace_enabled() {
    emit_trace_caps(device.timestamps, out.trace_summary.trace_bytes);
    if device.host_query_reset && device.timestamps.valid_bits > 0 && device.timestamps.period_ns > 0.0 {
      if vk::create_timestamp_pool(device.handle, TIMESTAMP_QUERIES, out.query_pool) != vk::SUCCESS {
        out.query_pool = 0;
      }
    }
  }

  let slot_bytes = (width as i64) * height * 4;
  if slot_bytes <= core::DIRECT_MAX_BYTES {
    for i in core::DIRECT_SLOT_COUNT {
      guard open_direct_staging(device, slot_bytes, out.direct[i]) else { return false; }
      state.direct_slots.slots[i] = core::DirectSlot {
        addr: out.direct[i].mapped,
        capacity: out.direct[i].capacity,
        ..
      };
    }
    state.direct_slots.enabled = true;
  }

  out.active = true;
  out.ready = true;
  log::info("render", "offscreen") {
    it.uint("width", width).uint("height", height).int("images", 3);
  };
  return true;
}

// Retires the completed in-flight GPU submission, resolves timestamps, and returns repaint credit.
//
// **Parameters**
//
// - `device` — Logical Vulkan device.
// - `out` — Standalone output holding the in-flight submission.
// - `epfd` — Epoll instance monitoring `out.sync_fd`, or `-1`.
// - `state` — Core compositor state owning SHM pins and direct slot in-flight flags.
// - `rt` — Runtime scheduler whose repaint credit is updated.
//
// **Returns**
//
// `true` on clean retirement, `false` if waiting on the Vulkan fence fails.
fn retire_standalone(
  device: const Device&, out: StandaloneOutput&, epfd: i32, state: core::State&, rt: runtime::Loop&,
) -> bool {
  if !out.submitted { return true; }

  if out.sync_fd >= 0 {
    if epfd >= 0 { let _ = linux::epoll_ctl(epfd, linux::EPOLL_CTL_DEL, out.sync_fd, 0, 0); }
    linux::close_fd(out.sync_fd);
    out.sync_fd = -1;
  }

  let tracing = log::frame_trace_enabled();
  let wait0 = if tracing { clock_ns() } else { 0 };
  guard check_result("render fence", vk::wait_fence(device.handle, out.rendered, vk::WAIT_FOREVER)) else {
    return false;
  }
  let wait1 = if tracing { clock_ns() } else { 0 };

  out.submitted = false;
  if out.active_slot >= 0 && out.active_slot < core::DIRECT_SLOT_COUNT {
    state.direct_slots.slots[out.active_slot].in_flight = false;
    out.active_slot = -1;
  }
  if core::is_set(out.pin) {
    let _ = core::release_shm_image(state, out.pin);
    out.pin = core::Handle {};
  }

  if tracing {
    out.trace.render_fence_ns = wait1 - wait0;
    out.trace.observed_ns = wait1;
    resolve_gpu_timestamps(device, out.query_pool, out.trace, out.trace_summary);
    out.trace_summary.frames_completed += 1;
    out.trace_summary.replaced_total += out.trace.handoff.replaced;
    emit_frame_trace(out.trace, out.trace_summary.trace_bytes);
    out.trace = FrameTrace {};
  }

  out.ready = true;
  rt.link.repaint.surface = out.last.surface;
  rt.link.repaint.commit = out.last.commit;
  return true;
}

// Prepares texture, staging source, target damage, and handoff trace for one latched surface commit.
fn prepare_standalone_frame(
  device: const Device&,
  out: StandaloneOutput&,
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: core::State&,
  frame: StandaloneFrame&,
) -> bool, bool {
  let tracing = log::frame_trace_enabled();
  let img = core::live_slot(state.shm_images, frame.snapshot.image);
  guard img else { return false, true; }
  let current = core::live_slot(state.surfaces, frame.snapshot.surface);
  guard current else { return false, true; }

  let img_width = img.width as u32;
  let img_height = img.height as u32;
  frame.img_format = img.format;

  guard img_width <= out.pipeline.max_width && img_height <= out.pipeline.max_height else {
    wire::post_error(
      srv, tx, current.client_slot, wire::DISPLAY_ID, wl::DISPLAY_ERROR_NO_MEMORY, "SHM exceeds texture limits",
    );
    return false, true;
  }

  let stage0 = if tracing { clock_ns() } else { 0 };
  if !core::same_handle(frame.snapshot.image, out.last.image) {
    if img.direct_slot >= 0 && img.direct_slot < core::DIRECT_SLOT_COUNT {
      let slot = img.direct_slot as i64;
      if !out.direct[slot].coherent {
        let flushed = vk::flush_memory(device.handle, out.direct[slot].memory);
        guard check_result("vkFlushMappedMemoryRanges", flushed) else { return false, false; }
      }
      frame.direct_slot = img.direct_slot;
      frame.direct_opaque = img.direct_opaque;
      frame.src_buf = out.direct[slot].buffer;
    } else {
      guard stage_fallback_image(device, out, state, img, img.byte_len) else { return false, false; }
      frame.src_buf = out.fallback.buffer;
    }
    frame.upload_area = if img.damage_area.width > 0 {
      img.damage_area
    } else {
      surface_upload_area(out.last, frame.snapshot, current.current.damage)
    };
  }
  if tracing { out.trace.stage_ns = clock_ns() - stage0; }

  let changed, tex_ok = ensure_standalone_texture(device, out, img_width, img_height, frame.img_format);
  guard tex_ok else { return false, false; }
  if changed { frame.upload_area = geom::Rect {}; }

  for i in 3 {
    let extent = geom::rect(0, 0, out.targets[i].width as i32, out.targets[i].height as i32);
    scene::damage_surface(out.targets[i].history, extent, out.last, frame.snapshot, current.current.damage);
  }

  if tracing {
    let replaced = if current.unlatched_commits > 1 { current.unlatched_commits - 1 } else { 0 };
    current.unlatched_commits = 0;
    out.trace.handoff = scene::HandoffTrace {
      active: true,
      is_clear: false,
      commit: current.trace,
      replaced: replaced,
      latch_ns: out.trace.wake_ns,
      qcopy_ns: 0,
      enqueue_ns: out.trace.wake_ns,
    };
  }
  return true, true;
}

// Selects the active toplevel surface and latches a snapshot or output clear.
fn latch_standalone_frame(
  out: StandaloneOutput&,
  srv: wire::Server&,
  state: core::State&,
  frame: StandaloneFrame&,
) -> bool {
  let surface = runtime::select_surface(srv, state, out.last.surface);
  state.direct_slots.selected = surface;
  let tracing = log::frame_trace_enabled();
  out.trace = FrameTrace {};

  if core::is_set(surface) {
    if tracing { out.trace.wake_ns = clock_ns(); }
    frame.snapshot = scene::latch(state, surface, out.last);
    return core::is_set(frame.snapshot.image);
  }
  if !core::is_set(out.last.surface) { return false; }

  frame.is_clear = true;
  if tracing {
    let now = clock_ns();
    out.trace.wake_ns = now;
    out.trace.handoff = scene::HandoffTrace {
      active: true,
      is_clear: true,
      latch_ns: now,
      enqueue_ns: now,
      ..
    };
  }
  return true;
}

// Services GPU fence completions and directly latches + submits the next frame on the main thread.
//
// **Parameters**
//
// - `device` — Logical Vulkan device.
// - `out` — Standalone output state.
// - `srv` — Wire server owning epoll and client connections.
// - `tx` — Shared transmit byte pool for protocol errors.
// - `state` — Core compositor protocol state.
// - `rt` — Runtime scheduler owning `gpu_fence_ready` and repaint credit.
//
// **Returns**
//
// `true` on normal progress, `false` on fatal Vulkan submission or fence error.
fn service_standalone(
  device: const Device&,
  out: StandaloneOutput&,
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: core::State&,
  rt: runtime::Loop&,
) -> bool {
  if rt.gpu_fence_ready {
    rt.gpu_fence_ready = false;
    guard retire_standalone(device, out, srv.epfd, state, rt) else { return false; }
  }
  if !out.ready { return true; }

  var frame = StandaloneFrame {};
  if !latch_standalone_frame(out, srv, state, frame) { return true; }

  var keep_pin = false;
  defer if !keep_pin && core::is_set(frame.snapshot.image) {
    let _ = core::release_shm_image(state, frame.snapshot.image);
  }

  if !frame.is_clear {
    let proceed, ok = prepare_standalone_frame(device, out, srv, tx, state, frame);
    guard ok else { return false; }
    if !proceed { return true; }
  } else {
    invalidate_replays(out);
    close_texture(device, out.texture);
    out.saved = 0;
    for i in 3 { scene::reset_history(out.targets[i].history, 0); }
  }

  let tracing = log::frame_trace_enabled();
  var outcome = SubmitOutcome {};
  if tracing { outcome.dequeue_ns = clock_ns(); }
  frame.idx = (out.serial % 3) as i64;
  let target .= out.targets[frame.idx];
  outcome.prev_rev = target.history.revision;
  frame.full_bytes = (target.width as i64) * target.height * 4;
  let bounds = frame.snapshot.bounds;
  frame.covers_target = !frame.is_clear && bounds.x == 0 && bounds.y == 0 &&
    bounds.width == target.width as i32 && bounds.height == target.height as i32;
  let can_dma = device.dma != 0 && frame.covers_target && frame.direct_opaque &&
    frame.img_format == core::ShmFormat.Xrgb8888 && frame.src_buf != 0;

  guard check_result("vkResetFences", vk::reset_fence(device.handle, out.rendered)) else { return false; }
  if out.query_pool != 0 { vk::reset_host(device.handle, out.query_pool, 0, TIMESTAMP_QUERIES); }

  if tracing { outcome.rec0 = clock_ns(); }
  if can_dma {
    guard submit_standalone_dma(device, out, frame, tracing, outcome) else { return false; }
  } else {
    guard submit_standalone_gfx(device, out, frame, tracing, outcome) else { return false; }
  }

  out.serial += 1;
  scene::reset_history(target.history, out.serial);
  out.last = frame.snapshot;
  out.submitted = true;
  out.ready = false;

  if core::is_set(frame.snapshot.image) {
    out.pin = frame.snapshot.image;
    keep_pin = true;
  }
  if frame.direct_slot >= 0 {
    out.active_slot = frame.direct_slot;
    state.direct_slots.slots[frame.direct_slot].in_flight = true;
  }

  if finish_standalone_submit(device, out, frame, outcome, srv.epfd) { return true; }
  return retire_standalone(device, out, srv.epfd, state, rt);
}

// Retires any in-flight GPU work, emits trace summary, clears direct slots, and frees resources.
//
// **Parameters**
//
// - `device` — Logical Vulkan device.
// - `out` — Standalone output to tear down.
// - `epfd` — Epoll instance monitoring `out.sync_fd`, or `-1`.
// - `state` — Core compositor state owning direct slot descriptors and image pins.
fn close_standalone_output(device: const Device&, out: StandaloneOutput&, epfd: i32, state: core::State&) {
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

  for i in core::DIRECT_SLOT_COUNT { state.direct_slots.slots[i] = core::DirectSlot {}; }
  state.direct_slots.enabled = false;

  let handle = device.handle;
  if handle != 0 {
    if log::frame_trace_enabled() {
      if out.trace.active { out.trace_summary.frames_unresolved += 1; }
      emit_trace_summary(out.trace_summary);
      out.trace = FrameTrace {};
    }

    log::info("render", "command cache") {
      it.uint("replays", out.replays)
      .uint("copies", out.copies)
      .uint("restores", out.restores)
      .uint("vram_copies", out.vram_copies);
    };

    if out.query_pool != 0 { vk::destroy_query_pool(handle, out.query_pool); }
    for i in core::DIRECT_SLOT_COUNT { close_direct_staging(device, out.direct[i]); }
    close_direct_staging(device, out.fallback);
    close_texture(device, out.texture);
    for i in 3 { close_target(device, out.targets[i]); }
    close_pipeline(device, out.pipeline);
    vk::destroy_command_pool(handle, out.replay_pool);
    vk::destroy_command_pool(handle, out.dma_pool);
    vk::destroy_command_pool(handle, out.gfx_replay_pool);
    vk::destroy_command_pool(handle, out.gfx_pool);
    vk::destroy_semaphore(handle, out.ep_sem);
    vk::destroy_semaphore(handle, out.dma_done_sem);
    vk::destroy_fence(handle, out.rendered);
  }

  out.active = false;
}
