// Shared rendering for a single output. The backend supplies one writable image at a time.
namespace render;

import os;

import .effects;
import .layers;
import .pipe_upload;
import .record;
import .resources;
import .submit;
import .target_set;
import native.vulkan;
import src.ds.handle;
import src.geom.geom;
import src.log.log;
import src.platform.os;
import src.reactor.event_loop;
import src.scene.damage;
import src.scene.latch;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;

namespace vk = vulkan;

const FENCE_WAIT_SYNC_FD_NS: u64 = 100_000;
const FENCE_WAIT_POLL_NS: u64 = 1_000_000;
const FENCE_RECHECK_DELAY_NS: i64 = 1_000_000;

// One in-flight frame with private staging slots, submission caches and per-image histories.
root struct Renderer {
  active: bool = false,
  pipeline: QuadPipeline = QuadPipeline {},
  effects: Effects = Effects {},
  styles: Effect[>..] = [],
  texture: Texture = Texture {},
  spares: TextureCache = TextureCache {},
  targets: Target[>..] = [],
  format: i32 = 0,
  signal: vk::Semaphore = 0,
  redraw: bool = false,
  direct: DirectStaging[2] = default<DirectStaging[2]>(),
  fallback: DirectStaging = DirectStaging {},
  fallback_used: bool = false,
  gfx_pool: vk::CommandPool = 0,
  gfx_cmd: vk::CommandBuffer = 0,
  gfx_replay_pool: vk::CommandPool = 0,
  dma_pool: vk::CommandPool = 0,
  dma_cmd: vk::CommandBuffer = 0,
  replay_pool: vk::CommandPool = 0,
  pipe_pool: vk::CommandPool = 0,
  pipe_cmds: vk::CommandBuffer[16] = default<vk::CommandBuffer[16]>(),
  pipe_recorded: bool[2] = default<bool[2]>(),
  pipe_w: u32 = 0,
  pipe_h: u32 = 0,
  pipe_format: wayland::ShmFormat = wayland::ShmFormat.Argb8888,
  query_pool: vk::QueryPool = 0,
  rendered: vk::Fence = 0,
  dma_done_sem: vk::Semaphore = 0,
  ep_sem: vk::Semaphore = 0,
  ep_sem_dirty: bool = false,
  sync_fd: i32 = -1,
  revision: u64 = 0,
  scale120: i32 = scene::SCALE_DENOM,
  clear_color: f32[4] = [0.0, 0.0, 0.0, 1.0],
  snapshots_a: scene::Snapshot[>..] = [],
  snapshots_b: scene::Snapshot[>..] = [],
  painted_b: bool = false,
  surfaces: ds::Handle[>..] = [],
  layers: Layer[>..] = [],
  imports: ImportedImage[>..] = [],
  read_attempt: u64 = 0,
  readers: Reader[>..] = [],
  quads: Quad[>..] = [],
  upload_bytes: i64 = 0,
  last: scene::Snapshot = scene::Snapshot {},
  tex_surface: ds::Handle = ds::Handle {},
  tex_image: ds::Handle = ds::Handle {},
  tex_commit: u64 = 0,
  tex_epoch: u64 = 0,
  saved: vk::Image = 0,
  saved_surface: ds::Handle = ds::Handle {},
  saved_image: ds::Handle = ds::Handle {},
  saved_commit: u64 = 0,
  saved_epoch: u64 = 0,
  saved_width: u32 = 0,
  saved_height: u32 = 0,
  saved_format: wayland::ShmFormat = wayland::ShmFormat.Xrgb8888,
  epoch: u64 = 1,
  serial: u64 = 0,
  out_gen: u64 = 1,
  ready: bool = true,
  submitted: bool = false,
  pipe_drain_failed: bool = false,
  dma_unretired: bool = false,
  device_lost: bool = false,
  fence_dirty: bool = false,
  query_dirty: bool = true,
  dma_cmd_dirty: bool = false,
  gfx_cmd_dirty: bool = false,
  replays: u64 = 0,
  pipe_hits: u64 = 0,
  copies: u64 = 0,
  restores: u64 = 0,
  vram_copies: u64 = 0,
  trace: FrameTrace = FrameTrace {},
  trace_summary: TraceSummary = TraceSummary {},
}

// Only successful submission exchanges the two stacks. Failed latches unwind the pending pins.
inline fn pending(out: Renderer&) -> scene::Snapshot[>..]& {
  if out.painted_b { return out.snapshots_a; }
  return out.snapshots_b;
}

inline fn painted(out: Renderer&) -> scene::Snapshot[>..]& {
  if out.painted_b { return out.snapshots_b; }
  return out.snapshots_a;
}

// A negative index without failure leaves the frame pending until an output event.
struct Acquisition {
  index: i64 = -1,
  failed: bool = false,
}

// Pre-resets the retired fence, timestamp query pool, and dynamic command buffers during idle time
// so the next commit skips reset overhead on the critical path.
fn reset_idle_frame_state(device: const Device&, out: Renderer&) {
  if vk::reset_fence(device.handle, out.rendered) == vk::SUCCESS {
    out.fence_dirty = false;
  }

  if out.query_pool != 0 {
    vk::reset_host(device.handle, out.query_pool, 0, TIMESTAMP_QUERIES);
    out.query_dirty = false;
  }

  if out.dma_cmd_dirty && out.dma_cmd != 0 && vk::reset_cmd(out.dma_cmd) == vk::SUCCESS {
    out.dma_cmd_dirty = false;
  }

  if out.gfx_cmd_dirty && out.gfx_cmd != 0 && vk::reset_cmd(out.gfx_cmd) == vk::SUCCESS {
    out.gfx_cmd_dirty = false;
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
  device: const Device&,
  out: Renderer&,
  epfd: i32,
  state: wayland::State&,
  rt: reactor::Loop&,
) -> bool {
  if !out.submitted { return true; }

  let had_sync_fd = out.close_sync_fd(epfd);
  let tracing = log::frame_trace_enabled();
  let wait0 = if tracing { clock_ns() } else { 0 };
  let wait_ns = if had_sync_fd { FENCE_WAIT_SYNC_FD_NS } else { FENCE_WAIT_POLL_NS };

  let status = vk::wait_fence(device.handle, out.rendered, wait_ns);
  if status == vk::TIMEOUT {
    // a semaphore can signal before its fence. Never park dispatch on the driver.
    rt.recheck_ns = clock_ns() + FENCE_RECHECK_DELAY_NS;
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
    if device.sync_fd_supported { let _ = vk::create_export_semaphore(device.handle, out.ep_sem); }
  }

  state.release_pins(out.painted(), true);

  for &layer in out.layers {
    if layer.staging.buffer != 0
      && (layer.source != layer.staging.buffer || layer.staging.capacity > FALLBACK_RETAIN_MAX_BYTES) {
        device.close_direct_staging(layer.staging);
    }
  }

  if out.fallback.buffer != 0 && !out.fallback_used {
    device.close_direct_staging(out.fallback);
  }
  out.fallback_used = false;

  if tracing {
    out.trace.render_fence_ns = wait1 - wait0;
    device.finish_retired_trace(out, wait1);
  }

  device.reset_idle_frame_state(out);
  out.ready = true;
  device.arm_pipe_upload(out, state);
  log::debug("render", "render complete") {
    it.uint("frame", out.serial);
  };

  return true;
}

// Records staging duration and attributes the sample to the first newly committed surface in paint order.
fn record_prepare_trace(out: Renderer&, state: wayland::State&, is_clear: bool, stage0: i64) {
  out.trace.stage_ns = clock_ns() - stage0;
  out.trace.handoff = HandoffTrace {
    active: is_clear,
    is_clear: is_clear,
    latch_ns: out.trace.wake_ns,
    enqueue_ns: out.trace.wake_ns,
    ..
  };

  for snap in out.pending() {
    let current = state.surfaces.live_slot(snap.surface);
    if !current || current.unlatched_commits == 0 { continue; }

    out.trace.handoff.replaced += current.unlatched_commits - 1;
    // attribute one sample to the first changed surface in paint order, even under a static window
    if !out.trace.handoff.active {
      out.trace.handoff.active = true;
      out.trace.handoff.commit = current.trace;
      out.trace.slot = snap.surface.slot;
      out.trace.gen = snap.surface.gen;
      out.trace.commit = snap.commit;
    }
    current.unlatched_commits = 0;
  }
}

// A caption adds a sampled quad even for a single surface.
inline fn needs_layers(out: Renderer&) -> bool {
  let stack .= out.pending();
  return stack.len > 1 || (stack.len == 1 && (stack[0].frame.caption != 0 || stack[0].imported.is_set()));
}

// Stage a single source for the specialized transfer path or prepare the ordered quad list.
fn prepare_frame(
  device: const Device&,
  out: Renderer&,
  state: wayland::State&,
  frame: Frame&,
) -> bool {
  let tracing = log::frame_trace_enabled();
  let stage0 = if tracing { clock_ns() } else { 0 };

  out.effects.pipeline.parameters = 0;
  if out.readers.len > 0 { out.readers.clear(); }
  guard device.prepare_pipe_upload(out, state, frame) else { return false; }

  if out.layers.len > 0 || out.needs_layers() {
    device.reconcile_layers(out);
  }

  if frame.is_clear {
    out.invalidate_replays();
    device.close_texture(out.texture);
    device.clear_spares(out.spares);
  } else if out.needs_layers() {
    if !device.prepare_layers(out, state) { return false; }
  } else if !device.stage_source(out, state, frame) {
    return false;
  }

  out.damage_stack(state);
  if tracing { out.record_prepare_trace(state, frame.is_clear, stage0); }
  return true;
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
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: reactor::Loop&,
) -> bool {
  if state.dma_jobs.len > 0 { device.service_imports(out, srv, state); }
  defer if state.dma_finished.len > 0 { device.collect_imports(out, srv, tx, state); }

  if out.submitted && (rt.gpu_fence_ready || out.sync_fd < 0) {
    rt.gpu_fence_ready = false;
    guard device.retire_frame(out, srv.epfd, state, rt) else { return false; }
  }

  if !out.ready { return true; }

  rt.recheck_ns = 0;

  if !out.redraw && out.revision == state.desktop.revision { return true; }

  let acquired = Acquire(out.serial);
  guard !acquired.failed else { return false; }

  let idx = acquired.index;
  if idx < 0 { return true; }
  guard idx < out.targets.len && out.active else { return false; }

  var frame = Frame { idx: idx, .. };
  defer {
    state.release_pins(out.pending(), false);
    out.pending().clear();
  }

  match srv.latch_frame(out, state, frame) {
    Ready => {},
    ExceedsLimits limit => {
      srv.post_error(
        tx,
        limit.client_slot,
        wire::DISPLAY_ID,
        wl::DISPLAY_ERROR_NO_MEMORY,
        "SHM exceeds texture limits",
      );

      // revisit the acquired image after rejecting the oversized client
      rt.recheck_ns = max(1, srv.now_ns());

      return true;
    },
    Unavailable => { return true; },
  }

  guard device.prepare_frame(out, state, frame) else { return false; }
  guard device.submit_frame(out, state, frame, srv.epfd) else { return false; }

  if out.sync_fd >= 0 { return true; }
  return device.retire_frame(out, srv.epfd, state, rt);
}

// Reports whether `frame` satisfies the preconditions for direct DMA transfer onto `target`.
inline fn can_submit_dma(
  device: const Device&,
  out: const Renderer&,
  target: const Target&,
  frame: const Frame&,
) -> bool {
  let mapping = frame.snapshot.mapping;
  return out.pending().len == 1
    && frame.snapshot.frame.outer.width == 0
    && out.scale120 == scene::SCALE_DENOM
    && target.retained_transfer
    && mapping.identity_sampling(frame.snapshot.pixels)
    && device.dma != 0
    && frame.covers_target
    && frame.direct_opaque
    && frame.img_format == wayland::ShmFormat.Xrgb8888
    && frame.src_buf != 0;
}

// Records committed frame metadata and marks direct SHM slots in flight after queue submission.
inline fn commit_submitted_state(
  out: Renderer&,
  state: wayland::State&,
  frame: const Frame&,
  outcome: const SubmitOutcome&,
) {
  out.last = frame.snapshot;
  out.fence_dirty = true;
  out.query_dirty = true;
  out.fallback_used = out.fallback.buffer != 0 && frame.src_buf == out.fallback.buffer;
  out.submitted = true;
  out.ready = false;
  out.revision = state.desktop.revision;
  out.painted_b = !out.painted_b;
  out.pending().clear();

  for snap, i in out.painted() {
    if out.layers.len > 0 { out.layers[i].previous = snap; }
    let img = state.contents.live_slot(snap.image);
    if img && img.direct_slot >= 0 { state.direct_slots.slots[img.direct_slot].in_flight = true; }
  }

  out.upload_bytes = outcome.upload_bytes;
}

// Publish history, ownership and trace data only after the queue accepts the frame.
fn submit_frame(device: const Device&, out: Renderer&, state: wayland::State&, frame: Frame&, epfd: i32) -> bool {
  let tracing = log::frame_trace_enabled();

  var outcome = SubmitOutcome {};
  if tracing { outcome.dequeue_ns = clock_ns(); }

  if out.styles.len > 0 && out.effects.pipeline.parameters == 0 {
    let plain: Effect[0] = [];
    out.damage_effects(plain);
  }

  let target .= out.targets[frame.idx];
  outcome.prev_rev = target.history.revision;
  frame.full_bytes = (target.width as i64) * target.height * 4;
  let bounds = frame.snapshot.bounds;

  frame.covers_target = !frame.is_clear
    && bounds.x == 0
    && bounds.y == 0
    && bounds.width == target.width as i32
    && bounds.height == target.height as i32;

  let can_dma = can_submit_dma(device, out, target, frame);
  let pipe_hit, pipe_ok = device.resolve_pipe_hit(out, state, frame, can_dma);
  guard pipe_ok else { return false; }
  frame.pipe_hit = pipe_hit;

  if out.fence_dirty {
    guard check_result("vkResetFences", vk::reset_fence(device.handle, out.rendered)) else { return false; }
    out.fence_dirty = false;
  }

  if out.query_pool != 0 && out.query_dirty {
    vk::reset_host(device.handle, out.query_pool, 0, TIMESTAMP_QUERIES);
    out.query_dirty = false;
  }

  if tracing { outcome.rec0 = clock_ns(); }

  let submitted = if can_dma {
    device.submit_dma(out, frame, tracing, outcome)
  } else {
    device.submit_gfx(out, state, frame, tracing, outcome)
  };
  guard submitted else { return false; }

  out.redraw = false;
  out.serial += 1;

  log::debug("render", "submit") {
    it.uint("frame", out.serial)
      .uint("revision", state.desktop.revision)
      .int("layers", out.pending().len)
      .uint("commit", frame.snapshot.commit)
      .int("image", frame.idx)
      .uint("prev", outcome.prev_rev)
      .int("cleared", outcome.coverage.cleared)
      .int("drawn", outcome.coverage.drawn)
      .int("upload", outcome.upload_bytes)
      .int("slot", frame.snapshot.surface.slot);
  };

  target.history.reset_history(out.serial);
  out.commit_submitted_state(state, frame, outcome);
  device.finish_submit(out, frame, outcome, epfd);

  return true;
}
