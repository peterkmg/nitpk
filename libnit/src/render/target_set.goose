// Target generations and the renderer's private direct slot pool.
namespace render;

import .record;
import src.scene.damage;
import src.wayland.state;

namespace vk = vulkan;

// Every generation has a single attachment format and independent per-image damage.
struct TargetSet {
  generation: u64,
  count: i64,
  width: u32,
  height: u32,
  format: i32,
}

// Resize direct staging slots at a retirement boundary, materializing surviving images before replacing slots.
fn grow_slots(device: const Device&, out: Renderer&, state: wayland::State&, width: u32, height: u32) -> bool {
  let slot_bytes = (width as i64) * height * 4;
  let cap = out.direct[0].capacity;
  let need_grow = slot_bytes <= wayland::DIRECT_MAX_BYTES && slot_bytes > cap;
  let need_shrink = slot_bytes <= wayland::DIRECT_MAX_BYTES
    && cap > 0
    && ((cap > FALLBACK_RETAIN_MAX_BYTES && slot_bytes < cap) || slot_bytes * 2 <= cap);

  if need_grow || need_shrink {
    guard device.disarm_pipe_upload(out, state) else { return false; }
    out.invalidate_command_caches();
    state.detach_direct_shm_images();
    state.direct_slots.enabled = false;

    for i in wayland::DIRECT_SLOT_COUNT {
      state.direct_slots.slots[i] = wayland::DirectSlot {};
      device.close_direct_staging(out.direct[i]);
    }

    for i in wayland::DIRECT_SLOT_COUNT {
      guard device.open_direct_staging(slot_bytes, out.direct[i]) else { return false; }

      state.direct_slots.slots[i] = wayland::DirectSlot {
        addr: out.direct[i].mapped,
        capacity: out.direct[i].capacity,
        ..
      };
    }

    state.direct_slots.enabled = true;
  }

  return true;
}

// Release owned images and drop only the damage for borrowed views.
fn release_targets(device: const Device&, out: Renderer&) {
  for &target in out.targets {
    if target.memory != 0 {
      device.close_target(target);
    } else {
      target.history.reset_history(0);
    }
  }

  out.targets.clear();
  out.saved = 0;
}

// Validates target generation monotonicity, positive counts, and device extent limits.
fn valid_target_set(device: const Device&, out: Renderer&, config: TargetSet) -> bool {
  let valid_gen = config.count > 0 && config.generation > 0 && config.generation >= out.out_gen;
  let valid_extent = config.width > 0
    && config.height > 0
    && config.width <= device.max_width
    && config.height <= device.max_height;

  return !out.submitted && valid_gen && valid_extent;
}

// Rebuilds format-dependent caches and the graphics pipeline when a new swapchain format arrives.
fn reconfigure_target_format(device: const Device&, out: Renderer&, format: i32) -> bool {
  out.invalidate_replays();
  device.close_effects(out.effects);
  device.close_layers(out);
  device.close_texture(out.texture);
  device.clear_spares(out.spares);
  device.close_pipeline(out.pipeline);

  guard device.open_pipeline(out.pipeline, format) else { return false; }

  out.format = format;

  return true;
}

// Recreates per-target replay pools after target destruction so command buffers stay bounded.
fn reset_target_replay_pools(device: const Device&, out: Renderer&) -> bool {
  if out.gfx_replay_pool != 0 {
    vk::destroy_command_pool(device.handle, out.gfx_replay_pool);
    out.gfx_replay_pool = 0;
    let st = vk::create_resettable_pool(device.handle, device.family, out.gfx_replay_pool);
    guard check_result("vkCreateResettablePool", st) else { return false; }
  }

  if device.dma != 0 && out.replay_pool != 0 {
    vk::destroy_command_pool(device.handle, out.replay_pool);
    out.replay_pool = 0;
    let st = vk::create_resettable_pool(device.handle, device.transfer, out.replay_pool);
    guard check_result("vkCreateResettablePool", st) else { return false; }
  }

  return true;
}

// Installs a new target generation without carrying image history across replacements.
//
// **Parameters**
//
// - `device` — Device used by all targets.
// - `out` — Empty or retired renderer.
// - `state` — Source images that may still use the old slots.
// - `config` — Identity, image count, extent and format.
//
// **Returns**
//
// True for a compatible generation, false for stale or invalid targets or failed allocation.
fn configure_targets(device: const Device&, out: Renderer&, state: wayland::State&, config: TargetSet) -> bool {
  guard device.valid_target_set(out, config) else { return false; }

  if config.generation == out.out_gen && out.active {
    return out.targets.len == config.count
      && out.format == config.format
      && out.targets[0].width == config.width
      && out.targets[0].height == config.height;
  }

  if !out.active {
    if !device.open_renderer(out, state, config.format) { return false; }
  } else {
    guard device.disarm_pipe_upload(out, state) else { return false; }
    device.release_targets(out);
    guard device.reset_target_replay_pools(out) else { return false; }
    // a resize discards output images but leaves the sampled source valid
    if config.format != out.format && !device.reconfigure_target_format(out, config.format) { return false; }
  }

  guard device.grow_slots(out, state, config.width, config.height) else {
    device.close_renderer(out, -1, state);
    return false;
  }

  out.targets.resize(config.count, Target { width: config.width, height: config.height, .. });
  out.out_gen = config.generation;

  return true;
}
