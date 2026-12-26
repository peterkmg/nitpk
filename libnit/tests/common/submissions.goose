// Rotating test targets with independent submission, staging and sampled image lifetimes.
namespace vk_fixture;

import .upload;
import src.geom.geom;
import src.render.texture;
import src.scene.latch;

namespace vk = vulkan;

const FRAME_SLOTS: i64 = 2;
const RECHECK_INTERVAL_NS: i64 = 1_000_000;
const MAX_RECHECK_NS: i64 = 0x7FFFFFFFFFFFFFFF;

// Shared by outstanding draws of the same private image on one graphics queue.
struct Sample {
  image: ds::Handle = ds::Handle {},
  texture: render::Texture = render::Texture {},
  readers: i64 = 0,
}

// One immutable scene and its resources until the corresponding fence signals.
struct Submission {
  id: u64 = 0,
  latch: u64 = 0,
  snapshot: scene::Snapshot = scene::Snapshot {},
  sample: i64 = -1,
  upload: Upload = Upload {},
}

// Reusable only after the submission releases this target and its command storage.
struct FrameSlot {
  target: render::Target = render::Target {},
  pool: vk::CommandPool = 0,
  cmd: vk::CommandBuffer = 0,
  fence: vk::Fence = 0,
  pending: Submission = Submission {},
}

// Fixed storage for one output. The last revision is a comparison key with no pixel ownership.
struct Offscreen {
  pipeline: render::QuadPipeline = render::QuadPipeline {},
  slots: FrameSlot[FRAME_SLOTS] = default<FrameSlot[FRAME_SLOTS]>(),
  samples: Sample[FRAME_SLOTS] = default<Sample[FRAME_SLOTS]>(),
  last: scene::Snapshot = scene::Snapshot {},
  latched: u64 = 0,
  submitted: u64 = 0,
  retired: u64 = 0,
  next_slot: i64 = 0,
}

enum Redraw {
  Unchanged,
  Busy,
  Submitted,
  Failed,
}

enum Retirement {
  Stale,
  Pending,
  Retired,
  Failed,
}

// Constructs all reusable resources before accepting the first scene.
//
// **Parameters**
//
// - `device` — Open graphics device.
// - `out` — Empty output bound to this device until close.
// - `width` — Physical target width.
// - `height` — Physical target height.
//
// **Returns**
//
// `true` when every slot is ready.
// `false` for occupied output or setup failure, rolling back partial construction.
fn open_offscreen(device: const render::Device&, out: Offscreen&, width: u32, height: u32) -> bool {
  guard device.open_pipeline(out.pipeline) else { return false; }

  let handle = device.handle;
  for &slot in out.slots {
    let ready = device.open_target(slot.target, width, height)
      && render::check_result("vkCreateCommandPool", vk::create_command_pool(handle, device.family, slot.pool))
      && render::check_result("vkAllocateCommandBuffers", vk::allocate_command_buffer(handle, slot.pool, slot.cmd))
      && render::check_result("vkCreateFence", vk::create_fence(handle, slot.fence));

    // roll back the pipeline and all previously created slots on partial setup failure
    guard ready else {
      device.destroy_slots(out);
      return false;
    }
  }

  return true;
}

// Destroys an idle output, preserving serials across reopen to reject delayed completions.
//
// **Parameters**
//
// - `device` — Allocating device.
// - `out` — Partial or drained output.
fn destroy_slots(device: const render::Device&, out: Offscreen&) {
  for &slot in out.slots {
    vk::destroy_command_pool(device.handle, slot.pool);
    vk::destroy_fence(device.handle, slot.fence);
    device.close_target(slot.target);
    slot = FrameSlot {};
  }

  device.close_pipeline(out.pipeline);
  out.last = scene::Snapshot {};
  out.next_slot = 0;
}

// Acquires a sampled image, staging only its first upload on this queue.
//
// **Parameters**
//
// - `device` — Graphics device.
// - `state` — Private pixel storage.
// - `out` — Bounded texture owners.
// - `frame` — Latched scene receiving one reader and any new staging bytes.
//
// **Returns**
//
// `true` when a sample is ready to record.
// `false` for exhausted storage or a failed upload preparation.
fn acquire_sample(device: const render::Device&, state: wayland::State&, out: Offscreen&, frame: Submission&) -> bool {
  let image = frame.snapshot.image;
  var free: i64 = -1;
  for &sample, i in out.samples {
    if sample.readers == 0 {
      free = i;
    } else if sample.image.same_handle(image) {
      sample.readers += 1;
      frame.sample = i;
      return true;
    }
  }

  guard free >= 0 else { return false; }
  let sample .= out.samples[free];
  let pixels = state.view_shm_image(image);
  guard device.prepare_texture(out.pipeline, pixels, sample.texture, frame.upload) else { return false; }

  sample.image = image;
  sample.readers = 1;
  frame.sample = free;
  return true;
}

// Drops the exact reader acquired at latch, without resolving any protocol object.
//
// **Parameters**
//
// - `device` — Allocating device.
// - `state` — Private image owner, possibly with no clients left.
// - `samples` — Shared texture owners.
// - `frame` — Unsubmitted or completed scene, consumed once.
fn release_submission(device: const render::Device&, state: wayland::State&, samples: Sample[:], frame: Submission&) {
  if frame.upload.buffer != 0 { device.close_upload(frame.upload); }

  if frame.sample >= 0 {
    let sample .= samples[frame.sample];
    sample.readers -= 1;
    if sample.readers == 0 {
      device.close_texture(sample.texture);
      sample.image = ds::Handle {};
    }
  }

  state.release_shm_image(frame.snapshot.image);
  frame = Submission {};
}

// Records the upload and one damage-aware color pass into a retired slot.
//
// **Parameters**
//
// - `device` — Graphics device.
// - `slot` — Available command buffer and target.
// - `pipeline` — Shared textured quad pipeline.
// - `texture` — Acquired sample.
// - `frame` — Immutable scene and possible first upload.
//
// **Returns**
//
// `true` when the recording and fence are ready for submission.
// `false` on a reset or recording error.
fn record_redraw(
  device: const render::Device&,
  slot: const FrameSlot&,
  pipeline: const render::QuadPipeline&,
  texture: const render::Texture&,
  frame: const Submission&,
) -> bool {
  let cmd = slot.cmd;
  guard render::check_result("vkResetCommandPool", vk::reset_commands(device.handle, slot.pool)) else { return false; }
  guard render::check_result("vkBeginCommandBuffer", vk::begin_commands(cmd)) else { return false; }

  if frame.upload.buffer != 0 { record_upload(cmd, texture, frame.upload); }

  let black: f32[4] = [0.0, 0.0, 0.0, 1.0];
  let bounds = frame.snapshot.bounds;
  let quads = [render::Quad {
    descriptor: texture.descriptor,
    bounds: bounds,
    clip: bounds,
    sample: render::sample_rect(frame.snapshot),
    transform: frame.snapshot.mapping.transform,
  }];
  render::composite(cmd, pipeline, slot.target, black, quads, render::CompositeOptions {
    redraw: slot.target.redraw_mode(),
    ..
  });

  return render::check_result("vkEndCommandBuffer", vk::end_commands(cmd))
    && render::check_result("vkResetFences", vk::reset_fence(device.handle, slot.fence));
}

// Latches only when capacity exists. Publish the new revision only after queue acceptance.
//
// **Parameters**
//
// - `device` — Graphics queue owner.
// - `state` — Protocol state supplying the latest committed image.
// - `out` — Output whose slots and samples belong to this queue.
// - `surface` — Selected surface generation.
// - `Submit` — Queue submission operation with the signature of vk::submit.
//
// **Returns**
//
// `Submitted` after transferring all uses to the slot.
// `Busy` if both slots are occupied, leaving current content pending.
// `Unchanged` if no new visible content is available.
// `Failed` on serial exhaustion, preparation, recording or submission failure.
fn redraw<Submit>(
  device: const render::Device&,
  state: wayland::State&,
  out: Offscreen&,
  surface: ds::Handle,
) -> Redraw {
  guard out.pipeline.handle != 0 && out.latched < 0xFFFFFFFFFFFFFFFF else { return Redraw.Failed; }

  for offset in FRAME_SLOTS {
    let index = (out.next_slot + offset) % FRAME_SLOTS;
    if out.slots[index].pending.id != 0 { continue; }

    let snapshot = scene::latch(state, surface, out.last);
    if !snapshot.image.is_set() { return Redraw.Unchanged; }

    out.latched += 1;
    var frame = Submission { latch: out.latched, snapshot: snapshot, .. };

    // release provisional texture, upload, and image references if any step fails before submit
    defer if frame.id == 0 { device.release_submission(state, out.samples, frame); }

    guard device.acquire_sample(state, out, frame) else { return Redraw.Failed; }

    // changes accumulate even on busy images. A rejected submit can only widen a retry.
    let current = state.surfaces.live_slot(surface);
    guard current else { return Redraw.Failed; }

    let damage .= current.current.damage;
    for &other in out.slots {
      let extent = geom::Rect { width: other.target.width as i32, height: other.target.height as i32 };
      other.target.history.damage_surface(extent, out.last, snapshot, damage);
    }

    let slot .= out.slots[index];
    let texture .= out.samples[frame.sample].texture;
    guard device.record_redraw(slot, out.pipeline, texture, frame) else { return Redraw.Failed; }

    let result = Submit(device.queue, slot.cmd, slot.fence, 0);
    guard render::check_result("vkQueueSubmit2", result) else { return Redraw.Failed; }

    out.submitted += 1;
    frame.id = out.submitted;
    slot.pending = frame;
    slot.target.history.reset_history(frame.id);
    out.last = snapshot;
    out.next_slot = (index + 1) % FRAME_SLOTS;
    return Redraw.Submitted;
  }

  return Redraw.Busy;
}

// Checks the original submission before touching a potentially reused fence.
//
// **Parameters**
//
// - `device` — Graphics device.
// - `state` — Owner of retained pixels.
// - `out` — Output on which the ID was issued.
// - `id` — Submission serial, independent of all client and slot indices.
// - `timeout` — Zero during dispatch. Only shutdown may wait.
//
// **Returns**
//
// `Stale` for an unknown or consumed serial.
// `Pending` when the fence has not signaled.
// `Retired` after dropping all uses exactly once.
// `Failed` on driver failure, retaining unproven uses.
fn retire_submission(
  device: const render::Device&,
  state: wayland::State&,
  out: Offscreen&,
  id: u64,
  timeout: u64,
) -> Retirement {
  for &slot in out.slots {
    if id == 0 || slot.pending.id != id { continue; }

    let status = vk::wait_fence(device.handle, slot.fence, timeout);
    if status == vk::TIMEOUT { return Retirement.Pending; }
    guard render::check_result("render fence", status) else { return Retirement.Failed; }

    device.release_submission(state, out.samples, slot.pending);
    out.retired += 1;
    return Retirement.Retired;
  }

  return Retirement.Stale;
}

// Checks outstanding fences when due, submits the latest eligible revision, and arms the next check.
//
// **Parameters**
//
// - `device` — Graphics device owning the offscreen output.
// - `state` — Committed images and retained submission references.
// - `out` — Offscreen output owning slots and shared samples.
// - `surface` — Selected surface generation.
// - `now` — Current monotonic timestamp in nanoseconds.
// - `recheck_ns` — Neutral recheck deadline owned by the caller's event loop.
// - `Submit` — Queue submission operation with the signature of vk::submit.
//
// **Returns**
//
// `true` for normal progress, backpressure or no work.
// `false` on a driver or submission failure.
fn service_offscreen<Submit>(
  device: const render::Device&,
  state: wayland::State&,
  out: Offscreen&,
  surface: ds::Handle,
  now: i64,
  recheck_ns: i64&,
) -> bool {
  if recheck_ns != 0 && now >= recheck_ns {
    for i in FRAME_SLOTS {
      let id = out.slots[i].pending.id;
      if id == 0 { continue; }

      let result = device.retire_submission(state, out, id, 0);
      guard result != Retirement.Failed else { return false; }
    }

    recheck_ns = 0;
  }

  let result = device.redraw(state, out, surface, Submit);
  guard result != Redraw.Failed else { return false; }

  // client traffic must never push back an already armed check
  if out.submitted != out.retired && recheck_ns == 0 {
    recheck_ns = if now > MAX_RECHECK_NS - RECHECK_INTERVAL_NS {
      MAX_RECHECK_NS
    } else {
      now + RECHECK_INTERVAL_NS
    };
  }

  return true;
}

// Drains accepted work before destroying its targets and shared pipeline.
//
// **Parameters**
//
// - `device` — Allocating device.
// - `state` — Private pixel owner, still alive during shutdown.
// - `out` — Output to drain and close.
//
// **Returns**
//
// `true` on clean shutdown.
// `false` if completion could not be established, preserving outstanding resources.
fn close_offscreen(device: const render::Device&, state: wayland::State&, out: Offscreen&) -> bool {
  for i in FRAME_SLOTS {
    let id = out.slots[i].pending.id;
    if id == 0 { continue; }

    // preserve outstanding resources when fence completion cannot be proven
    guard device.retire_submission(state, out, id, vk::WAIT_FOREVER) == Retirement.Retired else { return false; }
  }

  device.destroy_slots(out);
  return true;
}
