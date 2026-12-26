// Vulkan device selection and graphics/transfer queue ownership.
namespace render;

import .device_probe;
import .frame_trace;
import .surface;
import native.vulkan;
import src.log.log;

namespace vk = vulkan;

// Format and usage must match both the capability query and image creation.
struct ImageSpec {
  format: i32,
  usage: u32,
}

const OFFSCREEN = ImageSpec {
  format: vk::FORMAT_RGBA8_UNORM,
  usage: vk::IMAGE_COLOR_ATTACHMENT | vk::IMAGE_TRANSFER_SRC,
};

// Packed BGRA8 color target compatible with direct XRGB transfer and graphics blending.
const PACKED_TARGET = ImageSpec {
  format: vk::FORMAT_BGRA8_UNORM,
  usage: vk::IMAGE_COLOR_ATTACHMENT | vk::IMAGE_TRANSFER_SRC | vk::IMAGE_TRANSFER_DST,
};

// Immutable after setup. Only the creating backend closes the device after all borrowers retire.
struct Device {
  instance: vk::Instance = 0,
  surface: vk::Surface = 0,
  physical: vk::PhysicalDevice = 0,
  handle: vk::Device = 0,
  queue: vk::Queue = 0,
  dma: vk::Queue = 0,
  transfer: u32 = 0,
  family: u32 = 0,
  sem_fd_fn: u64 = 0,
  sync_fd_supported: bool = false,
  host_query_reset: bool = false,
  buffer_address: bool = false,
  max_width: u32 = 0,
  max_height: u32 = 0,
  memory_flags: u32[32] = default<u32[32]>(),
  memory_count: u32 = 0,
  timestamps: TimestampCaps = TimestampCaps {},
}

// Optional Vulkan device feature and queue requests for `open_device_with`.
struct DeviceRequests {
  timeline: bool = false,
  calibrate: bool = true,
  enable_dma: bool = false,
  enable_sync_fd: bool = false,
  effects: bool = false,
}

// Inputs for probing optional per-device capabilities.
struct OptionalProbe {
  physical: vk::PhysicalDevice = 0,
  family: u32 = 0,
  timestamp_period: f32 = 0.0,
  calibrate: bool = false,
  want_dma: bool = false,
  enable_sync_fd: bool = false,
}

// Optional per-device features probed before creating the logical device.
struct OptionalDeviceCaps {
  valid_bits: u32 = 0,
  use_calibrated: bool = false,
  cal_is_khr: bool = false,
  transfer: u32 = 0,
  use_sync_fd: bool = false,
}

// Reports Vulkan failures through the compositor logger.
// Logs a failed Vulkan operation and its numeric `VkResult` status.
//
// **Parameters**
//
// - `operation` — Vulkan entry point that produced the error.
// - `result` — Non-success status returned by the driver.
fn log_result(operation: const u8[:], result: i32) {
  log::error("render", operation) {
    it.int("result", result);
  };
}

// Checks a Vulkan status code and logs an error on non-success.
//
// **Parameters**
//
// - `operation` — Vulkan entry point that produced the result.
// - `result` — Status returned by the driver.
//
// **Returns**
//
// `true` on VK_SUCCESS.
// `false` after reporting the failing operation and VkResult.
fn check_result(operation: const u8[:], result: i32) -> bool {
  if result == vk::SUCCESS { return true; }

  log_result(operation, result);
  return false;
}

// Enumerates physical devices, retrying if the list grows between Vulkan calls.
//
// **Parameters**
//
// - `instance` — Open Vulkan instance.
// - `devices` — Destination resized to the number of handles returned.
//
// **Returns**
//
// `true` for a complete device list.
// `false` on enumeration failure or repeated changes.
fn enumerate_devices(instance: vk::Instance, devices: vk::PhysicalDevice[>..]&) -> bool {
  for _ in 3 {
    var count: u32 = 0;

    // if the driver reports no devices, avoid passing an empty array to the ABI
    guard check_result("vkEnumeratePhysicalDevices", vk::physical_device_count(instance, count)) else { return false; }
    guard count > 0 else {
      log::error("render", "no Vulkan devices available");
      return false;
    }

    let result = vk::physical_devices(instance, count, devices);
    if result == vk::INCOMPLETE { continue; }

    guard check_result("vkEnumeratePhysicalDevices", result) else { return false; }

    return true;
  }

  log::error("render", "Vulkan device list kept changing");
  return false;
}

// Finds a queue family capable of recording graphics and transfer work.
//
// **Parameters**
//
// - `physical`: Candidate physical device.
// - `surface`: Required presentation target, or zero for offscreen use.
// - `reject`: Set to `NoGraphicsQueue` or `NoPresentQueue` when no family qualifies.
//
// **Returns**
//
// Index of the first qualifying graphics family, or -1 if unavailable.
fn find_graphics_family(physical: vk::PhysicalDevice, surface: vk::Surface, reject: DeviceReject&) -> i64 {
  reject = DeviceReject.NoGraphicsQueue;
  var count: u32 = 0;

  vk::queue_family_count(physical, count);

  // if the driver exposes no queue families, skip this device
  guard count > 0 else { return -1; }

  var flags: u32[>..] = [];

  let result = vk::queue_family_flags(physical, count, flags);
  guard check_result("vkGetPhysicalDeviceQueueFamilyProperties", result) else { return -1; }

  for i in count as i64 {
    if (flags[i] & vk::QUEUE_GRAPHICS) == 0 { continue; }
    if surface == 0 {
      reject = DeviceReject.None;
      return i;
    }

    reject = DeviceReject.NoPresentQueue;
    var supported: u32 = 0;

    let status = vk::surface_support(physical, i as u32, surface, supported);
    if status == vk::SUCCESS && supported != 0 {
      reject = DeviceReject.None;
      return i;
    }
  }

  return -1;
}

// Selects an allocation type compatible with both the resource and the caller's access needs.
//
// **Parameters**
//
// - `device` — Owner of the cached memory type flags.
// - `bits` — Type mask returned by the resource's memory requirements.
// - `required` — Property flags that must all be present.
//
// **Returns**
//
// First compatible memory type index, or -1 if none qualifies.
checkfree fn find_memory_type(device: const Device&, bits: u32, required: u32) -> i64 {
  let count = device.memory_count as i64;
  guard count <= device.memory_flags.len else { return -1; }

  for i in count {
    if ((bits >> i) & 1) != 0 && (device.memory_flags[i] & required) == required {
      return i;
    }
  }

  return -1;
}

// Opens a Vulkan 1.4 device with explicit optional queue and extension requests.
fn open_device_with(
  device: Device&,
  display: u64 = 0,
  window: u64 = 0,
  req: DeviceRequests = DeviceRequests {},
) -> bool {
  guard device.instance == 0 && (display == 0) == (window == 0) else { return false; }

  let nested: u32 = if display != 0 { 1 } else { 0 };
  var version: u32 = 0;

  guard check_result("vkEnumerateInstanceVersion", vk::instance_version(version)) else { return false; }
  guard check_loader_version(version) else { return false; }

  var ext_bytes: u8[>..] = [];
  var ext_count: u32 = 0;

  if nested != 0 {
    var inst_exts: vk::Extension[>..] = [];
    guard enumerate_instance_extensions(inst_exts) else { return false; }

    let missing = find_missing_wsi_instance_ext(inst_exts);
    guard missing.len == 0 else {
      log::error("render", "missing required Wayland WSI instance extension") {
        it.str("extension", missing);
      };

      return false;
    }

    vk::append_extension(ext_bytes, vk::EXT_KHR_SURFACE);
    vk::append_extension(ext_bytes, vk::EXT_KHR_WAYLAND_SURFACE);
    vk::append_extension(ext_bytes, vk::EXT_KHR_GET_SURFACE_CAPABILITIES_2);
    vk::append_extension(ext_bytes, vk::EXT_KHR_SURFACE_MAINTENANCE_1);

    ext_count = 4;
  }

  let status = vk::create_instance(vk::API_1_4, ext_bytes, ext_count, device.instance);
  guard check_result("vkCreateInstance", status) else { return false; }

  // unwind partial instance and surface handles if surface creation or device selection fails
  defer if device.handle == 0 {
    device.close_device();
  }

  if nested != 0 {
    let created = vk::wayland_surface(device.instance, display, window, device.surface);
    guard check_result("vkCreateWaylandSurfaceKHR", created) else { return false; }
  }

  return device.select_device(req);
}

// Populates timestamp and optional calibration handles on an opened logical device.
fn init_device_timestamps(
  device: Device&,
  valid_bits: u32,
  period_ns: f32,
  use_calibrated: bool,
  cal_is_khr: bool,
) {
  let cal_fn = if use_calibrated { vk::load_calibrated_fn(device.handle, if cal_is_khr { 1 } else { 0 }) } else { 0 };
  device.timestamps = TimestampCaps {
    valid_bits: valid_bits,
    period_ns: period_ns,
    calibrated: cal_fn != 0,
    cal_is_khr: cal_is_khr,
    cal_fn: cal_fn,
  };
}

// Populates queues, optional SYNC_FD entry point, memory flags, and logs the opened GPU.
fn finish_open_physical(
  device: Device&,
  physical: vk::PhysicalDevice,
  props: const vk::Properties&,
  family: u32,
  transfer: u32,
  use_sync_fd: bool,
) {
  device.physical = physical;
  device.family = family;

  vk::get_queue(device.handle, device.family, device.queue);

  if transfer != 0 {
    device.transfer = transfer;
    vk::get_queue(device.handle, transfer, device.dma);
  }

  if use_sync_fd {
    device.sem_fd_fn = vk::load_sem_fd_fn(device.handle);
    device.sync_fd_supported = device.sem_fd_fn != 0;
  }

  device.memory_count = vk::memory_type_flags(physical, device.memory_flags);

  log::info("render", "opened Vulkan 1.4 device") {
    it.str("gpu", vk::property_text(props.name))
      .str("driver", vk::property_text(props.driver))
      .str("version", vk::property_text(props.info))
      .uint("api_major", vk::api_major(props.version))
      .uint("api_minor", vk::api_minor(props.version))
      .uint("api_patch", vk::api_patch(props.version))
      .uint("family", device.family)
      .uint("transfer", device.transfer)
      .flag("wsi", device.surface != 0)
      .flag("sync_fd", device.sync_fd_supported);
  };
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

// Opens one candidate physical device if it meets Vulkan 1.4, optional WSI, and queue requirements.
fn try_open_physical(device: Device&, physical: vk::PhysicalDevice, req: const DeviceRequests&) -> DeviceReject {
  var props = vk::Properties {};
  vk::physical_properties(physical, props);
  guard vk::supports_1_4(props.version) else { return props.skip_device(DeviceReject.ApiVersion); }

  var features = vk::Features {};
  vk::device_features(physical, features);

  let core_reject = evaluate_core_caps(props.version, features, req.timeline);
  guard core_reject == DeviceReject.None else { return props.skip_device(core_reject); }

  if !req.effects { features.buffer_address = 0; }
  if !req.timeline { features.timeline = 0; }

  var width: u32 = 0;
  var height: u32 = 0;
  let want_dma = req.enable_dma
    && vk::image_limits(physical, PACKED_TARGET.format, PACKED_TARGET.usage, width, height) == vk::SUCCESS;

  if !want_dma && vk::image_limits(physical, OFFSCREEN.format, OFFSCREEN.usage, width, height) != vk::SUCCESS {
    return props.skip_device(DeviceReject.UnsupportedImageFormat);
  }

  var queue_reject = DeviceReject.None;
  let family = find_graphics_family(physical, device.surface, queue_reject);
  guard family >= 0 else { return props.skip_device(queue_reject); }

  var extensions: vk::Extension[>..] = [];
  guard enumerate_device_extensions(physical, extensions) else {
    return props.skip_device(DeviceReject.ExtensionQueryFailed);
  }

  var dev_ext_bytes: u8[>..] = [];
  var dev_ext_count: u32 = 0;

  let wsi_reject = prepare_wsi_device(device.surface, physical, extensions, features, dev_ext_bytes, dev_ext_count);
  guard wsi_reject == DeviceReject.None else { return props.skip_device(wsi_reject); }

  let opt_probe = OptionalProbe {
    physical: physical,
    family: family as u32,
    timestamp_period: props.timestamp_period,
    calibrate: req.calibrate,
    want_dma: want_dma,
    enable_sync_fd: req.enable_sync_fd,
  };
  let opt = probe_optional_extensions(device.instance, opt_probe, extensions, dev_ext_bytes, dev_ext_count);

  let cfg = vk::DeviceConfig {
    family: family as u32,
    features: features,
    ext_count: dev_ext_count,
    transfer: opt.transfer,
  };

  let result = vk::create_device_with(physical, cfg, dev_ext_bytes, device.handle);
  guard check_result("vkCreateDevice", result) else { return props.skip_device(DeviceReject.DeviceCreateFailed); }

  device.max_width = min(width, props.framebuffer_width);
  device.max_height = min(height, props.framebuffer_height);
  device.buffer_address = features.buffer_address != 0;
  device.host_query_reset = features.host_query_reset != 0;
  device.init_device_timestamps(opt.valid_bits, props.timestamp_period, opt.use_calibrated, opt.cal_is_khr);
  device.finish_open_physical(physical, props, family as u32, opt.transfer, opt.use_sync_fd);

  return DeviceReject.None;
}

// Evaluates candidate physical devices in order, skipping unsuitable entries until one opens.
//
// **Parameters**
//
// - `devices`: Enumerated physical device handles.
// - `TryOpen`: Compile-time per-device probe returning `DeviceReject.None` on open or a skip reason.
//
// **Returns**
//
// `true` as soon as a candidate opens, `false` after logging a summary when none qualify.
fn select_device_from<TryOpen>(devices: const vk::PhysicalDevice[:]) -> bool {
  var last_reject = DeviceReject.None;

  for physical in devices {
    let status = TryOpen(physical);
    if status == DeviceReject.None { return true; }
    last_reject = status;
  }

  log::error("render", "no compatible Vulkan 1.4 graphics device") {
    it.int("candidates", devices.len)
      .str("last_reason", last_reject.reject_reason());
  };

  return false;
}

// Selects a graphics queue and checks presentation on the actual parent surface.
fn select_device(device: Device&, req: const DeviceRequests&) -> bool {
  var devices: vk::PhysicalDevice[>..] = [];
  guard enumerate_devices(device.instance, devices) else { return false; }

  return select_device_from(devices) {
    physical => device.try_open_physical(physical, req)
  };
}

// Releases a device after the caller has retired its work and destroyed all child resources.
//
// **Parameters**
//
// - `device` — Fully or partially initialized owner, cleared for reuse.
fn close_device(device: Device&) {
  if device.handle != 0 {
    vk::destroy_device(device.handle);
    device.handle = 0;
    device.queue = 0;
    device.dma = 0;
    device.transfer = 0;
    device.family = 0;
    device.sem_fd_fn = 0;
    device.sync_fd_supported = false;
    device.host_query_reset = false;
    device.buffer_address = false;
  }

  if device.surface != 0 {
    vk::destroy_surface(device.instance, device.surface);
    device.surface = 0;
  }

  device.physical = 0;
  device.memory_count = 0;
  device.max_width = 0;
  device.max_height = 0;
  device.timestamps = TimestampCaps {};

  if device.instance != 0 {
    vk::destroy_instance(device.instance);
    device.instance = 0;
  }
}
