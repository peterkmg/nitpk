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
      linux::close_fd(fd);
    }
  }
  return false;
}

// Allocates command pools, command buffers, and synchronization primitives for standalone output.
fn open_standalone_pools(device: const Device&, out: StandaloneOutput&) -> bool {
  let handle = device.handle;
  guard check_result("vkCreateFence", vk::create_fence(handle, out.rendered)) &&
    check_result("vkCreateResettablePool", vk::create_resettable_pool(handle, device.family, out.gfx_pool)) &&
    check_result("vkCreateResettablePool", vk::create_resettable_pool(handle, device.family, out.gfx_replay_pool)) &&
    alloc_cmd_slice(handle, out.gfx_pool, out.gfx_cmds) &&
    alloc_cmd_slice(handle, out.gfx_replay_pool, out.gfx_replay_cmds) else { return false; }

  if device.dma != 0 {
    guard check_result("vkCreateSemaphore", vk::create_semaphore(handle, out.dma_done_sem)) &&
      check_result("vkCreateResettablePool", vk::create_resettable_pool(handle, device.transfer, out.dma_pool)) &&
      check_result("vkCreateResettablePool", vk::create_resettable_pool(handle, device.transfer, out.replay_pool)) &&
      alloc_cmd_slice(handle, out.dma_pool, out.dma_cmds) &&
      alloc_cmd_slice(handle, out.replay_pool, out.replay_cmds) &&
      alloc_cmd_slice(handle, out.replay_pool, out.tex_dma_cmds) else { return false; }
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

// Computes total dirty bytes across a target's accumulated damage region.
fn dirty_region_bytes(dirty: const geom::Region&) -> i64 {
  var total: i64 = 0;
  for i in dirty.rect_count {
    let r = geom::region_rect(dirty, i);
    if r.width > 0 && r.height > 0 {
      total += (r.width as i64) * r.height * 4;
    }
  }
  return total;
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
  } else if frame.upload_area.width > 0 && out.saved != 0 && out.saved != target.image &&
    out.saved_epoch == out.epoch && out.saved_commit == frame.snapshot.commit - 1 {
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
  out.saved_commit = frame.snapshot.commit;
  out.saved_epoch = out.epoch;
  out.target_init[idx] = true;
  return true;
}

// Checks whether a target's dirty region covers the full surface and can use cached replay buffers.
fn can_replay_overlap(
  out: const StandaloneOutput&, frame: const StandaloneFrame&, opaque_cover: bool,
) -> bool {
  let idx = frame.idx;
  let target .= out.targets[idx];
  guard out.target_init[idx] && target.history.revision != 0 &&
    target.history.dirty.rect_count == 1 && opaque_cover && frame.direct_slot >= 0 else { return false; }
  let dr = geom::region_rect(target.history.dirty, 0);
  return dr.x == 0 && dr.y == 0 && dr.width == target.width as i32 && dr.height == target.height as i32;
}

// Records or replays cached DMA texture upload and graphics composition command buffers.
fn prepare_overlap_replay(
  out: StandaloneOutput&,
  frame: const StandaloneFrame&,
  gfx_args: const GfxSceneArgs&,
  dma_cmd: vk::CommandBuffer&,
  gfx_cmd: vk::CommandBuffer&,
  coverage: Coverage&,
) -> bool {
  let idx = frame.idx;
  let target .= out.targets[idx];
  let slot = frame.direct_slot as i64;
  dma_cmd = out.tex_dma_cmds[slot];
  if !out.tex_dma_valid[slot] {
    guard record_dma_texture_upload(dma_cmd, frame.src_buf, out.texture, out.query_pool, true) else { return false; }
    out.tex_dma_valid[slot] = true;
  }
  gfx_cmd = out.gfx_replay_cmds[idx];
  if !out.gfx_replay_valid[idx] {
    guard vk::reset_cmd(gfx_cmd) == vk::SUCCESS && vk::begin_reusable(gfx_cmd) == vk::SUCCESS else { return false; }
    out.gfx_replay_cov[idx] = record_gfx_scene(gfx_cmd, out.pipeline, out.texture, target, gfx_args);
    guard vk::end_commands(gfx_cmd) == vk::SUCCESS else { return false; }
    out.gfx_replay_valid[idx] = true;
  } else {
    out.replays += 1;
  }
  coverage = out.gfx_replay_cov[idx];
  return true;
}

// Submits a full-frame overlapped DMA texture upload + graphics composition pass.
fn submit_standalone_overlap(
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
    src_buf: frame.src_buf,
    upload_area: frame.upload_area,
    query_pool: out.query_pool,
    saved: 0,
    dma_overlapped: true,
    opaque_cover: opaque_cover,
  };
  var dma_cmd = out.dma_cmds[idx];
  var gfx_cmd = out.gfx_cmds[idx];

  if can_replay_overlap(out, frame, opaque_cover) {
    guard prepare_overlap_replay(out, frame, gfx_args, dma_cmd, gfx_cmd, result.coverage) else { return false; }
  } else {
    guard record_dma_texture_upload(dma_cmd, frame.src_buf, out.texture, out.query_pool, false) else { return false; }
    guard vk::reset_cmd(gfx_cmd) == vk::SUCCESS && vk::begin_commands(gfx_cmd) == vk::SUCCESS else { return false; }
    result.coverage = record_gfx_scene(gfx_cmd, out.pipeline, out.texture, target, gfx_args);
    guard vk::end_commands(gfx_cmd) == vk::SUCCESS else { return false; }
  }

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
  guard check_result("overlap dma submit", vk::submit_ex(device.dma, dma_sub)) &&
    check_result("overlap gfx submit", vk::submit_ex(device.queue, gfx_sub)) else { return false; }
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

// Computes clipped upload damage bounding box from the current surface's damage region.
fn surface_upload_area(
  prev: const scene::Snapshot&, next: const scene::Snapshot&, damage: const geom::Region&,
) -> geom::Rect {
  if !core::same_handle(prev.surface, next.surface) || next.commit <= prev.commit ||
    next.commit - prev.commit != 1 || damage.rect_count == 0 {
      return geom::Rect {};
  }

  let limits = geom::rect(0, 0, next.bounds.width, next.bounds.height);
  var left = limits.width;
  var top = limits.height;
  var right: i32 = 0;
  var bottom: i32 = 0;
  for i in damage.rect_count {
    let area = geom::intersect(geom::region_rect(damage, i), limits);
    if area.width <= 0 || area.height <= 0 { continue; }
    left = min(left, area.x);
    top = min(top, area.y);
    right = max(right, area.x + area.width);
    bottom = max(bottom, area.y + area.height);
  }
  if left >= right || top >= bottom { return geom::Rect {}; }
  if left == 0 && top == 0 && right == limits.width && bottom == limits.height { return geom::Rect {}; }
  return geom::rect(left, top, right - left, bottom - top);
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
  let restore_from = if !frame.is_clear && out.saved != 0 &&
    out.saved_epoch == out.epoch && frame.upload_area.width > 0 {
      out.restores += 1;
      out.saved
  } else {
    0
  };
  let use_overlap = device.dma != 0 && !frame.is_clear &&
    frame.src_buf != 0 && frame.upload_area.width == 0 && restore_from == 0;
  let opaque_cover = frame.covers_target && frame.img_format == core::ShmFormat.Xrgb8888;

  if use_overlap {
    guard submit_standalone_overlap(device, out, frame, opaque_cover, tracing, result) else { return false; }
  } else {
    let gfx_cmd = out.gfx_cmds[idx];
    let gfx_args = GfxSceneArgs {
      bounds: frame.snapshot.bounds,
      src_buf: frame.src_buf,
      upload_area: frame.upload_area,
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
    } else if frame.upload_area.width > 0 {
      (frame.upload_area.width as i64) * frame.upload_area.height * 4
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

  out.saved = 0;
  out.target_init[idx] = true;
  return true;
}

// Invalidates cached full-frame command recordings on texture or surface changes.
fn invalidate_replays(out: StandaloneOutput&) {
  out.epoch += 1;
  for i in 6 { out.replay_valid[i] = false; }
  for i in 2 { out.tex_dma_valid[i] = false; }
  for i in 3 { out.gfx_replay_valid[i] = false; }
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
