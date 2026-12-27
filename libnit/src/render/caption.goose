// The graphics fence retires both the caption texture and its transfer source with the layer.
namespace render;

import .staging;
import native.vulkan;
import src.geom.geom;
import src.scene.latch;
import src.wayland.state;

namespace vk = vulkan;

struct CaptionTexture {
  texture: Texture = Texture {},
  staging: DirectStaging = DirectStaging {},
  upload: bool = false,
}

fn close_caption(device: const Device&, caption: CaptionTexture&) {
  if caption.texture.image != 0 { device.close_texture(caption.texture); }
  if caption.staging.buffer != 0 { device.close_direct_staging(caption.staging); }
  caption.upload = false;
}

fn prepare_caption(
  device: const Device&,
  out: Renderer&,
  state: wayland::State&,
  layer: Layer&,
  snap: const scene::Snapshot&,
) -> bool {
  let caption .= layer.caption;
  let texture .= caption.texture;
  let frame = snap.frame;
  caption.upload = false;

  if frame.caption == 0 {
    device.close_caption(caption);
    return true;
  }

  if layer.previous.frame.caption != frame.caption || texture.image == 0 {
    let surface = state.surfaces.live_slot(snap.surface);
    let pool = state.pixels;
    guard surface && pool && surface.window.frame.caption == frame.caption else { return false; }

    let source = surface.window.caption;
    let bytes = (source.width as i64) * source.height * 4;
    let staging .= caption.staging;
    if staging.capacity < bytes {
      device.close_direct_staging(staging);
      guard device.open_direct_staging(bytes, staging) else { return false; }
    }

    if texture.width != source.width as u32 || texture.height != source.height as u32 {
      device.close_texture(texture);
      guard device.open_sampled_texture(
        out.pipeline,
        source.width as u32,
        source.height as u32,
        wayland::ShmFormat.Argb8888,
        texture
      ) else { return false; }
    }

    vk::write_mapped_bytes(staging.mapped, 0, pool.items[source.offset], bytes as u64);
    if !staging.coherent && vk::flush_memory(device.handle, staging.memory) != vk::SUCCESS { return false; }
    caption.upload = true;
  }

  let title = scene::title_bounds(frame);
  guard title.height > 0 && title.width > 0 else { return true; }

  let bounds = geom::Rect {
    x: title.x,
    y: geom::clamp_i32((title.y as i64) + (title.height - texture.height as i32) / 2),
    width: texture.width as i32,
    height: texture.height as i32,
  };
  out.quads.push(Quad { view: texture.view, bounds: bounds, clip: title, .. });
  return true;
}
