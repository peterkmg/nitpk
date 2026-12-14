// Vulkan presentation capabilities for the parent window.
namespace render;

import native.vulkan.vulkan;

namespace vk = vulkan;

// Checks both extension names before querying the presentation fence feature.
//
// **Parameters**
//
// - `physical` — Candidate Vulkan device.
//
// **Returns**
//
// `true` for swapchain support with KHR presentation fences.
// `false` on enumeration failure or missing capabilities.
fn has_present_fences(physical: vk::PhysicalDevice) -> bool {
  var count: u32 = 0;
  guard vk::extension_count(physical, count) == vk::SUCCESS && count > 0 else { return false; }

  var extensions: vk::Extension[>..] = [];
  extensions.resize(count as i64, vk::Extension {});
  guard vk::device_extensions(physical, count, extensions[0]) == vk::SUCCESS else { return false; }

  var swapchain = false;
  var maintenance = false;
  for extension in extensions {
    let name = vk::property_text(extension.name);
    if name == "VK_KHR_swapchain" { swapchain = true; }
    if name == "VK_KHR_swapchain_maintenance1" { maintenance = true; }
  }

  return swapchain && maintenance && vk::maintenance_feature(physical) != 0;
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
  formats.resize(count as i64, vk::SurfaceFormat {});
  guard vk::surface_formats(physical, surface, count, formats[0]) == vk::SUCCESS else { return false; }

  return choose_config(caps, formats[..count as i64], width, height, config);
}
