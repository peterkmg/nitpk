// Color attachments for offscreen and swapchain rendering.
namespace render;

import .device;
import native.vulkan;
import src.log.log;
import src.scene.damage;

namespace vk = vulkan;

// Local targets own image, memory and view. Borrowed targets leave memory zero.
struct Target {
  layout: i32 = vk::LAYOUT_COLOR_ATTACHMENT,
  // transfer and saved-image replay require exclusive access even between frames
  retained_transfer: bool = false,
  replay: vk::CommandBuffer[2] = default<vk::CommandBuffer[2]>(),
  recorded: bool[2] = default<bool[2]>(),
  dma_upload_replay: vk::CommandBuffer[2] = default<vk::CommandBuffer[2]>(),
  dma_upload_recorded: bool[2] = default<bool[2]>(),
  dma_upload_source: vk::Buffer[2] = default<vk::Buffer[2]>(),
  gfx_replay: vk::CommandBuffer[2] = default<vk::CommandBuffer[2]>(),
  gfx_recorded: bool[2] = default<bool[2]>(),
  gfx_source: vk::Buffer[2] = default<vk::Buffer[2]>(),
  gfx_clear: f32[4] = default<f32[4]>(),
  gfx_hits: u64 = 0,
  history: scene::History = scene::History {},
  image: vk::Image = 0,
  memory: vk::Memory = 0,
  view: vk::ImageView = 0,
  width: u32 = 0,
  height: u32 = 0,
}

// Allocates a device-local RGBA8 attachment that can be copied after rendering.
// The target can outlive individual command buffers and submissions.
//
// **Parameters**
//
// - `device` — Open device that will own the allocation.
// - `target` — Empty target populated on success.
// - `width` — Width in physical pixels.
// - `height` — Height in physical pixels.
//
// **Returns**
//
// `true` if the attachment is ready for its first layout transition.
// `false` on invalid dimensions, an occupied target or allocation failure.
fn open_target(device: const Device&, target: Target&, width: u32, height: u32) -> bool {
  // reject empty extents and preserve any existing allocation
  guard device.handle != 0 && target.image == 0 && width > 0 && height > 0 else { return false; }

  // the image and framebuffer limits can differ for the same device
  guard width <= device.max_width && height <= device.max_height else {
    log::warn("render", "target exceeds device limits") {
      it.uint("width", width)
        .uint("height", height)
        .uint("max_width", device.max_width)
        .uint("max_height", device.max_height);
    };

    return false;
  }

  defer if target.view == 0 {
    device.close_target(target);
  }

  let spec = if device.dma != 0 { PACKED_TARGET } else { OFFSCREEN };
  guard device.allocate_image(spec, width, height, target.image, target.memory) else { return false; }

  let viewed = vk::create_color_view(device.handle, target.image, spec.format, vk::SWIZZLE_IDENTITY, target.view);
  guard check_result("vkCreateImageView", viewed) else { return false; }

  target.retained_transfer = device.dma != 0;
  target.width = width;
  target.height = height;

  return true;
}

// Creates an optimal color image and binds device-local memory.
// The caller owns both output handles even on partial failure.
//
// **Parameters**
//
// - `device` — Open device.
// - `spec` — Validated format and usage flags.
// - `width` — Validated width in pixels.
// - `height` — Validated height in pixels.
// - `image` — Empty image handle.
// - `memory` — Empty allocation handle.
//
// **Returns**
//
// `true` after binding the image.
// `false` on creation, memory selection, allocation or binding failure.
fn allocate_image(
  device: const Device&,
  spec: ImageSpec,
  width: u32,
  height: u32,
  image: vk::Image&,
  memory: vk::Memory&,
) -> bool {
  let desc = vk::ColorImageDesc {
    format: spec.format,
    usage: spec.usage,
    width: width,
    height: height,
    transfer: device.transfer,
  };

  let created = vk::create_color_image_desc(device.handle, desc, image);
  guard check_result("vkCreateImage", created) else { return false; }

  var size: u64 = 0;
  var bits: u32 = 0;

  vk::image_requirements(device.handle, image, size, bits);

  let index = device.find_memory_type(bits, vk::MEMORY_DEVICE_LOCAL);
  guard index >= 0 else {
    log::error("render", "no compatible device-local memory for image");
    return false;
  }

  let allocated = vk::allocate_memory(device.handle, size, index as u32, memory);
  guard check_result("vkAllocateMemory", allocated) else { return false; }

  let bound = vk::bind_image_memory(device.handle, image, memory);
  return check_result("vkBindImageMemory", bound);
}

// Begins a redraw after all earlier uses of the target have retired.
// Leaves the color pass open for the caller's draw commands.
//
// **Parameters**
//
// - `cmd` — Recording graphics command buffer.
// - `target` — Initialized color attachment.
// - `color` — Linear RGBA clear value.
// - `load_op` — Clear on full redraw or load the preserved pixels.
fn begin_redraw(
  cmd: vk::CommandBuffer,
  target: const Target&,
  color: const f32[4]&,
  load_op: i32 = vk::LOAD_OP_CLEAR,
  skip_barrier: bool = false,
) {
  let layout = vk::LAYOUT_COLOR_ATTACHMENT;

  if !skip_barrier {
    if load_op == vk::LOAD_OP_LOAD && target.layout != layout {
      // borrowed swapchain images return from presentation after their acquire fence
      vk::image_barrier(cmd, target.image, target.layout, layout, vk::UNUSED, vk::COLOR_BLEND);
    } else if load_op == vk::LOAD_OP_LOAD {
      vk::image_barrier(cmd, target.image, layout, layout, vk::COLOR_WRITE, vk::COLOR_BLEND);
    } else {
      let src = if target.history.revision != 0 && target.layout == layout { vk::COLOR_WRITE } else { vk::UNUSED };
      vk::image_barrier(cmd, target.image, vk::LAYOUT_UNDEFINED, layout, src, vk::COLOR_BLEND);
    }
  }

  let pass = vk::ColorPass { width: target.width, height: target.height, layout: layout, load_op: load_op };

  vk::begin_color_rendering(cmd, target.view, pass, color);
}

// Releases the view before the image and frees the backing memory last.
//
// **Parameters**
//
// - `device` — Device that created the target.
// - `target` — Partially initialized or retired attachment, reset for reuse.
fn close_target(device: const Device&, target: Target&) {
  if target.image == 0 { return; }

  target.history.reset_history(0);

  vk::destroy_image_view(device.handle, target.view);
  vk::destroy_image(device.handle, target.image);
  vk::free_memory(device.handle, target.memory);

  target = Target {};
}
