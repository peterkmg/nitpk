// Pipelined 4-band DMA texture uploads and bounded two-queue replay helpers.
namespace render;

import .record;
import native.vulkan;
import src.ds.handle;
import src.wayland.state;

namespace vk = vulkan;

const PIPE_BANDS: i64 = 4;

// Resolved transfer and graphics command buffers for an overlapped submission.
struct OverlapCmds {
  dma: vk::CommandBuffer = 0,
  gfx: vk::CommandBuffer = 0,
}

// Clears tracked sampled-texture ownership so stale or speculatively overwritten pixels are never reused.
inline fn clear_texture_identity(out: Renderer&) {
  out.tex_surface = ds::Handle {};
  out.tex_image = ds::Handle {};
  out.tex_commit = 0;
  out.tex_epoch = 0;
}

// Invalidates cached reusable command recordings without discarding the sampled texture state.
fn invalidate_command_caches(out: Renderer&) {
  for &target in out.targets {
    target.recorded = default<bool[2]>();
    target.dma_upload_recorded = default<bool[2]>();
    target.gfx_recorded = default<bool[2]>();
  }

  out.pipe_recorded = default<bool[2]>();
}

// Disarms pipelined band uploads and drains any unconsumed pre-submitted DMA bands using `WaitIdle`.
fn disarm_pipe_upload_with<WaitIdle>(device: const Device&, out: Renderer&, state: wayland::State&) -> bool {
  let pipe .= state.direct_slots.pipe;
  pipe.enabled = false;

  var failed = pipe.drain_failed || out.pipe_drain_failed || out.device_lost;
  if pipe.active || out.dma_unretired {
    let st = if device.dma != 0 { WaitIdle(device.dma) } else { vk::SUCCESS };
    if st == vk::SUCCESS || st == vk::ERROR_DEVICE_LOST {
      if st == vk::ERROR_DEVICE_LOST {
        let _ = check_result("pipe dma drain", st);
        out.device_lost = true;
        failed = true;
      }
      pipe.active = false;
      pipe.submitted = 0;
      pipe.slot_idx = -1;
      pipe.surface = ds::Handle {};
      pipe.aborted = false;
      out.dma_unretired = false;
    } else {
      let _ = check_result("pipe dma drain", st);
      out.dma_unretired = true;
      failed = true;
    }
    out.clear_texture_identity();
    out.query_dirty = true;
  } else if pipe.aborted {
    pipe.aborted = false;
    pipe.surface = ds::Handle {};
    out.clear_texture_identity();
    out.query_dirty = true;
  }

  if failed {
    pipe.drain_failed = true;
    out.pipe_drain_failed = true;
    state.direct_slots.enabled = false;
    out.clear_texture_identity();
    out.query_dirty = true;
    return false;
  }

  return true;
}

// Disarms pipelined band uploads and drains any unconsumed pre-submitted DMA bands.
//
// **Parameters**
//
// - `device`: Logical Vulkan device owning the transfer queue.
// - `out`: Renderer whose query and texture tracking are invalidated on drain.
// - `state`: Core state holding the shared `PipeUpload` hook.
//
// **Returns**
//
// `true` when no pending DMA work remains, `false` if waiting on the transfer queue failed.
fn disarm_pipe_upload(device: const Device&, out: Renderer&, state: wayland::State&) -> bool {
  return device.disarm_pipe_upload_with(out, state, vk::queue_wait_idle);
}

// Resolves speculative pipelined DMA ownership before layer reconciliation or texture reuse checks.
//
// **Parameters**
//
// - `device`: Logical Vulkan device.
// - `out`: Renderer entering `prepare_frame`.
// - `state`: Core state holding the shared `PipeUpload` hook and SHM images.
// - `frame`: Newly latched frame about to be prepared.
//
// **Returns**
//
// `true` on clean continuation or drain, `false` if draining pending DMA bands failed.
fn prepare_pipe_upload(
  device: const Device&,
  out: Renderer&,
  state: wayland::State&,
  frame: const Frame&,
) -> bool {
  let pipe .= state.direct_slots.pipe;
  pipe.enabled = false;

  if pipe.drain_failed || out.pipe_drain_failed || out.dma_unretired || out.device_lost {
    return device.disarm_pipe_upload(out, state);
  }

  if !pipe.active && !pipe.aborted { return true; }

  // speculative DMA wrote into `out.texture` (TRANSFER_DST); retained pixels are no longer valid
  out.clear_texture_identity();

  if pipe.aborted {
    return device.disarm_pipe_upload(out, state);
  }

  let can_keep = !frame.is_clear
    && out.layers.len == 0
    && out.pending().len == 1
    && !frame.snapshot.imported.is_set()
    && frame.snapshot.frame.caption == 0
    && frame.snapshot.surface.same_handle(pipe.surface);

  if can_keep {
    let img = state.contents.live_slot(frame.snapshot.image);
    if img
      && img.direct_slot >= 0
      && img.direct_slot == pipe.slot_idx
      && img.width == pipe.width
      && img.height == pipe.height
      && img.format == pipe.format {
        return true;
    }
  }

  return device.disarm_pipe_upload(out, state);
}

// Reports whether `out` has an idle ARGB sampled texture and coherent direct slots ready to arm.
fn can_arm_pipe_upload(device: const Device&, out: const Renderer&, state: const wayland::State&) -> bool {
  let tex_bytes = (out.texture.width as i64) * out.texture.height * 4;
  let query_blocked = out.query_pool != 0 && out.query_dirty;
  let ts_ok = out.query_pool == 0 || device.timestamps.calibrated;
  return out.ready
    && !out.submitted
    && !out.pipe_drain_failed
    && !out.dma_unretired
    && !out.device_lost
    && !state.direct_slots.pipe.drain_failed
    && !query_blocked
    && ts_ok
    && device.dma != 0
    && out.pipe_pool != 0
    && out.layers.len == 0
    && out.tex_surface.is_set()
    && out.tex_epoch == out.epoch
    && out.texture.image != 0
    && out.texture.format == wayland::ShmFormat.Argb8888
    && out.texture.height >= (PIPE_BANDS * 4) as u32
    && (out.texture.height % PIPE_BANDS) == 0
    && out.direct[0].buffer != 0
    && out.direct[1].buffer != 0
    && out.direct[0].capacity >= tex_bytes
    && out.direct[1].capacity >= tex_bytes
    && out.direct[0].coherent
    && out.direct[1].coherent;
}

// Pre-records reusable band DMA command buffers and arms pipelined upload for the next idle frame.
//
// **Parameters**
//
// - `device`: Logical Vulkan device owning the transfer queue and command pool.
// - `out`: Idle renderer with an allocated sampled ARGB texture and coherent direct slots.
// - `state`: Core state whose `PipeUpload` descriptor is armed on success.
fn arm_pipe_upload(device: const Device&, out: Renderer&, state: wayland::State&) {
  let pipe .= state.direct_slots.pipe;
  pipe.enabled = false;

  if !device.can_arm_pipe_upload(out, state) { return; }

  if out.pipe_w != out.texture.width
    || out.pipe_h != out.texture.height
    || out.pipe_format != out.texture.format {
      out.pipe_recorded = default<bool[2]>();
      out.pipe_w = out.texture.width;
      out.pipe_h = out.texture.height;
      out.pipe_format = out.texture.format;
  }

  for s in wayland::DIRECT_SLOT_COUNT {
    if out.pipe_recorded[s] { continue; }

    for b in PIPE_BANDS {
      let idx = s * wayland::PIPE_MAX_BANDS + b;
      if out.pipe_cmds[idx] == 0 {
        let st = vk::allocate_command_buffer(device.handle, out.pipe_pool, out.pipe_cmds[idx]);
        guard check_result("allocate pipe band cmd", st) else { return; }
      }

      let ok = record_dma_texture_band(
        out.pipe_cmds[idx],
        out.direct[s].buffer,
        out.texture,
        out.query_pool,
        b,
        PIPE_BANDS,
      );
      guard ok else { return; }
    }

    out.pipe_recorded[s] = true;
  }

  pipe.surface = out.tex_surface;
  pipe.bands = PIPE_BANDS as i32;
  pipe.width = out.texture.width as i32;
  pipe.height = out.texture.height as i32;
  pipe.format = out.texture.format;
  pipe.queue_token = device.dma;
  pipe.submit_fn = vk::pipe_submit_fn();
  pipe.wait_fn = vk::pipe_wait_fn();
  for i in 16 { pipe.cmds[i] = out.pipe_cmds[i]; }

  pipe.active = false;
  pipe.aborted = false;
  pipe.drain_failed = false;
  pipe.submitted = 0;
  pipe.slot_idx = -1;
  pipe.enabled = true;
}

// Validates whether pre-submitted DMA bands match `frame`, draining any mismatched or aborted state.
//
// **Parameters**
//
// - `device`: Logical Vulkan device.
// - `out`: Renderer preparing to submit `frame`.
// - `state`: Core state holding the `PipeUpload` hook.
// - `frame`: Latched frame about to be submitted.
// - `can_dma`: Whether `frame` will take the opaque direct-DMA shortcut instead of graphics.
//
// **Returns**
//
// `(hit, ok)` where `hit` is `true` when Bands `0..PIPE_BANDS-2` match `frame` and `ok` is `false`
// if draining mismatched or aborted DMA bands failed.
fn resolve_pipe_hit(
  device: const Device&,
  out: Renderer&,
  state: wayland::State&,
  frame: const Frame&,
  can_dma: bool,
) -> bool, bool {
  let pipe .= state.direct_slots.pipe;
  if pipe.drain_failed || out.pipe_drain_failed || out.dma_unretired || out.device_lost {
    return false, device.disarm_pipe_upload(out, state);
  }

  if pipe.aborted {
    return false, device.disarm_pipe_upload(out, state);
  }

  let query_ready = out.query_pool == 0 || !out.query_dirty;
  let hit = pipe.active
    && !can_dma
    && out.pending().len == 1
    && !frame.is_clear
    && frame.snapshot.surface.same_handle(pipe.surface)
    && frame.src_buf != 0
    && frame.direct_slot >= 0
    && frame.direct_slot == pipe.slot_idx
    && pipe.submitted == (PIPE_BANDS - 1) as i32
    && out.texture.width == pipe.width as u32
    && out.texture.height == pipe.height as u32
    && out.texture.format == pipe.format
    && frame.upload_area.width == 0
    && !frame.restore_saved_full
    && query_ready;

  if !hit {
    return false, device.disarm_pipe_upload(out, state);
  }

  pipe.enabled = false;
  return true, true;
}

// Reconciles `PipeUpload` ownership and `pipe_hits` accounting after paired graphics submission.
fn finish_pipe_submit(
  out: Renderer&,
  state: wayland::State&,
  frame: const Frame&,
  submitted: bool,
) {
  let pipe .= state.direct_slots.pipe;
  if !submitted && out.pipe_drain_failed {
    pipe.drain_failed = true;
    state.direct_slots.enabled = false;
    if out.dma_unretired { return; }
  }

  if !frame.pipe_hit { return; }

  pipe.active = false;
  pipe.submitted = 0;
  pipe.slot_idx = -1;
  pipe.surface = ds::Handle {};
  if submitted { out.pipe_hits += 1; }
}

// Reports whether `target` and `frame` qualify for reusable two-queue full-frame ARGB replay.
fn can_replay_overlap(target: const Target&, frame: const Frame&) -> bool {
  let b = frame.snapshot.bounds;
  return frame.direct_slot >= 0
    && frame.img_format == wayland::ShmFormat.Argb8888
    && frame.covers_target
    && b.x == 0
    && b.y == 0
    && b.width == target.width as i32
    && b.height == target.height as i32
    && frame.snapshot.mapping.identity_sampling(frame.snapshot.pixels)
    && target.memory != 0
    && target.layout == vk::LAYOUT_COLOR_ATTACHMENT
    && target.history.revision != 0
    && target.full_target_dirty();
}

// Ensures the non-pipelined reusable DMA upload buffer for `(target, rslot)` is recorded.
fn prepare_replay_dma_cmd(
  device: const Device&,
  out: Renderer&,
  target: Target&,
  frame: const Frame&,
  rslot: i64,
  dma_cmd: vk::CommandBuffer&,
) -> bool {
  if frame.pipe_hit {
    dma_cmd = out.pipe_cmds[rslot * wayland::PIPE_MAX_BANDS + (PIPE_BANDS - 1)];
    return true;
  }

  if target.dma_upload_replay[rslot] == 0 {
    let st = vk::allocate_command_buffer(device.handle, out.replay_pool, target.dma_upload_replay[rslot]);
    guard check_result("allocate dma upload replay", st) else { return false; }
  }

  dma_cmd = target.dma_upload_replay[rslot];
  if target.dma_upload_recorded[rslot] && target.dma_upload_source[rslot] == frame.src_buf {
    return true;
  }

  target.dma_upload_recorded[rslot] = false;
  guard record_dma_texture_upload(dma_cmd, frame.src_buf, out.texture, out.query_pool, true) else {
    return false;
  }

  target.dma_upload_source[rslot] = frame.src_buf;
  target.dma_upload_recorded[rslot] = true;

  return true;
}

// Prepares reusable or dynamic DMA and graphics command buffers for an overlapped ARGB pass.
//
// **Parameters**
//
// - `device`: Logical Vulkan device.
// - `out`: Renderer owning pools, texture, pipeline, and targets.
// - `frame`: Frame being submitted.
// - `gfx_args`: Graphics scene recording parameters.
// - `cmds`: Populated with the transfer and graphics command buffers to submit.
// - `coverage`: Populated with cleared and drawn pixel counts.
//
// **Returns**
//
// `true` when both command buffers are ready for queue submission, `false` on allocation or recording failure.
fn prepare_overlap_cmds(
  device: const Device&,
  out: Renderer&,
  frame: const Frame&,
  gfx_args: const GfxSceneArgs&,
  cmds: OverlapCmds&,
  coverage: Coverage&,
) -> bool {
  let target .= out.targets[frame.idx];
  cmds = OverlapCmds { dma: out.dma_cmd, gfx: out.gfx_cmd };

  if !can_replay_overlap(target, frame) {
    if frame.pipe_hit {
      let rslot = frame.direct_slot as i64;
      cmds.dma = out.pipe_cmds[rslot * wayland::PIPE_MAX_BANDS + (PIPE_BANDS - 1)];
    } else {
      let dma_rst = out.dma_cmd_dirty;
      out.dma_cmd_dirty = true;
      let dma_ok = record_dma_texture_upload(cmds.dma, frame.src_buf, out.texture, out.query_pool, false, dma_rst);
      guard dma_ok else { return false; }
    }

    guard out.begin_gfx_cmd() else { return false; }
    coverage = record_gfx_scene(cmds.gfx, out.pipeline, out.texture, target, out.clear_color, gfx_args);
    return vk::end_commands(cmds.gfx) == vk::SUCCESS;
  }

  let rslot = frame.direct_slot as i64;
  guard device.prepare_replay_dma_cmd(out, target, frame, rslot, cmds.dma) else { return false; }

  if target.gfx_replay[rslot] == 0 {
    let st = vk::allocate_command_buffer(device.handle, out.gfx_replay_pool, target.gfx_replay[rslot]);
    guard check_result("allocate gfx replay", st) else { return false; }
  }

  cmds.gfx = target.gfx_replay[rslot];

  var clear_same = true;
  for i in 4 {
    if target.gfx_clear[i] != out.clear_color[i] { clear_same = false; }
  }
  if !clear_same { target.gfx_recorded = default<bool[2]>(); }

  if target.gfx_recorded[rslot] && target.gfx_source[rslot] == frame.src_buf {
    target.gfx_hits += 1;
    out.replays += 1;
    let pixels = (target.width as i64) * target.height;
    coverage = Coverage { cleared: pixels, drawn: pixels };
    return true;
  }

  target.gfx_recorded[rslot] = false;
  guard vk::reset_cmd(cmds.gfx) == vk::SUCCESS && vk::begin_reusable(cmds.gfx) == vk::SUCCESS else {
    return false;
  }

  coverage = record_gfx_scene(cmds.gfx, out.pipeline, out.texture, target, out.clear_color, gfx_args);
  guard vk::end_commands(cmds.gfx) == vk::SUCCESS else { return false; }

  target.gfx_clear = out.clear_color;
  target.gfx_source[rslot] = frame.src_buf;
  target.gfx_recorded[rslot] = true;

  return true;
}
