// Vulkan presentation capabilities for the parent window.
namespace render;

import .device_probe;
import native.vulkan;

namespace vk = vulkan;

// Checks WSI swapchain and presentation fence capabilities independently of the Vulkan API floor.
//
// **Parameters**
//
// - `physical`: Candidate Vulkan device.
// - `extensions`: Pre-enumerated device extensions for `physical`.
//
// **Returns**
//
// `DeviceReject.None` for swapchain support with KHR presentation fences, or the specific missing WSI requirement.
fn check_present_fences(physical: vk::PhysicalDevice, extensions: const vk::Extension[:]) -> DeviceReject {
  let ext_reject = evaluate_wsi_extensions(extensions);
  guard ext_reject == DeviceReject.None else { return ext_reject; }
  guard vk::maintenance_feature(physical) != 0 else { return DeviceReject.MissingPresentFenceFeature; }

  return DeviceReject.None;
}

// Chooses a persistent attachment in the offscreen format or its blue-first equivalent.
//
// **Parameters**
//
// - `caps` — Current surface limits.
// - `formats` — Supported format and color space pairs.
// - `width` — Requested pixel width.
// - `height` — Requested pixel height.
// - `config` — Destination updated only for a usable surface.
//
// **Returns**
//
// `true` for a supported opaque FIFO configuration.
// `false` for an unusable extent, format, usage or alpha mode.
fn choose_config(
  caps: const vk::Capabilities&,
  formats: const vk::SurfaceFormat[:],
  width: u32,
  height: u32,
  config: vk::SwapchainConfig&,
) -> bool {
  guard (caps.usage & vk::IMAGE_COLOR_ATTACHMENT) != 0 && (caps.alpha & vk::ALPHA_OPAQUE) != 0 else { return false; }

  var format: i32 = 0;
  for pair in formats {
    if pair.space != vk::COLOR_SPACE_SRGB_NONLINEAR { continue; }

    if pair.format == vk::FORMAT_RGBA8_UNORM {
      format = pair.format;
      break;
    }

    if pair.format == vk::FORMAT_BGRA8_UNORM {
      format = pair.format;
    }
  }

  guard format != 0 else { return false; }

  var w = caps.width;
  var h = caps.height;
  if w == vk::VARIABLE_EXTENT {
    w = clamp(width, caps.min_width, caps.max_width);
    h = clamp(height, caps.min_height, caps.max_height);
  }

  guard w > 0 && h > 0 else { return false; }

  var count = max(caps.min_count, 3);
  if caps.max_count != 0 { count = min(count, caps.max_count); }

  config = vk::SwapchainConfig {
    count: count,
    format: format,
    width: w,
    height: h,
    usage: vk::IMAGE_COLOR_ATTACHMENT,
    transform: caps.transform,
    alpha: vk::ALPHA_OPAQUE,
    mode: vk::FIFO,
    // obscured pixels must survive until this image is acquired again
    clipped: 0,
  };

  return true;
}

// Requeries the surface before creating each swapchain.
//
// **Parameters**
//
// - `physical` — Candidate or selected device.
// - `surface` — Live Vulkan surface.
// - `width` — Configured window width.
// - `height` — Configured window height.
// - `config` — Selected swapchain parameters.
//
// **Returns**
//
// `true` on success, `false` for unsupported or lost surfaces.
fn surface_config(
  physical: vk::PhysicalDevice,
  surface: vk::Surface,
  width: u32,
  height: u32,
  config: vk::SwapchainConfig&,
) -> bool {
  var caps = vk::Capabilities {};
  guard vk::surface_caps(physical, surface, caps) == vk::SUCCESS else { return false; }

  var count: u32 = 0;
  guard vk::format_count(physical, surface, count) == vk::SUCCESS && count != 0 else { return false; }

  var formats: vk::SurfaceFormat[>..] = [];
  guard vk::surface_formats(physical, surface, count, formats) == vk::SUCCESS else { return false; }

  return caps.choose_config(formats[..count as i64], width, height, config);
}

// Validates Wayland WSI presentation fences and surface formats, enabling WSI extensions when needed.
//
// **Parameters**
//
// - `surface`: Parent Wayland surface handle, or zero for offscreen rendering.
// - `physical`: Candidate physical device.
// - `extensions`: Pre-enumerated device extensions for `physical`.
// - `features`: Device feature struct updated with `swapchain_maintenance1` when WSI is enabled.
// - `dev_ext_bytes`: Packed extension buffer appended with WSI extensions on success.
// - `dev_ext_count`: Extension count incremented for each appended WSI extension.
//
// **Returns**
//
// `DeviceReject.None` for offscreen or usable WSI devices, or the specific WSI rejection reason.
fn prepare_wsi_device(
  surface: vk::Surface,
  physical: vk::PhysicalDevice,
  extensions: const vk::Extension[:],
  features: vk::Features&,
  dev_ext_bytes: u8[>..]&,
  dev_ext_count: u32&,
) -> DeviceReject {
  if surface == 0 { return DeviceReject.None; }

  let fence_reject = check_present_fences(physical, extensions);
  guard fence_reject == DeviceReject.None else { return fence_reject; }

  var config = vk::SwapchainConfig {};
  guard surface_config(physical, surface, 1, 1, config) else { return DeviceReject.UnsupportedSurfaceConfig; }

  features.swapchain_maintenance1 = 1;
  vk::append_extension(dev_ext_bytes, vk::EXT_KHR_SWAPCHAIN);
  vk::append_extension(dev_ext_bytes, vk::EXT_KHR_SWAPCHAIN_MAINTENANCE_1);
  dev_ext_count += 2;

  return DeviceReject.None;
}
