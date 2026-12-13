// Vulkan device selection and graphics queue ownership.
namespace render;

import native.vulkan.vulkan;
import src.log.log;

namespace vk = vulkan;

const TARGET_FORMAT = vk::FORMAT_RGBA8_UNORM;
const TARGET_USAGE = vk::IMAGE_COLOR_ATTACHMENT | vk::IMAGE_TRANSFER_SRC;

// Owns the Vulkan instance and logical device. The queue belongs to the logical device.
root struct Device {
  instance: vk::Instance = 0,
  handle: vk::Device = 0,
  queue: vk::Queue = 0,
  family: u32 = 0,
  max_width: u32 = 0,
  max_height: u32 = 0,
  memory_flags: u32[32] = [0; 32],
  memory_count: u32 = 0,
}

// Reports Vulkan failures through the compositor logger.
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

  if log::enabled(log::Level.Error) {
    var line = log::begin(log::Level.Error, "render");
    log::text(line, operation);
    log::kv_i64(line, "result", result);
    log::finish(line);
  }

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

    devices.resize(count as i64, 0);
    let result = vk::physical_devices(instance, count, devices[0]);
    if result == vk::INCOMPLETE { continue; }

    guard check_result("vkEnumeratePhysicalDevices", result) else { return false; }

    devices.resize(count as i64, 0);
    return true;
  }

  log::error("render", "Vulkan device list kept changing");
  return false;
}

// Finds a queue family capable of recording graphics and transfer work.
//
// **Parameters**
//
// - `physical` — Candidate physical device.
//
// **Returns**
//
// Index of the first graphics family, or -1 if unavailable.
fn find_graphics_family(physical: vk::PhysicalDevice) -> i64 {
  var count: u32 = 0;
  vk::queue_family_count(physical, count);

  // if the driver exposes no queue families, skip this device
  guard count > 0 else { return -1; }

  var flags: u32[>..] = [];
  flags.resize(count as i64, 0);

  let result = vk::queue_family_flags(physical, count, flags[0]);
  guard check_result("vkGetPhysicalDeviceQueueFamilyProperties", result) else { return -1; }

  for i in count as i64 {
    if (flags[i] & vk::QUEUE_GRAPHICS) != 0 { return i; }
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
fn find_memory_type(device: const Device&, bits: u32, required: u32) -> i64 {
  for i in device.memory_count as i64 {
    if ((bits >> i) & 1) != 0 && (device.memory_flags[i] & required) == required {
      return i;
    }
  }

  return -1;
}

// Opens a graphics device with dynamic rendering and synchronization2 enabled.
// Rolls back instance creation if no suitable device can be opened.
//
// **Parameters**
//
// - `device` — Empty owner populated on success.
//
// **Returns**
//
// `true` when the graphics queue is ready.
// `false` if already open, unsupported or initialization failed.
fn open_device(device: Device&) -> bool {
  // if already open, preserve the current device and all resources referencing it
  guard device.instance == 0 else { return false; }

  var version: u32 = 0;
  guard check_result("vkEnumerateInstanceVersion", vk::instance_version(version)) else { return false; }
  guard vk::supports_1_3(version) else {
    log::error("render", "Vulkan 1.3 loader required");
    return false;
  }

  guard check_result("vkCreateInstance", vk::create_instance(vk::API_1_3, device.instance)) else { return false; }

  defer if device.handle == 0 {
    close_device(device);
  }

  var devices: vk::PhysicalDevice[>..] = [];
  guard enumerate_devices(device.instance, devices) else { return false; }

  for physical in devices {
    var props = vk::Properties {};
    vk::physical_properties(physical, props);

    // only query core 1.3 feature structures on compatible devices
    guard vk::supports_1_3(props.version) else { continue; }

    var rendering: u32 = 0;
    var sync: u32 = 0;
    vk::device_features(physical, rendering, sync);
    guard rendering != 0 && sync != 0 else { continue; }

    // skip devices that cannot back an optimal-tiled color target with transfer support
    var width: u32 = 0;
    var height: u32 = 0;
    let limits = vk::image_limits(physical, TARGET_FORMAT, TARGET_USAGE, width, height);
    guard limits == vk::SUCCESS else { continue; }

    let family = find_graphics_family(physical);
    guard family >= 0 else { continue; }

    let result = vk::create_device(physical, family as u32, rendering, sync, device.handle);
    guard check_result("vkCreateDevice", result) else { return false; }

    device.max_width = min(width, props.framebuffer_width);
    device.max_height = min(height, props.framebuffer_height);
    device.family = family as u32;
    vk::get_queue(device.handle, device.family, device.queue);
    device.memory_count = vk::memory_type_flags(physical, device.memory_flags);

    if log::enabled(log::Level.Info) {
      var line = log::begin(log::Level.Info, "render");
      log::text(line, "opened Vulkan device");
      log::kv_str(line, "gpu", vk::property_text(props.name));
      log::kv_str(line, "driver", vk::property_text(props.driver));
      log::kv_str(line, "version", vk::property_text(props.info));
      log::kv_u64(line, "family", device.family);
      log::finish(line);
    }

    return true;
  }

  log::error("render", "no compatible Vulkan 1.3 graphics device");
  return false;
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
    device.family = 0;
  }

  device.memory_count = 0;
  device.max_width = 0;
  device.max_height = 0;

  if device.instance != 0 {
    vk::destroy_instance(device.instance);
    device.instance = 0;
  }
}
