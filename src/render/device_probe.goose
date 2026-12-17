// Physical-device capability probes for calibrated timestamps, DMA transfer queues, and SYNC_FD.
namespace render;

import native.vulkan;

namespace vk = vulkan;

// Checks whether the physical device exposes KHR or EXT calibrated timestamps supporting both
// device and `CLOCK_MONOTONIC` domains.
//
// **Parameters**
//
// - `instance` — Open Vulkan instance.
// - `physical` — Candidate physical device.
// - `use_khr` — Set to `true` when KHR is chosen, `false` for EXT.
//
// **Returns**
//
// `true` when calibrated timestamps are supported and usable.
fn probe_calibrated_timestamps(instance: vk::Instance, physical: vk::PhysicalDevice, use_khr: bool&) -> bool {
  use_khr = false;
  var count: u32 = 0;
  guard vk::extension_count(physical, count) == vk::SUCCESS && count > 0 else { return false; }

  var extensions: vk::Extension[>..] = [];
  guard vk::device_extensions(physical, count, extensions) == vk::SUCCESS else { return false; }

  var has_khr = false;
  var has_ext = false;
  for extension in extensions {
    let name = vk::property_text(extension.name);
    if name == vk::EXT_KHR_CALIBRATED_TIMESTAMPS { has_khr = true; }
    if name == vk::EXT_EXT_CALIBRATED_TIMESTAMPS { has_ext = true; }
  }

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
  var gran: u32[3] = [0; 3];
  vk::queue_family_count(physical, count);
  guard count > 1 && vk::queue_family_flags(physical, count, flags) == vk::SUCCESS else { return 0; }

  for i in 1..(count as i64) {
    if (flags[i] & 7) == 4 &&
      vk::queue_timestamp_bits(physical, i as u32, bits) == vk::SUCCESS && bits == 64 &&
      vk::queue_transfer_granularity(physical, i as u32, gran) == vk::SUCCESS &&
      gran[0] == 1 && gran[1] == 1 && gran[2] == 1 {
        return i as u32;
    }
  }
  return 0;
}

// Probes optional SYNC_FD external semaphore support for epoll-driven GPU fence retirement.
fn probe_sync_fd_ext(physical: vk::PhysicalDevice, dev_ext_bytes: u8[>..]&, dev_ext_count: u32&) -> bool {
  var ext_n: u32 = 0;
  var extensions: vk::Extension[>..] = [];
  guard vk::extension_count(physical, ext_n) == vk::SUCCESS && ext_n > 0 &&
    vk::device_extensions(physical, ext_n, extensions) == vk::SUCCESS else { return false; }

  for extension in extensions {
    if vk::property_text(extension.name) == vk::EXT_KHR_EXTERNAL_SEMAPHORE_FD &&
      vk::sync_fd_sem_supported(physical) != 0 {
        vk::append_extension(dev_ext_bytes, vk::EXT_KHR_EXTERNAL_SEMAPHORE_FD);
        dev_ext_count += 1;
        return true;
    }
  }
  return false;
}
