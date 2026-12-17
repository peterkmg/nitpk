// DMA and graphics submission helpers for the shared Vulkan renderer.
namespace render;

import os;

import .record;
import native.linux;
import native.vulkan;
import src.core.state;
import src.geom.geom;
import src.log.log;
import src.scene.damage;
import src.scene.latch;
import src.wire.server;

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
  img_format: core::ShmFormat = core::ShmFormat.Xrgb8888,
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

// Reports whether `out.saved` holds the exact preceding commit of `frame.snapshot`'s surface and layout.
fn saved_matches_prev(out: const Renderer&, frame: const Frame&) -> bool {
  return out.saved != 0 &&
    out.saved_epoch == out.epoch &&
    core::same_handle(out.saved_surface, frame.snapshot.surface) &&
    out.saved_commit + 1 == frame.snapshot.commit &&
    out.saved_width == out.texture.width &&
    out.saved_height == out.texture.height &&
    out.saved_format == frame.img_format;
}

// Reports whether `out.texture` currently holds the exact preceding commit of `frame.snapshot`'s surface.
fn texture_matches_prev(out: const Renderer&, frame: const Frame&) -> bool {
  return out.texture.descriptor != 0 &&
    out.tex_epoch == out.epoch &&
    core::same_handle(out.tex_surface, frame.snapshot.surface) &&
    out.tex_commit + 1 == frame.snapshot.commit;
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
    out.trace.commit = frame.snapshot.commit;
    out.trace.image = frame.idx as u32;
    out.trace.prev = outcome.prev_rev;
    out.trace.slot = frame.snapshot.surface.slot;
    out.trace.gen = frame.snapshot.surface.gen;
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
      if epfd >= 0 && linux::epoll_ctl(epfd, linux::EPOLL_CTL_ADD, fd, linux::EPOLLIN, wire::TAG_GPU_FENCE) {
        out.sync_fd = fd;
        return;
      }
      // export succeeded (consuming the semaphore payload); close fd and fall back to fence wait
      linux::close_fd(fd);
    } else {
      // export failed; mark semaphore dirty so retirement replaces it before reuse
      out.ep_sem_dirty = true;
    }
  }
}

// Submits an unlayered opaque XRGB frame directly on the dedicated DMA transfer queue.
fn submit_dma(
  device: const Device&,
  out: Renderer&,
  frame: const Frame&,
  tracing: bool,
  result: SubmitOutcome&,
) -> bool {
  let idx = frame.idx;
  let target .= out.targets[idx];
  let dirty_bytes = if target.history.revision != 0 {
    dirty_region_bytes(target.history.dirty)
  } else {
    frame.full_bytes
  };
  var cmd: vk::CommandBuffer = 0;

  if target.history.revision != 0 && dirty_bytes > 0 && dirty_bytes * 4 < frame.full_bytes {
    cmd = out.dma_cmd;
    let need_rst = out.dma_cmd_dirty;
    out.dma_cmd_dirty = true;
    let ok = record_dma_partial(cmd, frame.src_buf, target, out.query_pool, result.upload_bytes, need_rst);
    guard ok else { return false; }
  } else if frame.upload_area.width > 0 && out.saved != target.image && saved_matches_prev(out, frame) {
    cmd = out.dma_cmd;
    let patch = VramPatchArgs {
      src_buf: frame.src_buf,
      saved: out.saved,
      area: frame.upload_area,
      query_pool: out.query_pool,
    };
    let need_rst = out.dma_cmd_dirty;
    out.dma_cmd_dirty = true;
    guard record_dma_vram_patch(cmd, target, patch, result.upload_bytes, need_rst) else { return false; }
    out.vram_copies += 1;
  } else if frame.direct_slot >= 0 {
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
    result.upload_bytes = frame.full_bytes;
  } else {
    cmd = out.dma_cmd;
    guard record_dma_full(cmd, frame.src_buf, target, out.query_pool) else { return false; }
    result.upload_bytes = frame.full_bytes;
  }

  let sub = vk::SubmitDesc {
    cmd: cmd,
    fence: out.rendered,
    sig1: out.ep_sem,
    sig2: out.signal,
    ..
  };
  result.sub0 = if tracing { clock_ns() } else { 0 };
  guard check_result("dma submit", vk::submit_ex(device.dma, sub)) else { return false; }
  result.sub1 = if tracing { clock_ns() } else { 0 };

  out.copies += 1;
  out.saved = target.image;
  out.saved_surface = frame.snapshot.surface;
  out.saved_image = frame.snapshot.image;
  out.saved_commit = frame.snapshot.commit;
  out.saved_epoch = out.epoch;
  out.saved_width = target.width;
  out.saved_height = target.height;
  out.saved_format = frame.img_format;
  return true;
}

// Submits a full-frame overlapped DMA texture upload + graphics composition pass.
// Retires accepted DMA work with `vkQueueWaitIdle` if the paired graphics submit fails.
fn submit_overlap<SubmitFn>(
  device: const Device&,
  out: Renderer&,
  frame: const Frame&,
  opaque_cover: bool,
  tracing: bool,
  result: SubmitOutcome&,
) -> bool {
  let idx = frame.idx;
  let target .= out.targets[idx];
  let gfx_args = GfxSceneArgs {
    bounds: frame.snapshot.bounds,
    transform: frame.snapshot.mapping.transform,
    src_buf: frame.src_buf,
    upload_area: geom::Rect {},
    query_pool: out.query_pool,
    saved: 0,
    dma_overlapped: true,
    opaque_cover: opaque_cover,
  };
  let dma_cmd = out.dma_cmd;
  let gfx_cmd = out.gfx_cmd;

  let dma_rst = out.dma_cmd_dirty;
  out.dma_cmd_dirty = true;
  let dma_ok = record_dma_texture_upload(dma_cmd, frame.src_buf, out.texture, out.query_pool, false, dma_rst);
  guard dma_ok else { return false; }
  if out.gfx_cmd_dirty { guard vk::reset_cmd(gfx_cmd) == vk::SUCCESS else { return false; } }
  out.gfx_cmd_dirty = true;
  guard vk::begin_commands(gfx_cmd) == vk::SUCCESS else { return false; }
  result.coverage = record_gfx_scene(gfx_cmd, out.pipeline, out.texture, target, gfx_args);
  guard vk::end_commands(gfx_cmd) == vk::SUCCESS else { return false; }

  result.upload_bytes = (out.texture.width as i64) * out.texture.height * 4;
  let dma_sub = vk::SubmitDesc {
    cmd: dma_cmd,
    sig1: out.dma_done_sem,
    ..
  };
  let gfx_sub = vk::SubmitDesc {
    cmd: gfx_cmd,
    fence: out.rendered,
    sig1: out.ep_sem,
    sig2: out.signal,
    wait_sem: out.dma_done_sem,
    wait_stage: vk::STAGE_COPY,
    ..
  };

  result.sub0 = if tracing { clock_ns() } else { 0 };
  guard check_result("overlap dma submit", SubmitFn(device.dma, dma_sub)) else { return false; }
  let gfx_res = SubmitFn(device.queue, gfx_sub);
  if !check_result("overlap gfx submit", gfx_res) {
    // retire the accepted DMA submission before teardown destroys pools, buffers, or semaphores
    let _ = vk::queue_wait_idle(device.dma);
    return false;
  }
  result.sub1 = if tracing { clock_ns() } else { 0 };
  return true;
}

// Resolves GPU texture restore source and validated partial upload area for graphics submission.
fn resolve_gfx_upload(
  out: Renderer&,
  frame: const Frame&,
  upload_area: geom::Rect&,
  restore_from: vk::Image&,
) {
  upload_area = frame.upload_area;
  restore_from = 0;
  if frame.is_clear { return; }

  if frame.restore_saved_full && out.saved != 0 && out.saved_epoch == out.epoch {
    restore_from = out.saved;
    out.restores += 1;
    upload_area = geom::Rect {};
  } else if upload_area.width > 0 {
    if texture_matches_prev(out, frame) {
      restore_from = 0;
    } else if saved_matches_prev(out, frame) {
      restore_from = out.saved;
      out.restores += 1;
    } else {
      upload_area = geom::Rect {};
    }
  }
}

// Record the single-source upload, saved-image restore or output clear.
fn record_single(
  out: Renderer&, target: const Target&, frame: const Frame&, upload_area: geom::Rect,
  restore_from: vk::Image, result: SubmitOutcome&,
) {
  let gfx_args = GfxSceneArgs {
    bounds: frame.snapshot.bounds,
    transform: frame.snapshot.mapping.transform,
    src_buf: frame.src_buf,
    upload_area: upload_area,
    query_pool: out.query_pool,
    saved: restore_from,
    dma_overlapped: false,
    opaque_cover: frame.covers_target && frame.img_format == core::ShmFormat.Xrgb8888,
  };
  result.coverage = record_gfx_scene(out.gfx_cmd, out.pipeline, out.texture, target, gfx_args);

  result.upload_bytes = if frame.src_buf == 0 {
    0
  } else if upload_area.width > 0 {
    (upload_area.width as i64) * upload_area.height * 4
  } else {
    (out.texture.width as i64) * out.texture.height * 4
  };
}

// Submits a graphics composition pass (single-queue or overlapped DMA + graphics).
fn submit_gfx(
  device: const Device&,
  out: Renderer&,
  frame: const Frame&,
  tracing: bool,
  result: SubmitOutcome&,
) -> bool {
  let idx = frame.idx;
  let target .= out.targets[idx];

  var upload_area = geom::Rect {};
  var restore_from: vk::Image = 0;
  resolve_gfx_upload(out, frame, upload_area, restore_from);

  let stacked = out.pending.len > 1;
  let use_overlap = !stacked && device.dma != 0 && !frame.is_clear &&
    frame.src_buf != 0 && upload_area.width == 0 && restore_from == 0;
  let opaque_cover = frame.covers_target && frame.img_format == core::ShmFormat.Xrgb8888;

  if use_overlap {
    guard submit_overlap(device, out, frame, opaque_cover, tracing, result, vk::submit_ex) else {
      return false;
    }
  } else {
    let gfx_cmd = out.gfx_cmd;
    if out.gfx_cmd_dirty { guard vk::reset_cmd(gfx_cmd) == vk::SUCCESS else { return false; } }
    out.gfx_cmd_dirty = true;
    guard vk::begin_commands(gfx_cmd) == vk::SUCCESS else { return false; }
    if stacked {
      record_layers(out, target, result);
    } else {
      record_single(out, target, frame, upload_area, restore_from, result);
    }
    guard vk::end_commands(gfx_cmd) == vk::SUCCESS else { return false; }
    let sub = vk::SubmitDesc {
      cmd: gfx_cmd,
      fence: out.rendered,
      sig1: out.ep_sem,
      sig2: out.signal,
      ..
    };
    result.sub0 = if tracing { clock_ns() } else { 0 };
    guard check_result("gfx submit", vk::submit_ex(device.queue, sub)) else { return false; }
    result.sub1 = if tracing { clock_ns() } else { 0 };
  }

  if !frame.is_clear && !stacked {
    out.tex_surface = frame.snapshot.surface;
    out.tex_image = frame.snapshot.image;
    out.tex_commit = frame.snapshot.commit;
    out.tex_epoch = out.epoch;
  }
  out.saved = 0;
  out.saved_surface = core::Handle {};
  out.saved_image = core::Handle {};
  out.saved_commit = 0;
  return true;
}

// Invalidates cached full-frame command recordings and GPU image/saved tracking.
fn invalidate_replays(out: Renderer&) {
  out.epoch += 1;
  for &target in out.targets { target.recorded = [false; 2]; }
  out.tex_surface = core::Handle {};
  out.tex_image = core::Handle {};
  out.tex_commit = 0;
  out.tex_epoch = 0;
  out.saved = 0;
  out.saved_surface = core::Handle {};
  out.saved_image = core::Handle {};
  out.saved_commit = 0;
  out.saved_epoch = 0;
}

// Ensures the sampled texture matches `(width, height, format)` and invalidates replays on change.
fn ensure_texture(
  device: const Device&, out: Renderer&, width: u32, height: u32, format: core::ShmFormat,
) -> bool, bool {
  if out.texture.descriptor != 0 && out.texture.format == format &&
    out.texture.width == width && out.texture.height == height {
      return false, true;
  }

  let tracing = log::frame_trace_enabled();
  invalidate_replays(out);
  let c0 = if tracing { clock_ns() } else { 0 };
  close_texture(device, out.texture);
  if tracing { out.trace.tex_close_ns = clock_ns() - c0; }
  let a0 = if tracing { clock_ns() } else { 0 };
  guard open_sampled_texture(device, out.pipeline, width, height, format, out.texture) else {
    return false, false;
  }
  if tracing { out.trace.tex_alloc_ns = clock_ns() - a0; }
  return true, true;
}
