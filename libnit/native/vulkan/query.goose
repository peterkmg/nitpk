// Vulkan timestamp query pool and calibrated host/device clock bindings.
namespace vulkan;

extern fn destroy_query_pool(device: Device, pool: QueryPool, allocator: u64 = 0) = "vkDestroyQueryPool";

extern fn reset_query_pool(cmd: CommandBuffer, pool: QueryPool, first: u32, count: u32) = "vkCmdResetQueryPool";

extern fn reset_host(device: Device, pool: QueryPool, first: u32, count: u32) = "vkResetQueryPool";

extern fn write_timestamp(cmd: CommandBuffer, stage: u64, pool: QueryPool, query: u32) = "vkCmdWriteTimestamp2";

extern fn create_timestamp_pool(device: Device, count: u32, pool: QueryPool&) -> i32 = "shim_vk_create_timestamp_pool";

extern fn read_timestamps_raw(
  device: Device,
  pool: QueryPool,
  first: u32,
  count: u32,
  values: u64&,
  avail: u64&,
) -> i32 = "shim_vk_read_timestamps";

extern fn calibrated_domains_supported(
  instance: Instance,
  physical: PhysicalDevice,
  use_khr: u32,
  supported: u32&,
) -> i32 = "shim_vk_calibrated_domains_supported";

extern fn load_calibrated_fn(device: Device, use_khr: u32) -> u64 = "shim_vk_load_calibrated_fn";

extern fn get_calibrated_timestamps(
  device: Device,
  fn_token: u64,
  device_ticks: u64&,
  host_ns: u64&,
  max_dev_ns: u64&,
) -> i32 = "shim_vk_get_calibrated_timestamps";

// Reads asynchronous 64-bit timestamp query results with availability flags without waiting.
//
// **Parameters**
//
// - `device` — Logical device owning the query pool.
// - `pool` — Timestamp query pool.
// - `first` — First query slot index to read.
// - `values` — Output slice for raw GPU ticks (`values.len == avail.len`, `1..=8`).
// - `avail` — Output slice for per-query availability flags (`!= 0` when written).
//
// **Returns**
//
// `SUCCESS`, `NOT_READY`, or a Vulkan error code.
fn read_timestamps(device: Device, pool: QueryPool, first: u32, values: u64[:], avail: u64[:]) -> i32 {
  guard values.len > 0 && values.len == avail.len && values.len <= 8 else { return ERROR_INITIALIZATION_FAILED; }

  return read_timestamps_raw(device, pool, first, values.len as u32, values[0], avail[0]);
}
