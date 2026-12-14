// Current sampled content and per-image repair on a single nested output.
namespace render;

import os;

import .texture;
import src.geom.geom;
import src.scene.latch;

namespace vk = vulkan;

// The texture outlives its upload and remains available across resizes.
struct Composition {
  pipeline: QuadPipeline = QuadPipeline {},
  format: i32 = 0,
  texture: Texture = Texture {},
  upload: Upload = Upload {},
  current: scene::Snapshot = scene::Snapshot {},
  serial: u64 = 0,
}

// Selects the pipeline for a retired or newly configured swapchain.
//
// **Parameters**
//
// - `device` — Present-capable device.
// - `content` — Current content, including any retained sample.
// - `format` — New swapchain attachment format.
//
// **Returns**
//
// `true` for a compatible pipeline and descriptor.
// `false` on construction failure.
fn configure_pipeline(device: const Device&, content: Composition&, format: i32) -> bool {
  if content.format == format { return true; }

  let pipeline .= content.pipeline;
  if pipeline.handle != 0 { close_pipeline(device, pipeline); }
  guard open_pipeline(device, pipeline, format) else { return false; }
  content.format = format;

  // the new layout is identically defined, but the sampler has changed
  let texture .= content.texture;
  if texture.descriptor != 0 {
    vk::write_sampler(device.handle, texture.descriptor, pipeline.sampler, texture.view, vk::LAYOUT_SHADER_READ);
  }
  return true;
}

// Replaces retired content and accumulates the change on every target.
//
// **Parameters**
//
// - `device` — Graphics device.
// - `content` — Retired scene retaining its last texture.
// - `targets` — Swapchain images with independent damage histories.
// - `update` — Immutable child pixels, or an empty scene on unmap.
//
// **Returns**
//
// `true` once the update is ready to record.
// `false` if staging or texture construction failed.
fn update_scene(
  device: const Device&, content: Composition&, targets: Target[:], update: const scene::Update&,
) -> bool {
  let next = update.snapshot;
  let bounds = next.bounds;

  if !core::same_handle(content.current.image, next.image) {
    close_texture(device, content.texture);
    if core::is_set(next.image) {
      let pixels = core::PixelView {
        valid: true,
        width: bounds.width,
        height: bounds.height,
        format: update.format,
        stride: bounds.width * 4,
        bytes: update.bytes[..],
      };

      guard prepare_texture(device, content.pipeline, pixels, content.texture, content.upload) else { return false; }
    }
  }

  for &target in targets {
    if update.full {
      scene::reset_history(target.history, 0);
      continue;
    }

    let extent = geom::rect(0, 0, target.width as i32, target.height as i32);
    scene::damage_surface(target.history, extent, content.current, next, update.damage);
  }

  content.current = next;
  return true;
}

// Records the first upload and repairs only the acquired image's stale pixels.
//
// **Parameters**
//
// - `cmd` — Recording command buffer.
// - `content` — Current scene and optional staging buffer.
// - `target` — Acquired image after its acquire fence.
//
// **Returns**
//
// Logical clear and draw counts, both zero for an unchanged image.
fn record_scene(cmd: vk::CommandBuffer, content: const Composition&, target: const Target&) -> Coverage {
  if content.upload.buffer != 0 { record_upload(cmd, content.texture, content.upload); }

  let layout = vk::LAYOUT_COLOR_ATTACHMENT;
  if target.history.revision != 0 && target.history.dirty.rect_count == 0 { return Coverage {}; }

  let black: f32[4] = [0.0, 0.0, 0.0, 1.0];
  let bounds = content.current.bounds;
  var quads: Quad[..1] = [];

  if content.texture.descriptor != 0 {
    quads.push(Quad {
      descriptor: content.texture.descriptor,
      bounds: bounds,
      clip: bounds
    });
  }

  let coverage = composite(cmd, content.pipeline, target, black, quads);
  vk::image_barrier(cmd, target.image, layout, vk::LAYOUT_PRESENT, vk::COLOR_WRITE, vk::UNUSED);
  return coverage;
}

// Correlates the accepted command buffer with the latch and image history.
//
// **Parameters**
//
// - `content` — Newly submitted scene.
// - `prev` — Last submission on this particular image.
// - `index` — Acquired image index.
// - `coverage` — Recorded work in logical pixels.
fn log_submit(content: const Composition&, prev: u64, index: u32, coverage: Coverage) {
  guard log::enabled(log::Level.Debug);
  var line = log::begin(log::Level.Debug, "nested");
  log::text(line, "submit");
  log::kv_u64(line, "frame", content.serial);
  log::kv_u64(line, "commit", content.current.commit);
  log::kv_u64(line, "image", index);
  log::kv_u64(line, "prev", prev);
  log::kv_i64(line, "cleared", coverage.cleared);
  log::kv_i64(line, "drawn", coverage.drawn);
  log::kv_i64(line, "at_ns", clock_ns());
  let bytes = if content.upload.buffer == 0 { 0 } else { (content.texture.width as i64) * content.texture.height * 4 };
  log::kv_i64(line, "upload", bytes);
  log::finish(line);
}
