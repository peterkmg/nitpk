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
  last_tex_close_ns: i64 = 0,
  last_tex_alloc_ns: i64 = 0,
  last_stage_ns: i64 = 0,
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
  let tracing = log::frame_trace_enabled();

  if tracing {
    content.last_tex_close_ns = 0;
    content.last_tex_alloc_ns = 0;
    content.last_stage_ns = 0;
  }

  if !core::same_handle(content.current.image, next.image) {
    let close0 = if tracing { clock_ns() } else { 0 };
    close_texture(device, content.texture);
    if !core::is_set(next.image) { close_upload(device, content.upload); }
    if tracing { content.last_tex_close_ns = clock_ns() - close0; }

    if core::is_set(next.image) {
      let pixels = core::PixelView {
        valid: true,
        width: next.pixels.width,
        height: next.pixels.height,
        format: update.format,
        stride: next.pixels.width * 4,
        bytes: update.bytes[..],
      };

      guard prepare_texture(device, content.pipeline, pixels, content.texture, content.upload) else { return false; }

      if tracing {
        content.last_tex_alloc_ns = content.upload.alloc_ns;
        content.last_stage_ns = content.upload.stage_ns;
      }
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
// - `query_pool` — Optional timestamp query pool (`0` when GPU timing is disabled).
//
// **Returns**
//
// Logical clear and draw counts, both zero for an unchanged image.
fn record_scene(
  cmd: vk::CommandBuffer, content: const Composition&, target: const Target&, query_pool: vk::QueryPool = 0,
) -> Coverage {
  if query_pool != 0 {
    vk::reset_query_pool(cmd, query_pool, 0, TIMESTAMP_QUERIES);
    vk::write_timestamp(cmd, vk::STAGE_TOP_OF_PIPE, query_pool, 0);
  }

  let has_upload = content.upload.buffer != 0;
  if has_upload { record_upload(cmd, content.texture, content.upload); }

  if query_pool != 0 {
    let stage = if has_upload { vk::STAGE_COPY } else { vk::STAGE_TOP_OF_PIPE };
    vk::write_timestamp(cmd, stage, query_pool, 1);
  }

  let layout = vk::LAYOUT_COLOR_ATTACHMENT;
  if target.history.revision != 0 && target.history.dirty.rect_count == 0 {
    if query_pool != 0 {
      vk::write_timestamp(cmd, vk::STAGE_ALL_COMMANDS, query_pool, 2);
    }
    return Coverage {};
  }

  let black: f32[4] = [0.0, 0.0, 0.0, 1.0];
  let bounds = content.current.bounds;
  var quads: Quad[..1] = [];

  if content.texture.descriptor != 0 {
    quads.push(Quad {
      descriptor: content.texture.descriptor,
      bounds: bounds,
      transform: content.current.mapping.transform,
      clip: bounds
    });
  }

  let coverage = composite(cmd, content.pipeline, target, black, quads);
  vk::image_barrier(cmd, target.image, layout, vk::LAYOUT_PRESENT, vk::COLOR_WRITE, vk::UNUSED);

  if query_pool != 0 {
    vk::write_timestamp(cmd, vk::STAGE_ALL_COMMANDS, query_pool, 2);
  }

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
  log::debug("nested", "submit") {
    let bytes = if content.upload.buffer == 0 {
      0
    } else {
      (content.texture.width as i64) * content.texture.height * 4
    };

    it.uint("frame", content.serial)
    .uint("commit", content.current.commit)
    .uint("image", index)
    .uint("prev", prev)
    .int("cleared", coverage.cleared)
    .int("drawn", coverage.drawn)
    .int("at_ns", clock_ns())
    .int("upload", bytes);
  };
}
