// Vulkan 1.4 common-path device selection, optional-feature isolation, and partial-setup cleanup.
namespace vulkan_test;

import goosetest;
import native.vulkan;
import src.render.device;
import src.render.target;
import tests.common.vulkan;

namespace vk = vulkan;

fn test_vulkan_1_4_partial_setup_cleanup(t: goosetest::Test&) {
  // mismatched display/window arguments fail cleanly without creating a Vulkan instance
  var bad = render::Device {};
  let req = render::DeviceRequests {
    timeline: false,
    calibrate: false,
    enable_dma: false,
    enable_sync_fd: false,
    effects: false,
  };
  t.assert_false(bad.open_device_with(1, 0, req));
  t.assert_eq(0, bad.instance);
  t.assert_eq(0, bad.handle);
  t.assert_false(bad.open_device_with(0, 1, req));
  t.assert_eq(0, bad.instance);

  // partial instance setup without a logical device unwinds cleanly via close_device
  var partial = render::Device {};
  var no_exts: u8[>..] = [];
  t.assert_eq(vk::SUCCESS, vk::create_instance(vk::API_1_4, no_exts, 0, partial.instance));
  t.assert_true(partial.instance != 0);
  partial.memory_count = 4;
  partial.max_width = 1024;
  partial.max_height = 768;

  partial.close_device();
  t.assert_eq(0, partial.instance);
  t.assert_eq(0, partial.surface);
  t.assert_eq(0, partial.physical);
  t.assert_eq(0, partial.handle);
  t.assert_eq(0, partial.memory_count);
  t.assert_eq(0, partial.max_width);
  t.assert_eq(0, partial.max_height);
}

fn test_vulkan_1_4_common_path_pixel_readback(t: goosetest::Test&) {
  let req = render::DeviceRequests {
    timeline: false,
    calibrate: false,
    enable_dma: false,
    enable_sync_fd: false,
    effects: false,
  };

  // common offscreen Vulkan 1.4 path works with all optional and vendor features off
  var device = render::Device {};
  t.assert_true(device.open_device_with(0, 0, req));
  defer device.close_device();

  t.assert_true(device.instance != 0);
  t.assert_true(device.handle != 0);
  t.assert_eq(0, device.surface);
  t.assert_eq(0, device.dma);
  t.assert_false(device.sync_fd_supported);
  t.assert_false(device.buffer_address);
  t.assert_false(device.timestamps.calibrated);

  // re-opening an already open device is rejected without disturbing live handles
  let live_instance = device.instance;
  let live_handle = device.handle;
  t.assert_false(device.open_device_with(0, 0, req));
  t.assert_eq(live_instance, device.instance);
  t.assert_eq(live_handle, device.handle);

  // verify pixel rendering on the vendor-free Vulkan 1.4 common path
  var target = render::Target {};
  t.assert_true(device.open_target(target, 14, 10));
  defer device.close_target(target);

  var pixels = default<u8[14 * 10 * 4]>();
  let pattern = vk_harness::Control.Pattern;
  let _ = vk_harness::draw_and_read(t, device, target, pattern, pixels);

  // red top-left rect (0..6, 0..4), green right rect (8..12, 2..6), blue bottom rect (2..10, 6..8)
  t.assert_eq(255, pixels[0]);
  t.assert_eq(0, pixels[1]);
  t.assert_eq(0, pixels[2]);
  t.assert_eq(0, pixels[3]);

  let green_off = (3 * 14 + 9) * 4;
  t.assert_eq(0, pixels[green_off]);
  t.assert_eq(255, pixels[green_off + 1]);
  t.assert_eq(0, pixels[green_off + 2]);
  t.assert_eq(255, pixels[green_off + 3]);

  let blue_off = (7 * 14 + 5) * 4;
  t.assert_eq(0, pixels[blue_off]);
  t.assert_eq(0, pixels[blue_off + 1]);
  t.assert_eq(255, pixels[blue_off + 2]);
  t.assert_eq(255, pixels[blue_off + 3]);
}
