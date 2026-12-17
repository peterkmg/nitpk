// Target generations and the renderer's private direct slot pool.
namespace render;

import .record;
import src.core.state;
import src.scene.damage;

namespace vk = vulkan;

// Resize direct staging slots at a retirement boundary, materializing surviving images before replacing slots.
fn grow_slots(device: const Device&, out: Renderer&, state: core::State&, width: u32, height: u32) -> bool {
  let slot_bytes = (width as i64) * height * 4;
  let cap = out.direct[0].capacity;
  let need_grow = slot_bytes <= core::DIRECT_MAX_BYTES && slot_bytes > cap;
  let need_shrink = slot_bytes <= core::DIRECT_MAX_BYTES && cap > 0 &&
    ((cap > FALLBACK_RETAIN_MAX_BYTES && slot_bytes < cap) || slot_bytes * 2 <= cap);
  if need_grow || need_shrink {
    core::detach_direct_shm_images(state);
    state.direct_slots.enabled = false;
    for i in core::DIRECT_SLOT_COUNT {
      state.direct_slots.slots[i] = core::DirectSlot {};
      close_direct_staging(device, out.direct[i]);
    }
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

  return true;
}

// Every generation has a single attachment format and independent per-image damage.
struct TargetSet {
  generation: u64,
  count: i64,
  width: u32,
  height: u32,
  format: i32,
}

// Release owned images and drop only the damage for borrowed views.
fn release_targets(device: const Device&, out: Renderer&) {
  for &target in out.targets {
    if target.memory != 0 { close_target(device, target); } else { scene::reset_history(target.history, 0); }
  }
  out.targets.clear();
  out.saved = 0;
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
fn configure_targets(device: const Device&, out: Renderer&, state: core::State&, config: TargetSet) -> bool {
  guard !out.submitted && config.count > 0 && config.generation > 0 && config.generation >= out.out_gen &&
    config.width > 0 && config.height > 0 && config.width <= device.max_width &&
    config.height <= device.max_height else { return false; }

  if config.generation == out.out_gen && out.active {
    return out.targets.len == config.count && out.format == config.format &&
      out.targets[0].width == config.width && out.targets[0].height == config.height;
  }

  if !out.active {
    guard open_renderer(device, out, state, config.format) else { return false; }
  } else {
    release_targets(device, out);
    // a resize discards output images but leaves the sampled source valid
    if config.format != out.format {
      invalidate_replays(out);
      close_layers(device, out);
      close_texture(device, out.texture);
      close_pipeline(device, out.pipeline);
      guard open_pipeline(device, out.pipeline, config.format) else { return false; }
      out.format = config.format;
    }
  }

  guard grow_slots(device, out, state, config.width, config.height) else {
    close_renderer(device, out, -1, state);
    return false;
  }
  out.targets.resize(config.count, Target {
    width: config.width,
    height: config.height,
    ..
  });
  out.out_gen = config.generation;
  return true;
}
