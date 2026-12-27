// Frame-owned parameters for stacked draws in the existing color pass.
namespace render;

import .staging;
import native.vulkan;
import src.geom.geom;
import src.scene.damage;

namespace vk = vulkan;

// Opacity multiplies premultiplied RGBA. Radius is measured in output pixels.
struct Effect {
  opacity: f32 = 1.0,
  radius: f32 = 0.0,
}

// The single in-flight frame keeps the mapped storage and pipeline live through retirement.
struct Effects {
  pipeline: QuadPipeline = QuadPipeline {},
  staging: DirectStaging = DirectStaging {},
  address: u64 = 0,
}

fn close_effects(device: const Device&, effects: Effects&) {
  device.close_direct_staging(effects.staging);
  device.close_pipeline(effects.pipeline);
  effects.address = 0;
}

fn reserve_effects(device: const Device&, effects: Effects&, format: i32, count: i64) -> bool {
  guard device.buffer_address && count > 0 && count <= 65536 else { return false; }

  if effects.pipeline.handle == 0 {
    guard device.open_pipeline(effects.pipeline, format, true) else { return false; }
  }

  let bytes = count * 32;
  if effects.staging.capacity >= bytes { return true; }

  var next = DirectStaging {};
  guard device.open_direct_staging(bytes, next, true) else { return false; }

  let address = vk::buffer_address(device.handle, next.buffer);

  guard address != 0 && address % 16 == 0 && next.mapped % 16 == 0 else {
    device.close_direct_staging(next);
    return false;
  }

  device.close_direct_staging(effects.staging);
  effects.staging = next;
  effects.address = address;

  return true;
}

// Stage parameters after preparing a stack and before submitting its single frame.
//
// **Parameters**
//
// - `device` — Device with buffer addresses enabled.
// - `out` — Prepared stack with no outstanding reader.
// - `styles` — One style per quad in paint order.
//
// **Returns**
//
// True when the current frame can draw the effect, false for invalid input or setup failure.
fn stage_effects(device: const Device&, out: Renderer&, styles: const Effect[:]) -> bool {
  guard !out.submitted
    && out.pending().len > 1
    && out.pending().len == out.layers.len
    && out.quads.len >= out.pending().len else { return false; }
  guard styles.len == out.quads.len && out.effects.pipeline.parameters == 0 else { return false; }

  for style in styles {
    guard style.opacity >= 0.0 && style.opacity <= 1.0 && style.radius >= 0.0 && style.radius <= 65536.0 else {
      return false;
    }
  }

  let fx .= out.effects;
  guard device.reserve_effects(fx, out.format, styles.len) else { return false; }

  for style, i in styles {
    let rect = out.quads[i].bounds;
    let data: f32[8] = [
      rect.x, rect.y, rect.width, rect.height,
      style.opacity, style.radius, 0.0, 0.0,
    ];
    vk::write_effect(fx.staging.mapped, (i as u64) * 32, data[0]);
  }

  if !fx.staging.coherent {
    guard vk::flush_memory(device.handle, fx.staging.memory) == vk::SUCCESS else { return false; }
  }

  out.damage_effects(styles);
  fx.pipeline.parameters = fx.address;
  return true;
}

// Scene damage already accounts for motion, restacking and removal.
fn damage_effects(out: Renderer&, styles: const Effect[:]) {
  let stacked = out.layers.len > 0;
  let count = if stacked { out.quads.len } else { out.pending().len };
  for i in count {
    let prev = if i < out.styles.len { out.styles[i] } else { Effect {} };
    let next = if i < styles.len { styles[i] } else { Effect {} };
    if prev.opacity == next.opacity && prev.radius == next.radius { continue; }

    let bounds = if stacked { out.quads[i].bounds } else { out.pending()[i].bounds };
    for &target in out.targets {
      let extent = geom::Rect { width: target.width as i32, height: target.height as i32 };
      target.history.damage_rect(extent, bounds, geom::apply_region_rect);
    }
  }

  out.styles.clear();
  for style in styles { out.styles.push(style); }
}
