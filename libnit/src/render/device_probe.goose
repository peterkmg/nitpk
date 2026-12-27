// Physical-device capability evaluation, diagnostics, and optional extension probes.
namespace render;

import native.vulkan;
import src.log.log;

namespace vk = vulkan;

// Specific reason a candidate physical device was skipped during Vulkan 1.4 selection.
enum DeviceReject {
  None,
  ApiVersion,
  MissingPushDescriptor,
  MissingDynamicRendering,
  MissingSync2,
  MissingTimelineSemaphore,
  UnsupportedImageFormat,
  NoGraphicsQueue,
  NoPresentQueue,
  ExtensionQueryFailed,
  MissingSwapchain,
  MissingPresentFenceExtension,
  MissingPresentFenceFeature,
  UnsupportedSurfaceConfig,
  DeviceCreateFailed,
}

// Returns a diagnostic string distinguishing each Vulkan device rejection reason.
//
// **Parameters**
//
// - `reason`: Rejection outcome from candidate evaluation.
//
// **Returns**
//
// Short human-readable explanation of the missing capability or failure.
fn reject_reason(reason: DeviceReject) -> const u8[:] {
  match reason {
    None => "ok",
    ApiVersion => "Vulkan 1.4 device required",
    MissingPushDescriptor => "missing pushDescriptor core feature",
    MissingDynamicRendering => "missing dynamicRendering core feature",
    MissingSync2 => "missing synchronization2 core feature",
    MissingTimelineSemaphore => "missing timelineSemaphore core feature",
    UnsupportedImageFormat => "unsupported render target image format or usage",
    NoGraphicsQueue => "no graphics queue family",
    NoPresentQueue => "no graphics queue family supporting presentation",
    ExtensionQueryFailed => "failed to enumerate device extensions",
    MissingSwapchain => "missing VK_KHR_swapchain extension",
    MissingPresentFenceExtension => "missing VK_KHR_swapchain_maintenance1 for presentation fences",
    MissingPresentFenceFeature => "missing swapchainMaintenance1 feature for presentation fences",
    UnsupportedSurfaceConfig => "unsupported Wayland surface format, usage, alpha, or extent",
    DeviceCreateFailed => "vkCreateDevice failed",
  }
}

// Validates that the Vulkan loader meets the Vulkan 1.4 floor, logging the detected version if not.
//
// **Parameters**
//
// - `version`: Packed version returned by `vkEnumerateInstanceVersion`.
//
// **Returns**
//
// `true` for standard Vulkan 1.4 or newer, `false` after logging the rejected loader version.
fn check_loader_version(version: u32) -> bool {
  guard vk::supports_1_4(version) else {
    log::error("render", "Vulkan 1.4 loader required") {
      it.uint("variant", vk::api_variant(version))
        .uint("major", vk::api_major(version))
        .uint("minor", vk::api_minor(version))
        .uint("patch", vk::api_patch(version));
    };

    return false;
  }

  return true;
}

// Logs why a candidate physical device was skipped and returns the rejection reason.
//
// **Parameters**
//
// - `props`: Physical device properties of the skipped candidate.
// - `reason`: Rejection outcome to report.
//
// **Returns**
//
// The same `reason` value for concise guard returns.
fn skip_device(props: const vk::Properties&, reason: DeviceReject) -> DeviceReject {
  log::warn("render", "skipping Vulkan device") {
    it.str("gpu", vk::property_text(props.name))
      .str("driver", vk::property_text(props.driver))
      .uint("major", vk::api_major(props.version))
      .uint("minor", vk::api_minor(props.version))
      .uint("patch", vk::api_patch(props.version))
      .str("reason", reason.reject_reason());
  };

  return reason;
}

// Checks whether a named extension appears in an enumerated Vulkan extension list.
//
// **Parameters**
//
// - `extensions`: Enumerated instance or device extensions.
// - `target`: Extension name without trailing NUL.
//
// **Returns**
//
// `true` if `target` is present in `extensions`.
fn has_extension(extensions: const vk::Extension[:], target: const u8[:]) -> bool {
  for extension in extensions {
    if vk::property_text(extension.name) == target { return true; }
  }

  return false;
}

// Finds the first required Wayland WSI instance extension absent from an enumerated list.
//
// **Parameters**
//
// - `extensions`: Enumerated Vulkan instance extensions.
//
// **Returns**
//
// Missing extension name, or an empty slice when all four WSI instance extensions are available.
fn find_missing_wsi_instance_ext(extensions: const vk::Extension[:]) -> const u8[:] {
  if !extensions.has_extension(vk::EXT_KHR_SURFACE) { return vk::EXT_KHR_SURFACE; }
  if !extensions.has_extension(vk::EXT_KHR_WAYLAND_SURFACE) { return vk::EXT_KHR_WAYLAND_SURFACE; }
  if !extensions.has_extension(vk::EXT_KHR_GET_SURFACE_CAPABILITIES_2) {
    return vk::EXT_KHR_GET_SURFACE_CAPABILITIES_2;
  }
  if !extensions.has_extension(vk::EXT_KHR_SURFACE_MAINTENANCE_1) { return vk::EXT_KHR_SURFACE_MAINTENANCE_1; }

  return "";
}

// Evaluates core Vulkan 1.4 API floor and required rendering feature flags.
//
// **Parameters**
//
// - `api_version`: Physical device reported API version.
// - `features`: Core device features queried via `vkGetPhysicalDeviceFeatures2`.
// - `needs_timeline`: Whether the caller requires timeline semaphores.
//
// **Returns**
//
// `DeviceReject.None` when core requirements are met, or the first failing requirement.
fn evaluate_core_caps(api_version: u32, features: const vk::Features&, needs_timeline: bool) -> DeviceReject {
  guard vk::supports_1_4(api_version) else { return DeviceReject.ApiVersion; }
  guard features.push_descriptor != 0 else { return DeviceReject.MissingPushDescriptor; }
  guard features.rendering != 0 else { return DeviceReject.MissingDynamicRendering; }
  guard features.sync != 0 else { return DeviceReject.MissingSync2; }
  guard !needs_timeline || features.timeline != 0 else { return DeviceReject.MissingTimelineSemaphore; }

  return DeviceReject.None;
}

// Evaluates Wayland WSI device extensions independently of the Vulkan 1.4 API floor.
//
// **Parameters**
//
// - `extensions`: Enumerated device extensions for a candidate physical device.
//
// **Returns**
//
// `DeviceReject.None` when both swapchain and presentation-fence extensions are advertised,
// `MissingSwapchain` if `VK_KHR_swapchain` is absent, or `MissingPresentFenceExtension` otherwise.
fn evaluate_wsi_extensions(extensions: const vk::Extension[:]) -> DeviceReject {
  guard extensions.has_extension(vk::EXT_KHR_SWAPCHAIN) else { return DeviceReject.MissingSwapchain; }
  guard extensions.has_extension(vk::EXT_KHR_SWAPCHAIN_MAINTENANCE_1) else {
    return DeviceReject.MissingPresentFenceExtension;
  }

  return DeviceReject.None;
}

// Enumerates Vulkan instance extensions, retrying if the loader list grows between calls.
//
// **Parameters**
//
// - `extensions`: Destination resized to the enumerated extension properties.
//
// **Returns**
//
// `true` on complete enumeration, `false` on loader error or repeated size changes.
fn enumerate_instance_extensions(extensions: vk::Extension[>..]&) -> bool {
  for _ in 3 {
    var count: u32 = 0;
    let count_status = vk::instance_extension_count(count);
    guard count_status == vk::SUCCESS else {
      log_result("vkEnumerateInstanceExtensionProperties", count_status);
      return false;
    }

    if count == 0 {
      extensions.clear();
      return true;
    }

    let status = vk::instance_extensions(count, extensions);
    if status == vk::INCOMPLETE { continue; }
    guard status == vk::SUCCESS else {
      log_result("vkEnumerateInstanceExtensionProperties", status);
      return false;
    }

    return true;
  }

  log::error("render", "Vulkan instance extension list kept changing");
  return false;
}

// Enumerates device extensions for a candidate physical device.
//
// **Parameters**
//
// - `physical`: Candidate physical device.
// - `extensions`: Destination resized to the enumerated extension properties.
//
// **Returns**
//
// `true` on complete enumeration, `false` on query failure or repeated size changes.
fn enumerate_device_extensions(physical: vk::PhysicalDevice, extensions: vk::Extension[>..]&) -> bool {
  for _ in 3 {
    var count: u32 = 0;
    guard vk::extension_count(physical, count) == vk::SUCCESS else { return false; }

    if count == 0 {
      extensions.clear();
      return true;
    }

    let status = vk::device_extensions(physical, count, extensions);
    if status == vk::INCOMPLETE { continue; }
    guard status == vk::SUCCESS else { return false; }

    return true;
  }

  return false;
}

// Checks whether the physical device exposes KHR or EXT calibrated timestamps supporting both
// device and `CLOCK_MONOTONIC` domains.
//
// **Parameters**
//
// - `instance`: Open Vulkan instance.
// - `physical`: Candidate physical device.
// - `extensions`: Pre-enumerated device extensions for `physical`.
// - `use_khr`: Set to `true` when KHR is chosen, `false` for EXT.
//
// **Returns**
//
// `true` when calibrated timestamps are supported and usable.
fn probe_calibrated_timestamps(
  instance: vk::Instance,
  physical: vk::PhysicalDevice,
  extensions: const vk::Extension[:],
  use_khr: bool&,
) -> bool {
  use_khr = false;
  let has_khr = extensions.has_extension(vk::EXT_KHR_CALIBRATED_TIMESTAMPS);
  let has_ext = extensions.has_extension(vk::EXT_EXT_CALIBRATED_TIMESTAMPS);

  if has_khr {
    var supported: u32 = 0;
    if vk::calibrated_domains_supported(instance, physical, 1, supported) == vk::SUCCESS && supported != 0 {
      use_khr = true;
      return true;
    }
  }

  if has_ext {
    var supported: u32 = 0;
    if vk::calibrated_domains_supported(instance, physical, 0, supported) == vk::SUCCESS && supported != 0 {
      use_khr = false;
      return true;
    }
  }

  return false;
}

// Probes an optional dedicated transfer-only DMA queue family with 64-bit timestamps and (1,1,1) granularity.
fn probe_transfer_family(physical: vk::PhysicalDevice) -> u32 {
  var count: u32 = 0;
  var flags: u32[>..] = [];
  var bits: u32 = 0;
  var gran = default<u32[3]>();

  vk::queue_family_count(physical, count);
  guard count > 1 && vk::queue_family_flags(physical, count, flags) == vk::SUCCESS else { return 0; }

  let dma_mask = vk::QUEUE_GRAPHICS | vk::QUEUE_COMPUTE | vk::QUEUE_TRANSFER;

  for i in 1..(count as i64) {
    if (flags[i] & dma_mask) == vk::QUEUE_TRANSFER
      && vk::queue_timestamp_bits(physical, i as u32, bits) == vk::SUCCESS
      && bits == TIMESTAMP_MAX_BITS
      && vk::queue_transfer_granularity(physical, i as u32, gran) == vk::SUCCESS
      && gran[0] == 1
      && gran[1] == 1
      && gran[2] == 1 {
        return i as u32;
    }
  }

  return 0;
}

// Probes optional SYNC_FD external semaphore support for epoll-driven GPU fence retirement.
fn probe_sync_fd_ext(
  physical: vk::PhysicalDevice,
  extensions: const vk::Extension[:],
  dev_ext_bytes: u8[>..]&,
  dev_ext_count: u32&,
) -> bool {
  guard extensions.has_extension(vk::EXT_KHR_EXTERNAL_SEMAPHORE_FD) && vk::sync_fd_sem_supported(physical) != 0 else {
    return false;
  }

  vk::append_extension(dev_ext_bytes, vk::EXT_KHR_EXTERNAL_SEMAPHORE_FD);
  dev_ext_count += 1;

  return true;
}

// Probes optional timestamp calibration, dedicated transfer queue, and sync_fd extensions.
fn probe_optional_extensions(
  instance: vk::Instance,
  probe: const OptionalProbe&,
  extensions: const vk::Extension[:],
  dev_ext_bytes: u8[>..]&,
  dev_ext_count: u32&,
) -> OptionalDeviceCaps {
  var caps = OptionalDeviceCaps {};
  let _ = vk::queue_timestamp_bits(probe.physical, probe.family, caps.valid_bits);

  let want_cal = probe.calibrate && caps.valid_bits > 0 && probe.timestamp_period > 0.0;
  caps.use_calibrated = want_cal
    && probe_calibrated_timestamps(instance, probe.physical, extensions, caps.cal_is_khr);
  if caps.use_calibrated {
    let cal_ext = if caps.cal_is_khr {
      vk::EXT_KHR_CALIBRATED_TIMESTAMPS
    } else {
      vk::EXT_EXT_CALIBRATED_TIMESTAMPS
    };
    vk::append_extension(dev_ext_bytes, cal_ext);
    dev_ext_count += 1;
  }

  if probe.want_dma && probe.family == 0 && caps.valid_bits == TIMESTAMP_MAX_BITS {
    caps.transfer = probe_transfer_family(probe.physical);
  }
  caps.use_sync_fd = probe.enable_sync_fd
    && probe_sync_fd_ext(probe.physical, extensions, dev_ext_bytes, dev_ext_count);
  return caps;
}
