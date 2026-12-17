// Shared rendering for a single output. The backend supplies one writable image at a time.
namespace render;

import os;

import .record;
import .resources;
import .submit;
import .target_set;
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

// One in-flight frame with private staging slots, submission caches and per-image histories.
root struct Renderer {
  active: bool = false,
  pipeline: QuadPipeline = QuadPipeline {},
  texture: Texture = Texture {},
  targets: Target[>..] = [],
  format: i32 = 0,
  signal: vk::Semaphore = 0,
  redraw: bool = false,
  direct: DirectStaging[2] = [DirectStaging {}; 2],
  fallback: DirectStaging = DirectStaging {},
  fallback_used: bool = false,
  gfx_pool: vk::CommandPool = 0,
  gfx_cmd: vk::CommandBuffer = 0,
  dma_pool: vk::CommandPool = 0,
  dma_cmd: vk::CommandBuffer = 0,
  replay_pool: vk::CommandPool = 0,
  query_pool: vk::QueryPool = 0,
  rendered: vk::Fence = 0,
  dma_done_sem: vk::Semaphore = 0,
  ep_sem: vk::Semaphore = 0,
  ep_sem_dirty: bool = false,
  sync_fd: i32 = -1,
  active_slot: i32 = -1,
  pin: core::Handle = core::Handle {},
  last: scene::Snapshot = scene::Snapshot {},
  tex_surface: core::Handle = core::Handle {},
  tex_image: core::Handle = core::Handle {},
  tex_commit: u64 = 0,
  tex_epoch: u64 = 0,
  saved: vk::Image = 0,
  saved_surface: core::Handle = core::Handle {},
  saved_image: core::Handle = core::Handle {},
  saved_commit: u64 = 0,
  saved_epoch: u64 = 0,
  saved_width: u32 = 0,
  saved_height: u32 = 0,
  saved_format: core::ShmFormat = core::ShmFormat.Xrgb8888,
  epoch: u64 = 0,
  serial: u64 = 0,
  out_gen: u64 = 1,
  ready: bool = true,
  submitted: bool = false,
  fence_dirty: bool = false,
  query_dirty: bool = true,
  dma_cmd_dirty: bool = false,
  gfx_cmd_dirty: bool = false,
  replays: u64 = 0,
  copies: u64 = 0,
  restores: u64 = 0,
  vram_copies: u64 = 0,
  trace: FrameTrace = FrameTrace {},
  trace_summary: TraceSummary = TraceSummary {},
}

// Pre-resets the retired fence, timestamp query pool, and dynamic command buffers during idle time
// so the next commit skips reset overhead on the critical path.
fn reset_idle_frame_state(device: const Device&, out: Renderer&) {
  if vk::reset_fence(device.handle, out.rendered) == vk::SUCCESS { out.fence_dirty = false; }
  if out.query_pool != 0 {
    vk::reset_host(device.handle, out.query_pool, 0, TIMESTAMP_QUERIES);
    out.query_dirty = false;
  }
  if out.dma_cmd_dirty && out.dma_cmd != 0 {
    if vk::reset_cmd(out.dma_cmd) == vk::SUCCESS { out.dma_cmd_dirty = false; }
  }
  if out.gfx_cmd_dirty && out.gfx_cmd != 0 {
    if vk::reset_cmd(out.gfx_cmd) == vk::SUCCESS { out.gfx_cmd_dirty = false; }
  }
}

// Retires the completed in-flight GPU submission, resolves timestamps, and returns repaint credit.
//
// **Parameters**
//
// - `device` — Logical Vulkan device.
// - `out` — Shared output holding the in-flight submission.
// - `epfd` — Epoll instance monitoring `out.sync_fd`, or `-1`.
// - `state` — Core compositor state owning SHM pins and direct slot in-flight flags.
// - `rt` — Runtime scheduler whose repaint credit is updated.
//
// **Returns**
//
// `true` on clean retirement, `false` if waiting on the Vulkan fence fails.
fn retire_frame(
  device: const Device&, out: Renderer&, epfd: i32, state: core::State&, rt: runtime::Loop&,
) -> bool {
  if !out.submitted { return true; }

  let had_sync_fd = out.sync_fd >= 0;
  if had_sync_fd {
    if epfd >= 0 { let _ = linux::epoll_ctl(epfd, linux::EPOLL_CTL_DEL, out.sync_fd, 0, 0); }
    linux::close_fd(out.sync_fd);
    out.sync_fd = -1;
  }

  let tracing = log::frame_trace_enabled();
  let wait0 = if tracing { clock_ns() } else { 0 };
  let wait_ns: u64 = if had_sync_fd { 100_000 } else { 1_000_000 };
  let status = vk::wait_fence(device.handle, out.rendered, wait_ns);
  if status == vk::TIMEOUT {
    // a semaphore can signal before its fence. Never park dispatch on the driver.
    rt.recheck_ns = clock_ns() + 1_000_000;
    return true;
  }
  rt.recheck_ns = 0;
  guard check_result("render fence", status) else { return false; }
  let wait1 = if tracing { clock_ns() } else { 0 };

  out.submitted = false;
  if out.ep_sem_dirty && out.ep_sem != 0 {
    vk::destroy_semaphore(device.handle, out.ep_sem);
    out.ep_sem = 0;
    out.ep_sem_dirty = false;
    if device.sync_fd_supported {
      let _ = vk::create_export_semaphore(device.handle, out.ep_sem);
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
  if out.fallback.buffer != 0 && !out.fallback_used {
    close_direct_staging(device, out.fallback);
  }
  out.fallback_used = false;

  if tracing {
    out.trace.render_fence_ns = wait1 - wait0;
    out.trace.observed_ns = wait1;
    resolve_gpu_timestamps(device, out.query_pool, out.trace, out.trace_summary);
    out.trace_summary.frames_completed += 1;
    out.trace_summary.replaced_total += out.trace.handoff.replaced;
    emit_frame_trace(out.trace, out.trace_summary.trace_bytes);
    out.trace = FrameTrace {};
  }

  reset_idle_frame_state(device, out);

  out.ready = true;
  log::debug("render", "render complete") {
    it.uint("frame", out.serial);
  };
  rt.repaint.surface = out.last.surface;
  rt.repaint.commit = out.last.commit;
  return true;
}

// Prepares texture, staging source, target damage, and handoff trace for one latched surface commit.
fn prepare_frame(
  device: const Device&,
  out: Renderer&,
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: core::State&,
  frame: Frame&,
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

  let changed, tex_ok = ensure_texture(device, out, img_width, img_height, frame.img_format);
  guard tex_ok else { return false, false; }

  let stage0 = if tracing { clock_ns() } else { 0 };
  guard stage_source(device, out, state, frame, changed) else { return false, false; }
  if tracing { out.trace.stage_ns = clock_ns() - stage0; }

  for i in out.targets.len {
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
fn latch_frame(
  out: Renderer&,
  state: core::State&,
  frame: Frame&,
) -> bool {
  let surface = state.direct_slots.selected;
  let tracing = log::frame_trace_enabled();
  if core::is_set(surface) {
    if tracing { out.trace.wake_ns = clock_ns(); }
    let previous = if out.redraw { scene::Snapshot {} } else { out.last };
    frame.snapshot = scene::latch(state, surface, previous);
    return core::is_set(frame.snapshot.image);
  }
  if !out.redraw && !core::is_set(out.last.surface) { return false; }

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

// A negative index without failure leaves the frame pending until an output event.
struct Acquisition {
  index: i64 = -1,
  failed: bool = false,
}

// Services GPU fence completions and directly latches + submits the next frame on the main thread.
//
// **Parameters**
//
// - `device` — Logical Vulkan device.
// - `out` — Shared output state.
// - `srv` — Wire server owning epoll and client connections.
// - `tx` — Shared transmit byte pool for protocol errors.
// - `state` — Core compositor protocol state.
// - `rt` — Runtime scheduler owning `gpu_fence_ready` and repaint credit.
// - `Acquire` — Supplies a writable image index, or leaves it negative while pending.
//
// **Returns**
//
// `true` on normal progress, `false` on fatal Vulkan submission or fence error.
fn service_frame<Acquire>(
  device: const Device&,
  out: Renderer&,
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: core::State&,
  rt: runtime::Loop&,
) -> bool {
  if out.submitted && (rt.gpu_fence_ready || out.sync_fd < 0) {
    rt.gpu_fence_ready = false;
    guard retire_frame(device, out, srv.epfd, state, rt) else { return false; }
  }
  if !out.ready { return true; }
  rt.recheck_ns = 0;

  let surface = core::select_surface(srv, state, out.last.surface);
  state.direct_slots.selected = surface;
  if !out.redraw && !core::is_set(surface) && !core::is_set(out.last.surface) { return true; }
  if !out.redraw && core::same_handle(surface, out.last.surface) {
    let current = core::live_slot(state.surfaces, surface);
    guard current else { return true; }
    if current.commit_seq == out.last.commit { return true; }
  }

  let acquired = Acquire(out.serial);
  guard !acquired.failed else { return false; }
  let idx = acquired.index;
  if idx < 0 { return true; }
  guard idx < out.targets.len && out.active else { return false; }

  var frame = Frame {};
  if !latch_frame(out, state, frame) { return true; }

  var keep_pin = false;
  defer if !keep_pin && core::is_set(frame.snapshot.image) {
    let _ = core::release_shm_image(state, frame.snapshot.image);
  }

  if !frame.is_clear {
    let proceed, ok = prepare_frame(device, out, srv, tx, state, frame);
    guard ok else { return false; }
    if !proceed {
      // a rejected client must not strand an acquired image while dispatch sleeps
      rt.recheck_ns = max(1, wire::now_ns(srv));
      return true;
    }
  } else {
    invalidate_replays(out);
    close_texture(device, out.texture);
    for i in out.targets.len { scene::reset_history(out.targets[i].history, 0); }
  }

  frame.idx = idx;
  guard submit_frame(device, out, frame, srv.epfd) else { return false; }
  keep_pin = true;
  if frame.direct_slot >= 0 {
    out.active_slot = frame.direct_slot;
    state.direct_slots.slots[frame.direct_slot].in_flight = true;
  }
  if out.sync_fd >= 0 { return true; }
  return retire_frame(device, out, srv.epfd, state, rt);
}

// Publish history, ownership and trace data only after the queue accepts the frame.
fn submit_frame(device: const Device&, out: Renderer&, frame: Frame&, epfd: i32) -> bool {
  let tracing = log::frame_trace_enabled();
  var outcome = SubmitOutcome {};
  if tracing { outcome.dequeue_ns = clock_ns(); }
  let idx = frame.idx;
  let target .= out.targets[frame.idx];
  outcome.prev_rev = target.history.revision;
  frame.full_bytes = (target.width as i64) * target.height * 4;
  let bounds = frame.snapshot.bounds;
  frame.covers_target = !frame.is_clear && bounds.x == 0 && bounds.y == 0 &&
    bounds.width == target.width as i32 && bounds.height == target.height as i32;
  let mapping = frame.snapshot.mapping;
  let can_dma = target.retained_transfer && mapping.scale == 1 && mapping.transform == 0 && device.dma != 0 &&
    frame.covers_target && frame.direct_opaque && frame.img_format == core::ShmFormat.Xrgb8888 && frame.src_buf != 0;

  if out.fence_dirty {
    guard check_result("vkResetFences", vk::reset_fence(device.handle, out.rendered)) else { return false; }
    out.fence_dirty = false;
  }
  if out.query_pool != 0 && out.query_dirty {
    vk::reset_host(device.handle, out.query_pool, 0, TIMESTAMP_QUERIES);
    out.query_dirty = false;
  }

  if tracing { outcome.rec0 = clock_ns(); }
  if can_dma {
    guard submit_dma(device, out, frame, tracing, outcome) else { return false; }
  } else {
    guard submit_gfx(device, out, frame, tracing, outcome) else { return false; }
  }

  out.redraw = false;
  out.serial += 1;
  log::debug("render", "submit") {
    it.uint("frame", out.serial).uint("commit", frame.snapshot.commit).int("image", idx)
    .uint("prev", outcome.prev_rev).int("cleared", outcome.coverage.cleared)
    .int("drawn", outcome.coverage.drawn).int("upload", outcome.upload_bytes).int("slot", frame.snapshot.surface.slot);
  };
  scene::reset_history(target.history, out.serial);
  out.last = frame.snapshot;
  out.fence_dirty = true;
  out.query_dirty = true;
  out.fallback_used = out.fallback.buffer != 0 && frame.src_buf == out.fallback.buffer;
  out.submitted = true;
  out.ready = false;

  out.pin = frame.snapshot.image;
  finish_submit(device, out, frame, outcome, epfd);
  return true;
}
