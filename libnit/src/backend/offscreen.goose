// Local targets have no presentation engine. Every retired image is immediately writable.
namespace backend;

import src.render.renderer;

const IMAGE_COUNT: i64 = 3;

// Allocates the local target ring and opens the shared renderer.
//
// **Parameters**
//
// - `device` — Device owning the images.
// - `out` — Empty renderer.
// - `state` — Protocol state receiving direct slot descriptors.
// - `width` — Output width.
// - `height` — Output height.
//
// **Returns**
//
// True when all targets are ready, false after rolling back partial setup.
fn open_offscreen(
  device: const render::Device&,
  out: render::Renderer&,
  state: wayland::State&,
  width: u32,
  height: u32,
) -> bool {
  let format = if device.dma != 0 { render::PACKED_TARGET.format } else { render::OFFSCREEN.format };
  let config = render::TargetSet {
    generation: 1,
    count: IMAGE_COUNT,
    width: width,
    height: height,
    format: format,
  };

  guard !out.active && device.configure_targets(out, state, config) else { return false; }

  for &target in out.targets {
    guard device.open_target(target, width, height) else {
      device.close_renderer(out, -1, state);
      return false;
    }
  }

  if out.ep_sem != 0 { state.dma_device = device.drm_device; }

  log::info("render", "offscreen") {
    it.uint("width", width)
      .uint("height", height)
      .int("images", IMAGE_COUNT);
  };

  return true;
}

// Supplies the next local image when the renderer needs a target.
//
// **Parameters**
//
// - `device` — Open device.
// - `out` — Renderer with a local ring.
// - `srv` — Server containing client and epoll state.
// - `tx` — Protocol reply storage.
// - `state` — Committed scene state.
// - `rt` — Repaint and completion state.
//
// **Returns**
//
// True on progress or idle, false on a rendering failure.
fn service_offscreen(
  device: const render::Device&,
  out: render::Renderer&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  rt: reactor::Loop&,
) -> bool {
  return device.service_frame(out, srv, tx, state, rt) {
    serial => render::Acquisition { index: (serial % (IMAGE_COUNT as u64)) as i64, .. }
  };
}
