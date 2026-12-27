// DMA and graphics submission helpers for the shared Vulkan renderer.
namespace render;

import os;

import .record;
import native.vulkan;
import src.ds.handle;
import src.geom.geom;
import src.log.log;
import src.platform.os;
import src.scene.damage;
import src.scene.latch;
import src.server.lifecycle;
import src.wayland.state;

namespace vk = vulkan;

// Prepared frame inputs handed from latch to either the DMA or graphics submission path.
struct Frame {
  snapshot: scene::Snapshot = scene::Snapshot {},
  is_clear: bool = false,
  src_buf: vk::Buffer = 0,
  direct_slot: i32 = -1,
  direct_opaque: bool = false,
  upload_area: geom::Rect = geom::Rect {},
  restore_saved_full: bool = false,
  pipe_hit: bool = false,
  img_format: wayland::ShmFormat = wayland::ShmFormat.Xrgb8888,
  idx: i64 = 0,
  full_bytes: i64 = 0,
  covers_target: bool = false,
}

// Timing and accounting returned by a DMA or graphics submission.
struct SubmitOutcome {
  coverage: Coverage = Coverage {},
  upload_bytes: i64 = 0,
  prev_rev: u64 = 0,
  dequeue_ns: i64 = 0,
  rec0: i64 = 0,
  sub0: i64 = 0,
  sub1: i64 = 0,
}

// Resolved single-queue upload area and optional saved-image restore source.
struct GfxUpload {
  area: geom::Rect = geom::Rect {},
  restore_from: vk::Image = 0,
}

// Reports whether `out.saved` holds the exact preceding commit of `frame.snapshot`'s surface and layout.
fn saved_matches_prev(out: const Renderer&, frame: const Frame&) -> bool {
  return out.saved != 0
    && out.saved_epoch == out.epoch
    && out.saved_surface.same_handle(frame.snapshot.surface)
    && out.saved_commit + 1 == frame.snapshot.commit
    && out.saved_width == out.texture.width
    && out.saved_height == out.texture.height
    && out.saved_format == frame.img_format;
}

// Reports whether `out.texture` currently holds the exact preceding commit of `frame.snapshot`'s surface.
fn texture_matches_prev(out: const Renderer&, frame: const Frame&) -> bool {
  return out.texture.view != 0
    && out.tex_epoch == out.epoch
    && out.tex_surface.same_handle(frame.snapshot.surface)
    && out.tex_commit + 1 == frame.snapshot.commit;
}

// Records frame trace fields after a GPU submission and arms SYNC_FD epoll retirement.
fn finish_submit(
  device: const Device&,
  out: Renderer&,
  frame: const Frame&,
  outcome: const SubmitOutcome&,
  epfd: i32,
) {
  if log::frame_trace_enabled() {
    out.trace.direct = frame.direct_slot >= 0;
    out.trace.active = true;
    out.trace.out_gen = out.out_gen;
    out.trace.frame = out.serial;
    out.trace.image = frame.idx as u32;
    out.trace.prev = outcome.prev_rev;
    out.trace.cleared = outcome.coverage.cleared;
    out.trace.drawn = outcome.coverage.drawn;
    out.trace.upload_bytes = outcome.upload_bytes;
    out.trace.dequeue_ns = outcome.dequeue_ns;
    out.trace.record_ns = outcome.sub0 - outcome.rec0;
    out.trace.submit_call_ns = outcome.sub1 - outcome.sub0;
    out.trace.submit_ns = outcome.sub1;
    out.trace_summary.frames_submitted += 1;
  }

  // even a synchronous caller must consume the binary signal before the next submission
  if out.ep_sem != 0 {
    var fd: i32 = -1;
    let res = vk::get_semaphore_fd(device.handle, device.sem_fd_fn, out.ep_sem, fd);
    if res == vk::SUCCESS && fd >= 0 {
      if out.readers.len > 0 { out.publish_readers(fd); }
      if epfd >= 0 && platform::poll_add(epfd, fd, platform::POLL_IN, server::TAG_GPU_FENCE) {
        out.sync_fd = fd;
        return;
      }

      // export succeeded (consuming the semaphore payload); close fd and fall back to fence wait
      platform::close_fd(fd);
    } else {
      // export failed; mark semaphore dirty so retirement replaces it before reuse
      out.ep_sem_dirty = true;
    }
  }
}

// Selects and records the transfer command buffer for a direct DMA frame (partial dirty,
// VRAM patch, cached direct-slot replay, or full copy).
fn record_dma_command(
  device: const Device&,
  out: Renderer&,
  frame: const Frame&,
  cmd: vk::CommandBuffer&,
  upload_bytes: i64&,
) -> bool {
  let target .= out.targets[frame.idx];

  let dirty_bytes = if target.history.revision != 0 {
    target.history.dirty.dirty_region_bytes()
  } else {
    frame.full_bytes
  };

  if target.history.revision != 0 && dirty_bytes > 0 && dirty_bytes * 4 < frame.full_bytes {
    cmd = out.dma_cmd;
    let need_rst = out.dma_cmd_dirty;
    out.dma_cmd_dirty = true;

    guard record_dma_partial(cmd, frame.src_buf, target, out.query_pool, need_rst) else { return false; }
    upload_bytes = dirty_bytes;
    return true;
  }

  if frame.upload_area.width > 0 && out.saved != target.image && out.saved_matches_prev(frame) {
    cmd = out.dma_cmd;

    let patch = VramPatchArgs {
      src_buf: frame.src_buf,
      saved: out.saved,
      area: frame.upload_area,
      query_pool: out.query_pool,
    };

    let need_rst = out.dma_cmd_dirty;
    out.dma_cmd_dirty = true;
    guard record_dma_vram_patch(cmd, target, patch, upload_bytes, need_rst) else { return false; }

    out.vram_copies += 1;

    return true;
  }

  if frame.direct_slot >= 0 {
    let rslot = frame.direct_slot as i64;
    if target.replay[rslot] == 0 {
      let status = vk::allocate_command_buffer(device.handle, out.replay_pool, target.replay[rslot]);
      guard check_result("allocate replay command", status) else { return false; }
    }

    cmd = target.replay[rslot];
    if !target.recorded[rslot] {
      guard record_dma_full(cmd, frame.src_buf, target, out.query_pool) else { return false; }
      target.recorded[rslot] = true;
    } else {
      out.replays += 1;
    }

    upload_bytes = frame.full_bytes;

    return true;
  }

  cmd = out.dma_cmd;
  guard record_dma_full(cmd, frame.src_buf, target, out.query_pool) else { return false; }

  upload_bytes = frame.full_bytes;

  return true;
}

// Records the latest DMA-copied target metadata so the next frame can reuse it for VRAM patching.
fn record_saved_target(out: Renderer&, frame: const Frame&, target: const Target&) {
  out.copies += 1;
  out.saved = target.image;
  out.saved_surface = frame.snapshot.surface;
  out.saved_image = frame.snapshot.image;
  out.saved_commit = frame.snapshot.commit;
  out.saved_epoch = out.epoch;
  out.saved_width = target.width;
  out.saved_height = target.height;
  out.saved_format = frame.img_format;
}

// Submits an unlayered opaque XRGB frame directly on the dedicated DMA transfer queue.
fn submit_dma(
  device: const Device&,
  out: Renderer&,
  frame: const Frame&,
  tracing: bool,
  result: SubmitOutcome&,
) -> bool {
  var cmd: vk::CommandBuffer = 0;
  guard device.record_dma_command(out, frame, cmd, result.upload_bytes) else { return false; }

  let sub = vk::SubmitDesc { cmd: cmd, fence: out.rendered, sig1: out.ep_sem, sig2: out.signal, .. };
  result.sub0 = if tracing { clock_ns() } else { 0 };

  guard check_result("dma submit", vk::submit_ex(device.dma, sub)) else { return false; }

  result.sub1 = if tracing { clock_ns() } else { 0 };

  out.record_saved_target(frame, out.targets[frame.idx]);

  return true;
}

// Resets the reusable graphics command buffer when dirty and begins recording.
inline fn begin_gfx_cmd(out: Renderer&) -> bool {
  let gfx_cmd = out.gfx_cmd;
  if out.gfx_cmd_dirty && vk::reset_cmd(gfx_cmd) != vk::SUCCESS { return false; }
  out.gfx_cmd_dirty = true;
  return vk::begin_commands(gfx_cmd) == vk::SUCCESS;
}

// Reports whether `frame` opaquely covers the full target without alpha blending.
inline fn frame_covers_opaque(frame: const Frame&) -> bool {
  frame.covers_target && frame.img_format == wayland::ShmFormat.Xrgb8888
}

// Clears tracked saved-target image metadata after a non-DMA pass or replay invalidation.
inline fn clear_saved_target(out: Renderer&) {
  out.saved = 0;
  out.saved_surface = ds::Handle {};
  out.saved_image = ds::Handle {};
  out.saved_commit = 0;
}

// Submits a full-frame overlapped DMA texture upload + graphics composition pass.
// Retires accepted DMA work with `vkQueueWaitIdle` if the paired graphics submit fails.
fn submit_overlap<SubmitFn>(
  device: const Device&,
  out: Renderer&,
  frame: const Frame&,
  tracing: bool,
  result: SubmitOutcome&,
) -> bool {
  var dma_pending = frame.pipe_hit;
  var submitted_ok = false;
  defer if dma_pending && !submitted_ok {
    let st = vk::queue_wait_idle(device.dma);
    if !check_result("overlap dma drain", st) {
      out.pipe_drain_failed = true;
      if st == vk::ERROR_DEVICE_LOST {
        out.device_lost = true;
      } else {
        out.dma_unretired = true;
      }
    }
  }

  let gfx_args = GfxSceneArgs {
    frame: frame.snapshot.frame,
    bounds: frame.snapshot.bounds,
    sample: sample_rect(frame.snapshot),
    transform: frame.snapshot.mapping.transform,
    src_buf: frame.src_buf,
    upload_area: geom::Rect {},
    query_pool: out.query_pool,
    saved: 0,
    dma_overlapped: true,
    opaque_cover: frame_covers_opaque(frame),
  };

  var cmds = OverlapCmds {};
  guard device.prepare_overlap_cmds(out, frame, gfx_args, cmds, result.coverage) else { return false; }

  result.upload_bytes = (out.texture.width as i64) * out.texture.height * 4;

  let dma_sub = vk::SubmitDesc { cmd: cmds.dma, sig1: out.dma_done_sem, .. };
  let gfx_sub = vk::SubmitDesc {
    cmd: cmds.gfx,
    fence: out.rendered,
    sig1: out.ep_sem,
    sig2: out.signal,
    wait_sem: out.dma_done_sem,
    wait_stage: vk::STAGE_FRAGMENT,
    ..
  };

  result.sub0 = if tracing { clock_ns() } else { 0 };
  guard check_result("overlap dma submit", SubmitFn(device.dma, dma_sub)) else { return false; }
  dma_pending = true;

  let gfx_res = SubmitFn(device.queue, gfx_sub);
  guard check_result("overlap gfx submit", gfx_res) else { return false; }

  result.sub1 = if tracing { clock_ns() } else { 0 };
  submitted_ok = true;

  return true;
}

// Resolves GPU texture restore source and validated partial upload area for graphics submission.
fn resolve_gfx_upload(out: Renderer&, frame: const Frame&) -> GfxUpload {
  var upload = GfxUpload { area: frame.upload_area, .. };
  if frame.is_clear { return upload; }

  if frame.restore_saved_full && out.saved != 0 && out.saved_epoch == out.epoch {
    upload.restore_from = out.saved;
    out.restores += 1;
    upload.area = geom::Rect {};
  } else if upload.area.width > 0 {
    if out.texture_matches_prev(frame) {
      upload.restore_from = 0;
    } else if out.saved_matches_prev(frame) {
      upload.restore_from = out.saved;
      out.restores += 1;
    } else {
      upload.area = geom::Rect {};
    }
  }
  return upload;
}

// Record the single-source upload, saved-image restore or output clear.
fn record_single(
  out: Renderer&,
  target: const Target&,
  frame: const Frame&,
  upload: GfxUpload,
  result: SubmitOutcome&,
) {
  let gfx_args = GfxSceneArgs {
    frame: frame.snapshot.frame,
    bounds: frame.snapshot.bounds,
    sample: sample_rect(frame.snapshot),
    transform: frame.snapshot.mapping.transform,
    src_buf: frame.src_buf,
    upload_area: upload.area,
    query_pool: out.query_pool,
    saved: upload.restore_from,
    dma_overlapped: false,
    opaque_cover: frame_covers_opaque(frame),
  };

  result.coverage = record_gfx_scene(out.gfx_cmd, out.pipeline, out.texture, target, out.clear_color, gfx_args);

  result.upload_bytes = if frame.src_buf == 0 {
    0
  } else if upload.area.width > 0 {
    (upload.area.width as i64) * upload.area.height * 4
  } else {
    (out.texture.width as i64) * out.texture.height * 4
  };
}

// Records and submits a single-queue graphics pass (stacked layers or single-source draw/clear).
fn submit_single_queue(
  device: const Device&,
  out: Renderer&,
  frame: const Frame&,
  upload: GfxUpload,
  tracing: bool,
  result: SubmitOutcome&,
) -> bool {
  let target .= out.targets[frame.idx];
  guard out.begin_gfx_cmd() else { return false; }

  if out.layers.len > 0 {
    out.record_layers(target, result, device.family);
  } else {
    out.record_single(target, frame, upload, result);
  }

  let gfx_cmd = out.gfx_cmd;
  guard vk::end_commands(gfx_cmd) == vk::SUCCESS else { return false; }

  let sub = vk::SubmitDesc { cmd: gfx_cmd, fence: out.rendered, sig1: out.ep_sem, sig2: out.signal, .. };
  result.sub0 = if tracing { clock_ns() } else { 0 };
  guard check_result("gfx submit", vk::submit_ex(device.queue, sub)) else { return false; }
  result.sub1 = if tracing { clock_ns() } else { 0 };

  return true;
}

// Submits a graphics composition pass (single-queue or overlapped DMA + graphics).
fn submit_gfx(
  device: const Device&,
  out: Renderer&,
  state: wayland::State&,
  frame: Frame&,
  tracing: bool,
  result: SubmitOutcome&,
) -> bool {
  let upload = out.resolve_gfx_upload(frame);
  let stacked = out.layers.len > 0;
  let use_overlap = !stacked
    && device.dma != 0
    && !frame.is_clear
    && frame.src_buf != 0
    && upload.area.width == 0
    && upload.restore_from == 0;

  if frame.pipe_hit && !use_overlap {
    guard device.disarm_pipe_upload(out, state) else { return false; }
    if out.query_pool != 0 && out.query_dirty {
      vk::reset_host(device.handle, out.query_pool, 0, TIMESTAMP_QUERIES);
      out.query_dirty = false;
    }
    frame.pipe_hit = false;
  }

  let submitted = if use_overlap {
    device.submit_overlap(out, frame, tracing, result, vk::submit_ex)
  } else {
    device.submit_single_queue(out, frame, upload, tracing, result)
  };

  out.finish_pipe_submit(state, frame, submitted);
  guard submitted else { return false; }

  if !frame.is_clear && !stacked {
    out.tex_surface = frame.snapshot.surface;
    out.tex_image = frame.snapshot.image;
    out.tex_commit = frame.snapshot.commit;
    out.tex_epoch = out.epoch;
  }

  out.clear_saved_target();

  return true;
}

// Invalidates cached full-frame command recordings and GPU image/saved tracking.
fn invalidate_replays(out: Renderer&) {
  out.epoch += 1;
  out.invalidate_command_caches();

  out.clear_texture_identity();
  out.clear_saved_target();
  out.saved_epoch = 0;
}

// Ensures the sampled texture matches `(width, height, format)` and invalidates replays on change.
fn ensure_texture(
  device: const Device&,
  out: Renderer&,
  width: u32,
  height: u32,
  format: wayland::ShmFormat,
) -> bool, bool {
  if out.texture.view != 0
    && out.texture.format == format
    && out.texture.width == width
    && out.texture.height == height {
      return false, true;
  }

  let tracing = log::frame_trace_enabled();
  out.invalidate_replays();

  let c0 = if tracing { clock_ns() } else { 0 };
  device.close_texture(out.texture);

  if tracing {
    out.trace.tex_close_ns = clock_ns() - c0;
  }

  let a0 = if tracing { clock_ns() } else { 0 };

  guard device.open_sampled_texture(out.pipeline, width, height, format, out.texture) else {
    return false, false;
  }

  if tracing {
    out.trace.tex_alloc_ns = clock_ns() - a0;
  }

  return true, true;
}
