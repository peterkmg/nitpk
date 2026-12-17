// Vulkan instance, physical device queries, logical device, and queue bindings.
namespace vulkan;

const QUEUE_FAMILY_BYTES: i64 = 24;

// Vulkan fixes these three string capacities at 256 bytes including the terminator.
struct Properties {
  version: u32 = 0,
  framebuffer_width: u32 = 0,
  framebuffer_height: u32 = 0,
  timestamp_period: f32 = 0.0,
  name: u8[256] = [0; 256],
  driver: u8[256] = [0; 256],
  info: u8[256] = [0; 256],
}

// Core and optional device features queried and requested by Goose.
struct Features {
  rendering: u32 = 0,
  sync: u32 = 0,
  timeline: u32 = 0,
  swapchain_maintenance1: u32 = 0,
  host_query_reset: u32 = 0,
}

// Logical device creation parameters passed across the C ABI boundary.
struct DeviceConfig {
  family: u32 = 0,
  features: Features = Features {},
  ext_count: u32 = 0,
  transfer: u32 = 0,
}

struct Extension {
  name: u8[256] = [0; 256],
  version: u32 = 0,
}

extern fn destroy_instance(instance: Instance, allocator: u64 = 0) = "vkDestroyInstance";

extern fn destroy_device(device: Device, allocator: u64 = 0) = "vkDestroyDevice";

extern fn instance_version(version: u32&) -> i32 = "shim_vk_instance_version";

extern fn instance_extension_count(count: u32&) -> i32 = "shim_vk_instance_extension_count";

extern fn instance_extensions_raw(count: u32&, first: Extension&, bytes: u64) -> i32 = "shim_vk_instance_extensions";

extern fn create_instance_raw(
  version: u32, ext_bytes: const u8&, ext_len: u64, ext_count: u32, instance: Instance&,
) -> i32 = "shim_vk_create_instance";

extern fn physical_device_count(instance: Instance, count: u32&) -> i32 = "shim_vk_physical_device_count";

extern fn physical_devices_raw(
  instance: Instance, count: u32&, devices: PhysicalDevice&, bytes: u64,
) -> i32 = "shim_vk_physical_devices";

extern fn physical_properties(physical: PhysicalDevice, out: Properties&) = "shim_vk_physical_properties";

extern fn device_features(physical: PhysicalDevice, out: Features&) = "shim_vk_device_features";

extern fn maintenance_feature(physical: PhysicalDevice) -> u32 = "shim_vk_maintenance_feature";

extern fn queue_family_count(physical: PhysicalDevice, count: u32&) = "shim_vk_queue_family_count";

extern fn queue_family_flags_raw(
  physical: PhysicalDevice, count: u32&, scratch: u8&, scratch_bytes: u64, flags: u32&,
) -> i32 = "shim_vk_queue_family_flags";

extern fn queue_timestamp_bits_raw(
  physical: PhysicalDevice, family: u32, count: u32&, scratch: u8&, scratch_bytes: u64, bits: u32&,
) -> i32 = "shim_vk_queue_timestamp_bits";

extern fn queue_transfer_granularity_raw(
  physical: PhysicalDevice, family: u32, count: u32&, scratch: u8&, scratch_bytes: u64, extent: u32[3]&,
) -> i32 = "shim_vk_queue_transfer_granularity";

extern fn memory_type_flags(physical: PhysicalDevice, flags: u32[32]&) -> u32 = "shim_vk_memory_type_flags";

extern fn extension_count(physical: PhysicalDevice, count: u32&) -> i32 = "shim_vk_extension_count";

extern fn device_extensions_raw(
  physical: PhysicalDevice, count: u32&, first: Extension&, bytes: u64,
) -> i32 = "shim_vk_device_extensions";

extern fn create_device_raw(
  physical: PhysicalDevice,
  config: const DeviceConfig&,
  ext_bytes: const u8&,
  ext_len: u64,
  device: Device&,
) -> i32 = "shim_vk_create_device";

extern fn get_queue(device: Device, family: u32, queue: Queue&) = "shim_vk_get_queue";

extern fn image_limits(
  physical: PhysicalDevice,
  format: i32,
  usage: u32,
  width: u32&,
  height: u32&,
) -> i32 = "shim_vk_image_limits";

extern fn sync_fd_sem_supported(physical: PhysicalDevice) -> u32 = "shim_vk_sync_fd_sem_supported";

extern fn load_sem_fd_fn(device: Device) -> u64 = "shim_vk_load_sem_fd_fn";

// Creates a Vulkan instance with caller-selected NUL-terminated extension names.
//
// **Parameters**
//
// - `version` — Requested Vulkan API version.
// - `extensions` — Packed NUL-terminated extension names built with `append_extension`.
// - `ext_count` — Number of extension names in `extensions`.
// - `instance` — Receives the created instance handle on success.
//
// **Returns**
//
// `SUCCESS` on creation, or the Vulkan error code.
fn create_instance(version: u32, extensions: const u8[:], ext_count: u32, instance: Instance&) -> i32 {
  var empty: u8 = 0;

  if extensions.len == 0 {
    return create_instance_raw(version, empty, 0, ext_count, instance);
  }

  return create_instance_raw(version, extensions[0], extensions.len as u64, ext_count, instance);
}

// Creates a logical device with caller-selected features and NUL-terminated extension names.
//
// **Parameters**
//
// - `physical` — Selected physical device.
// - `family` — Graphics queue family index.
// - `features` — Core and extension feature flags enabled by Goose.
// - `extensions` — Packed NUL-terminated device extension names built with `append_extension`.
// - `ext_count` — Number of extension names in `extensions`.
// - `device` — Receives the created logical device handle on success.
//
// **Returns**
//
// `SUCCESS` on creation, or the Vulkan error code.
fn create_device(
  physical: PhysicalDevice,
  family: u32,
  features: const Features&,
  extensions: const u8[:],
  ext_count: u32,
  device: Device&,
) -> i32 {
  let config = DeviceConfig {
    family: family,
    features: features,
    ext_count: ext_count,
  };
  return create_device_with(physical, config, extensions, device);
}

// Creates a logical device from a populated `DeviceConfig`, including an optional transfer queue family.
fn create_device_with(
  physical: PhysicalDevice,
  config: const DeviceConfig&,
  extensions: const u8[:],
  device: Device&,
) -> i32 {
  var empty: u8 = 0;

  if extensions.len == 0 {
    return create_device_raw(physical, config, empty, 0, device);
  }

  return create_device_raw(physical, config, extensions[0], extensions.len as u64, device);
}

// Enumerates physical devices into a caller-owned Goose buffer with alignment slack.
//
// **Parameters**
//
// - `instance` — Open Vulkan instance.
// - `count` — Input capacity and output device count.
// - `devices` — Caller-owned array resized to hold the returned handles.
//
// **Returns**
//
// `SUCCESS`, `INCOMPLETE`, or the Vulkan error code.
fn physical_devices(instance: Instance, count: u32&, devices: PhysicalDevice[>..]&) -> i32 {
  guard count > 0 else {
    devices.clear();
    return SUCCESS;
  }

  let slots = (count as i64) + 1;
  devices.resize(slots, 0);

  let status = physical_devices_raw(instance, count, devices[0], (slots * 8) as u64);
  if status == SUCCESS || status == INCOMPLETE {
    devices.resize(count as i64, 0);
  }

  return status;
}

// Reads queue family capability flags using a caller-owned Goose scratch buffer.
//
// **Parameters**
//
// - `physical` — Candidate physical device.
// - `count` — Input capacity and output queue family count.
// - `flags` — Caller-owned array populated with `VkQueueFlags` per family.
//
// **Returns**
//
// `SUCCESS` on completion, or an error code if the scratch buffer cannot hold the query.
fn queue_family_flags(physical: PhysicalDevice, count: u32&, flags: u32[>..]&) -> i32 {
  guard count > 0 else {
    flags.clear();
    return SUCCESS;
  }

  flags.resize(count as i64, 0);

  var scratch: u8[>..] = [];
  scratch.resize(count * QUEUE_FAMILY_BYTES + 4, 0);

  let status = queue_family_flags_raw(physical, count, scratch[0], scratch.len as u64, flags[0]);
  if status == SUCCESS {
    flags.resize(count as i64, 0);
  }

  return status;
}

// Enumerates instance extensions into a caller-owned Goose buffer with alignment slack.
//
// **Parameters**
//
// - `count`: Input capacity and output extension count.
// - `extensions`: Caller-owned array resized to hold the returned extension properties.
//
// **Returns**
//
// `SUCCESS`, `INCOMPLETE`, or the Vulkan error code.
fn instance_extensions(count: u32&, extensions: Extension[>..]&) -> i32 {
  guard count > 0 else {
    extensions.clear();
    return SUCCESS;
  }

  let slots = (count as i64) + 1;
  extensions.resize(slots, Extension {});

  let status = instance_extensions_raw(count, extensions[0], (slots * 260) as u64);
  if status == SUCCESS || status == INCOMPLETE {
    extensions.resize(count as i64, Extension {});
  }

  return status;
}

// Enumerates device extensions into a caller-owned Goose buffer with alignment slack.
//
// **Parameters**
//
// - `physical` — Candidate physical device.
// - `count` — Input capacity and output extension count.
// - `extensions` — Caller-owned array resized to hold the returned extension properties.
//
// **Returns**
//
// `SUCCESS`, `INCOMPLETE`, or the Vulkan error code.
fn device_extensions(physical: PhysicalDevice, count: u32&, extensions: Extension[>..]&) -> i32 {
  guard count > 0 else {
    extensions.clear();
    return SUCCESS;
  }

  let slots = (count as i64) + 1;
  extensions.resize(slots, Extension {});

  let status = device_extensions_raw(physical, count, extensions[0], (slots * 260) as u64);
  if status == SUCCESS || status == INCOMPLETE {
    extensions.resize(count as i64, Extension {});
  }

  return status;
}

// Reads `timestampValidBits` for a single queue family using caller-owned scratch storage.
//
// **Parameters**
//
// - `physical` — Selected physical device.
// - `family` — Queue family index to query.
// - `bits` — Receives `timestampValidBits` (`0` if timestamps are unsupported).
//
// **Returns**
//
// `SUCCESS` on completion, or a Vulkan error code.
fn queue_timestamp_bits(physical: PhysicalDevice, family: u32, bits: u32&) -> i32 {
  bits = 0;
  var count: u32 = 0;
  queue_family_count(physical, count);
  guard count > 0 && family < count else { return SUCCESS; }

  var scratch: u8[>..] = [];
  scratch.resize(count * QUEUE_FAMILY_BYTES + 4, 0);
  return queue_timestamp_bits_raw(physical, family, count, scratch[0], scratch.len as u64, bits);
}

// Reads `minImageTransferGranularity` `(width, height, depth)` for a single queue family.
//
// **Parameters**
//
// - `physical` — Selected physical device.
// - `family` — Queue family index to query.
// - `extent` — Receives `[width, height, depth]` on success.
//
// **Returns**
//
// `SUCCESS` on completion, or an error code if the family is unavailable.
fn queue_transfer_granularity(physical: PhysicalDevice, family: u32, extent: u32[3]&) -> i32 {
  extent = [0; 3];
  var count: u32 = 0;
  queue_family_count(physical, count);
  guard count > 0 && family < count else { return SUCCESS; }

  var scratch: u8[>..] = [];
  scratch.resize(count * QUEUE_FAMILY_BYTES + 4, 0);
  return queue_transfer_granularity_raw(physical, family, count, scratch[0], scratch.len as u64, extent);
}
