// DMA and graphics submission helpers for the standalone single-thread Vulkan renderer.
namespace render;

import os;

import .standalone_record;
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
struct StandaloneFrame {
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

// Timing and accounting returned by a standalone DMA or graphics submission.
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
fn saved_matches_prev(out: const StandaloneOutput&, frame: const StandaloneFrame&) -> bool {
  return out.saved != 0 &&
    out.saved_epoch == out.epoch &&
    core::same_handle(out.saved_surface, frame.snapshot.surface) &&
    out.saved_commit + 1 == frame.snapshot.commit &&
    out.saved_width == out.texture.width &&
    out.saved_height == out.texture.height &&
    out.saved_format == frame.img_format;
}

// Reports whether `out.texture` currently holds the exact preceding commit of `frame.snapshot`'s surface.
fn texture_matches_prev(out: const StandaloneOutput&, frame: const StandaloneFrame&) -> bool {
  return out.texture.descriptor != 0 &&
    out.tex_epoch == out.epoch &&
    core::same_handle(out.tex_surface, frame.snapshot.surface) &&
    out.tex_commit + 1 == frame.snapshot.commit;
}

// Records frame trace fields after a standalone GPU submission and arms SYNC_FD epoll retirement.
fn finish_standalone_submit(
  device: const Device&,
  out: StandaloneOutput&,
  frame: const StandaloneFrame&,
  outcome: const SubmitOutcome&,
  epfd: i32,
) -> bool {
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

  if out.ep_sem != 0 && epfd >= 0 {
    var fd: i32 = -1;
    let res = vk::get_semaphore_fd(device.handle, device.sem_fd_fn, out.ep_sem, fd);
    if res == vk::SUCCESS && fd >= 0 {
      if linux::epoll_ctl(epfd, linux::EPOLL_CTL_ADD, fd, linux::EPOLLIN, wire::TAG_GPU_FENCE) {
        out.sync_fd = fd;
        return true;
      }
      // export succeeded (consuming the semaphore payload); close fd and fall back to fence wait
      linux::close_fd(fd);
    } else {
      // export failed; mark semaphore dirty so retirement replaces it before reuse
      out.ep_sem_dirty = true;
    }
  }
  return false;
}

// Allocates command pools, command buffers, and synchronization primitives for standalone output.
fn open_standalone_pools(device: const Device&, out: StandaloneOutput&) -> bool {
  let handle = device.handle;
  guard check_result("vkCreateFence", vk::create_fence(handle, out.rendered)) &&
    check_result("vkCreateResettablePool", vk::create_resettable_pool(handle, device.family, out.gfx_pool)) &&
    alloc_cmd_slice(handle, out.gfx_pool, out.gfx_cmds) else { return false; }

  if device.dma != 0 {
    guard check_result("vkCreateSemaphore", vk::create_semaphore(handle, out.dma_done_sem)) &&
      check_result("vkCreateResettablePool", vk::create_resettable_pool(handle, device.transfer, out.dma_pool)) &&
      check_result("vkCreateResettablePool", vk::create_resettable_pool(handle, device.transfer, out.replay_pool)) &&
      alloc_cmd_slice(handle, out.dma_pool, out.dma_cmds) &&
      alloc_cmd_slice(handle, out.replay_pool, out.replay_cmds) else { return false; }
  }

  if device.sync_fd_supported {
    guard check_result("vkCreateExportSemaphore", vk::create_export_semaphore(handle, out.ep_sem)) else {
      return false;
    }
  }
  return true;
}

// Allocates a command buffer slice from a resettable pool.
fn alloc_cmd_slice(handle: vk::Device, pool: vk::CommandPool, cmds: vk::CommandBuffer[:]) -> bool {
  for i in cmds.len {
    guard check_result("vkAllocateCommandBuffers", vk::allocate_command_buffer(handle, pool, cmds[i])) else {
      return false;
    }
  }
  return true;
}

// Submits an unlayered opaque XRGB frame directly on the dedicated DMA transfer queue.
fn submit_standalone_dma(
  device: const Device&,
  out: StandaloneOutput&,
  frame: const StandaloneFrame&,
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

  if out.target_init[idx] && target.history.revision != 0 && dirty_bytes > 0 && dirty_bytes * 4 < frame.full_bytes {
    cmd = out.dma_cmds[idx];
    guard record_dma_partial(cmd, frame.src_buf, target, out.query_pool, result.upload_bytes) else { return false; }
  } else if frame.upload_area.width > 0 && out.saved != target.image && saved_matches_prev(out, frame) {
    cmd = out.dma_cmds[idx];
    let patch = VramPatchArgs {
      src_buf: frame.src_buf,
      saved: out.saved,
      area: frame.upload_area,
      query_pool: out.query_pool,
    };
    guard record_dma_vram_patch(cmd, target, patch, result.upload_bytes) else { return false; }
    out.vram_copies += 1;
  } else if frame.direct_slot >= 0 {
    let rslot = (frame.direct_slot as i64) * 3 + idx;
    cmd = out.replay_cmds[rslot];
    if !out.replay_valid[rslot] {
      guard record_dma_full(cmd, frame.src_buf, target, out.query_pool) else { return false; }
      out.replay_valid[rslot] = true;
    } else {
      out.replays += 1;
    }
    result.upload_bytes = frame.full_bytes;
  } else {
    cmd = out.dma_cmds[idx];
    guard record_dma_full(cmd, frame.src_buf, target, out.query_pool) else { return false; }
    result.upload_bytes = frame.full_bytes;
  }

  let sub = vk::SubmitDesc {
    cmd: cmd,
    fence: out.rendered,
    sig1: out.ep_sem,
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
  out.target_init[idx] = true;
  return true;
}

// Submits a full-frame overlapped DMA texture upload + graphics composition pass.
// Retires accepted DMA work with `vkQueueWaitIdle` if the paired graphics submit fails.
fn submit_standalone_overlap<SubmitFn>(
  device: const Device&,
  out: StandaloneOutput&,
  frame: const StandaloneFrame&,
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
  let dma_cmd = out.dma_cmds[idx];
  let gfx_cmd = out.gfx_cmds[idx];

  guard record_dma_texture_upload(dma_cmd, frame.src_buf, out.texture, out.query_pool, false) else { return false; }
  guard vk::reset_cmd(gfx_cmd) == vk::SUCCESS && vk::begin_commands(gfx_cmd) == vk::SUCCESS else { return false; }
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

// Copies a non-direct (worker or pool) SHM image into the renderer's reusable fallback staging buffer.
fn stage_fallback_image(
  device: const Device&, out: StandaloneOutput&, state: core::State&, img: const core::ShmImage&, bytes: i64,
) -> bool {
  if out.fallback.buffer != 0 && out.fallback.capacity < bytes { close_direct_staging(device, out.fallback); }
  if out.fallback.buffer == 0 {
    guard open_direct_staging(device, bytes, out.fallback) else { return false; }
  }

  if img.mmap_addr != 0 {
    linux::copy_mapping(out.fallback.mapped, img.mmap_addr, bytes as u64);
  } else {
    let pool = state.pixels;
    guard pool && img.pixel_off >= 0 && img.pixel_off <= pool.items.len - bytes else { return false; }
    vk::write_mapped_bytes(out.fallback.mapped, 0, pool.items[img.pixel_off], bytes as u64);
  }

  if !out.fallback.coherent {
    return check_result("vkFlushMappedMemoryRanges", vk::flush_memory(device.handle, out.fallback.memory));
  }
  return true;
}

// Stages pixels (or marks saved-target restore) and computes validated consecutive upload damage.
fn stage_standalone_source(
  device: const Device&,
  out: StandaloneOutput&,
  state: core::State&,
  frame: StandaloneFrame&,
  changed: bool,
) -> bool {
  let img = core::live_slot(state.shm_images, frame.snapshot.image);
  guard img else { return false; }
  let current = core::live_slot(state.surfaces, frame.snapshot.surface);
  guard current else { return false; }

  let same_image = core::same_handle(frame.snapshot.image, out.last.image);
  let tex_matches = !changed && out.tex_epoch == out.epoch &&
    core::same_handle(out.tex_surface, frame.snapshot.surface) &&
    core::same_handle(out.tex_image, frame.snapshot.image);
  let saved_matches_cur = out.saved != 0 && out.saved_epoch == out.epoch &&
    core::same_handle(out.saved_surface, frame.snapshot.surface) &&
    core::same_handle(out.saved_image, frame.snapshot.image);

  if same_image && tex_matches {
    return true;
  }
  if same_image && saved_matches_cur {
    frame.restore_saved_full = true;
    return true;
  }

  if img.direct_slot >= 0 && img.direct_slot < core::DIRECT_SLOT_COUNT {
    let slot = img.direct_slot as i64;
    if !out.direct[slot].coherent {
      let flushed = vk::flush_memory(device.handle, out.direct[slot].memory);
      guard check_result("vkFlushMappedMemoryRanges", flushed) else { return false; }
    }
    frame.direct_slot = img.direct_slot;
    frame.direct_opaque = img.direct_opaque;
    frame.src_buf = out.direct[slot].buffer;
  } else {
    guard stage_fallback_image(device, out, state, img, img.byte_len) else { return false; }
    frame.src_buf = out.fallback.buffer;
  }

  let consecutive = !changed && core::same_handle(out.last.surface, frame.snapshot.surface) &&
    frame.snapshot.commit == out.last.commit + 1;
  // partial uploads use raw texels, while committed damage is surface-local
  let mapping = frame.snapshot.mapping;
  if consecutive && mapping.scale == 1 && mapping.transform == 0 &&
    out.last.mapping.scale == 1 && out.last.mapping.transform == 0 {
      frame.upload_area = if img.damage_area.width > 0 {
        img.damage_area
      } else {
        surface_upload_area(out.last, frame.snapshot, current.current.damage)
      };
  }
  return true;
}

// Resolves GPU texture restore source and validated partial upload area for graphics submission.
fn resolve_gfx_upload(
  out: StandaloneOutput&,
  frame: const StandaloneFrame&,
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

// Submits a graphics composition pass (single-queue or overlapped DMA + graphics).
fn submit_standalone_gfx(
  device: const Device&,
  out: StandaloneOutput&,
  frame: const StandaloneFrame&,
  tracing: bool,
  result: SubmitOutcome&,
) -> bool {
  let idx = frame.idx;
  let target .= out.targets[idx];

  var upload_area = geom::Rect {};
  var restore_from: vk::Image = 0;
  resolve_gfx_upload(out, frame, upload_area, restore_from);

  let use_overlap = device.dma != 0 && !frame.is_clear &&
    frame.src_buf != 0 && upload_area.width == 0 && restore_from == 0;
  let opaque_cover = frame.covers_target && frame.img_format == core::ShmFormat.Xrgb8888;

  if use_overlap {
    guard submit_standalone_overlap(device, out, frame, opaque_cover, tracing, result, vk::submit_ex) else {
      return false;
    }
  } else {
    let gfx_cmd = out.gfx_cmds[idx];
    let gfx_args = GfxSceneArgs {
      bounds: frame.snapshot.bounds,
      transform: frame.snapshot.mapping.transform,
      src_buf: frame.src_buf,
      upload_area: upload_area,
      query_pool: out.query_pool,
      saved: restore_from,
      dma_overlapped: false,
      opaque_cover: opaque_cover,
    };
    guard vk::reset_cmd(gfx_cmd) == vk::SUCCESS && vk::begin_commands(gfx_cmd) == vk::SUCCESS else { return false; }
    result.coverage = record_gfx_scene(gfx_cmd, out.pipeline, out.texture, target, gfx_args);
    guard vk::end_commands(gfx_cmd) == vk::SUCCESS else { return false; }

    result.upload_bytes = if frame.src_buf == 0 {
      0
    } else if upload_area.width > 0 {
      (upload_area.width as i64) * upload_area.height * 4
    } else {
      (out.texture.width as i64) * out.texture.height * 4
    };

    let sub = vk::SubmitDesc {
      cmd: gfx_cmd,
      fence: out.rendered,
      sig1: out.ep_sem,
      ..
    };
    result.sub0 = if tracing { clock_ns() } else { 0 };
    guard check_result("gfx submit", vk::submit_ex(device.queue, sub)) else { return false; }
    result.sub1 = if tracing { clock_ns() } else { 0 };
  }

  if !frame.is_clear {
    out.tex_surface = frame.snapshot.surface;
    out.tex_image = frame.snapshot.image;
    out.tex_commit = frame.snapshot.commit;
    out.tex_epoch = out.epoch;
  }
  out.saved = 0;
  out.saved_surface = core::Handle {};
  out.saved_image = core::Handle {};
  out.saved_commit = 0;
  out.target_init[idx] = true;
  return true;
}

// Invalidates cached full-frame command recordings and GPU image/saved tracking.
fn invalidate_replays(out: StandaloneOutput&) {
  out.epoch += 1;
  for i in 6 { out.replay_valid[i] = false; }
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
fn ensure_standalone_texture(
  device: const Device&, out: StandaloneOutput&, width: u32, height: u32, format: core::ShmFormat,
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
