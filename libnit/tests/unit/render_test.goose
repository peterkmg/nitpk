// Vulkan memory selection, surface configuration and presentation lifetimes.
namespace render_test;

import goosetest;
import native.vulkan;
import src.backend.nested.swapchain;
import src.log.log;
import src.render.device_probe;
import src.render.texture;
import tests.common.upload;

namespace vk = vulkan;

fn test_find_memory_type_checks_mask_and_flags(t: goosetest::Test&) {
  var device = render::Device {};
  let required = vk::MEMORY_HOST_VISIBLE | vk::MEMORY_HOST_COHERENT;
  device.memory_count = 32;
  device.memory_flags[0] = required;
  device.memory_flags[1] = vk::MEMORY_HOST_VISIBLE;
  device.memory_flags[31] = required | vk::MEMORY_DEVICE_LOCAL;

  // the resource excludes type 0 and type 1 is only a partial match
  t.assert_eq(31, device.find_memory_type(0x80000002, required));
  t.assert_eq(-1, device.find_memory_type(2, required));
  t.assert_eq(1, device.find_memory_type(2, vk::MEMORY_HOST_VISIBLE));

  // out-of-range memory_count fails cleanly without indexing past memory_flags
  device.memory_count = 33;
  t.assert_eq(-1, device.find_memory_type(0xFFFFFFFF, required));
}

fn test_swapchain_capabilities(t: goosetest::Test&) {
  var caps = vk::Capabilities {
    width: vk::VARIABLE_EXTENT,
    height: vk::VARIABLE_EXTENT,
    min_width: 8,
    min_height: 8,
    max_width: 800,
    max_height: 600,
    min_count: 2,
    max_count: 2,
    transform: 1,
    usage: vk::IMAGE_COLOR_ATTACHMENT,
    alpha: vk::ALPHA_OPAQUE,
  };

  let formats = [
    vk::SurfaceFormat { format: vk::FORMAT_BGRA8_UNORM },
    vk::SurfaceFormat { format: vk::FORMAT_RGBA8_UNORM, space: 1 },
    vk::SurfaceFormat { format: vk::FORMAT_RGBA8_UNORM },
  ];

  var config = vk::SwapchainConfig {};
  t.assert_true(render::choose_config(caps, formats[..2], 900, 2, config));
  t.assert_eq(vk::FORMAT_BGRA8_UNORM, config.format);
  t.assert_eq(800, config.width);
  t.assert_eq(8, config.height);
  t.assert_eq(2, config.count);

  caps.max_count = 0;
  caps.width = 700;
  caps.height = 500;
  t.assert_true(render::choose_config(caps, formats, 400, 300, config));
  t.assert_eq(vk::FORMAT_RGBA8_UNORM, config.format);
  t.assert_eq(700, config.width);
  t.assert_eq(500, config.height);
  t.assert_eq(3, config.count);
  t.assert_eq(vk::FIFO, config.mode);
  t.assert_eq(0, config.clipped);

  let valid = config;
  t.assert_false(render::choose_config(caps, formats[1..2], 400, 300, config));

  caps.usage = vk::IMAGE_TRANSFER_SRC;
  t.assert_false(render::choose_config(caps, formats, 400, 300, config));

  caps.usage = vk::IMAGE_COLOR_ATTACHMENT;
  caps.alpha = 0;
  t.assert_false(render::choose_config(caps, formats, 400, 300, config));

  caps.alpha = vk::ALPHA_OPAQUE;
  caps.width = 0;
  t.assert_false(render::choose_config(caps, formats, 400, 300, config));
  t.assert_struct_eq(valid, config);
}

fn test_rejected_present_still_owns_its_wait(t: goosetest::Test&) {
  let acquired = [vk::SUCCESS, vk::SUBOPTIMAL];
  for result in acquired {
    t.assert_true(nested::has_image(result));
    t.assert_true(nested::has_present_wait(result));
  }

  let unavailable = [vk::NOT_READY, vk::TIMEOUT, vk::OUT_OF_DATE, vk::SURFACE_LOST];
  for result in unavailable {
    t.assert_false(nested::has_image(result));
  }

  t.assert_true(nested::has_present_wait(vk::OUT_OF_DATE));
  t.assert_true(nested::has_present_wait(vk::SURFACE_LOST));
  t.assert_false(nested::has_present_wait(-1));

  // a completed render alone cannot release views or reuse the semaphore
  var device = render::Device {};
  var out = nested::Presenter {};
  out.queued = true;
  t.assert_false(nested::replace_swapchain(device, out, 700, 500));
  t.assert_true(nested::present(device, out, 0, false) == nested::FrameResult.Failed);
}

fn test_visible_pixel_span(t: goosetest::Test&) {
  let bytes = default<u8[17]>();
  var view = wayland::PixelView {
    valid: true,
    width: 2,
    height: 2,
    stride: 9,
    bytes: bytes[..],
  };

  t.assert_true(vk_fixture::has_valid_rows(view));
  view.bytes = bytes[..16];
  t.assert_false(vk_fixture::has_valid_rows(view));

  view.stride = 7;
  t.assert_false(vk_fixture::has_valid_rows(view));

  view.stride = 8;
  view.valid = false;
  t.assert_false(vk_fixture::has_valid_rows(view));

  view.valid = true;
  view.height = 0;
  t.assert_false(vk_fixture::has_valid_rows(view));

  view.height = 2147483647;
  view.stride = 2147483647;
  t.assert_false(vk_fixture::has_valid_rows(view));

  view.width = 2147483647;
  t.assert_false(vk_fixture::has_valid_rows(view));
}

// Forces odd-offset packing (offsetof == 1) for Vulkan handles passed across the C boundary.
struct OddPackedHandles {
  lead: u8 = 0,
  instance: vk::Instance = 0,
  shader: vk::Shader = 0,
}

fn test_vulkan_shim_extension_and_shader_guards(t: goosetest::Test&) {
  var handles = OddPackedHandles {};
  var empty_ext: u8[>..] = [];

  // empty buffer with nonzero extension count must be rejected before vkCreateInstance
  t.assert_eq(vk::ERROR_EXTENSION_NOT_PRESENT, vk::create_instance(vk::API_1_4, empty_ext, 1, handles.instance));
  t.assert_eq(0, handles.instance);

  // unterminated extension bytes must be rejected
  let unterminated = "VK_KHR_surface";
  t.assert_eq(vk::ERROR_EXTENSION_NOT_PRESENT, vk::create_instance(vk::API_1_4, unterminated, 1, handles.instance));
  t.assert_eq(0, handles.instance);

  // packed extension list exceeding shim_vk_max_extensions (32) must be rejected
  var too_many: u8[>..] = [];
  for _ in 33 {
    vk::append_extension(too_many, vk::EXT_KHR_SURFACE);
  }
  t.assert_eq(vk::ERROR_EXTENSION_NOT_PRESENT, vk::create_instance(vk::API_1_4, too_many, 33, handles.instance));
  t.assert_eq(0, handles.instance);

  // invalid SPIR-V sizes must be rejected without touching Vulkan
  let odd_bytes: u8[3] = [1, 2, 3];
  t.assert_eq(vk::ERROR_INITIALIZATION_FAILED, vk::create_shader(0, empty_ext, handles.shader));
  t.assert_eq(vk::ERROR_INITIALIZATION_FAILED, vk::create_shader(0, odd_bytes, handles.shader));
  t.assert_eq(0, handles.shader);
}

// Builds a Vulkan extension descriptor with the given ASCII name.
fn make_extension(name: const u8[:]) -> vk::Extension {
  var ext = vk::Extension {};
  for byte, i in name {
    if i >= 255 { break; }
    ext.name[i] = byte;
  }
  return ext;
}

fn test_vulkan_1_4_version_and_loader_checks(t: goosetest::Test&) {
  let v13 = vk::make_api_version(0, 1, 3, 368);
  let v14 = vk::make_api_version(0, 1, 4, 0);
  let v14_patch = vk::make_api_version(0, 1, 4, 368);
  let v15 = vk::make_api_version(0, 1, 5, 0);
  let sc14 = vk::make_api_version(1, 1, 4, 0);

  t.assert_eq(vk::API_1_4, v14);
  t.assert_eq(0, vk::api_variant(v14_patch));
  t.assert_eq(1, vk::api_major(v14_patch));
  t.assert_eq(4, vk::api_minor(v14_patch));
  t.assert_eq(368, vk::api_patch(v14_patch));
  t.assert_eq(1, vk::api_variant(sc14));

  t.assert_false(vk::supports_1_4(vk::make_api_version(0, 1, 0, 0)));
  t.assert_false(vk::supports_1_4(vk::make_api_version(0, 1, 2, 290)));
  t.assert_false(vk::supports_1_4(vk::API_1_3));
  t.assert_false(vk::supports_1_4(v13));
  t.assert_false(vk::supports_1_4(sc14));

  t.assert_true(vk::supports_1_4(v14));
  t.assert_true(vk::supports_1_4(v14_patch));
  t.assert_true(vk::supports_1_4(v15));

  let saved_level = log::get_level();
  defer log::set_level(saved_level);
  log::set_level(log::Level.Off);

  t.assert_false(render::check_loader_version(v13));
  t.assert_false(render::check_loader_version(sc14));
  t.assert_true(render::check_loader_version(v14));
  t.assert_true(render::check_loader_version(v14_patch));
}

fn test_vulkan_capability_diagnostics(t: goosetest::Test&) {
  let full_core = vk::Features { rendering: 1, sync: 1, timeline: 1, host_query_reset: 1, push_descriptor: 1, .. };

  // API floor is evaluated before feature bits
  t.assert_true(render::evaluate_core_caps(vk::API_1_3, full_core, false) == render::DeviceReject.ApiVersion);
  t.assert_true(render::evaluate_core_caps(vk::API_1_4, full_core, false) == render::DeviceReject.None);
  t.assert_true(render::evaluate_core_caps(vk::API_1_4, full_core, true) == render::DeviceReject.None);

  var missing_push = full_core;
  missing_push.push_descriptor = 0;
  t.assert_true(
    render::evaluate_core_caps(vk::API_1_4, missing_push, false) == render::DeviceReject.MissingPushDescriptor,
  );

  var missing_render = full_core;
  missing_render.rendering = 0;
  t.assert_true(
    render::evaluate_core_caps(vk::API_1_4, missing_render, false) == render::DeviceReject.MissingDynamicRendering,
  );

  var missing_sync = full_core;
  missing_sync.sync = 0;
  t.assert_true(render::evaluate_core_caps(vk::API_1_4, missing_sync, false) == render::DeviceReject.MissingSync2);

  var missing_timeline = full_core;
  missing_timeline.timeline = 0;
  t.assert_true(render::evaluate_core_caps(vk::API_1_4, missing_timeline, false) == render::DeviceReject.None);
  t.assert_true(
    render::evaluate_core_caps(vk::API_1_4, missing_timeline, true) == render::DeviceReject.MissingTimelineSemaphore,
  );

  // WSI device extensions distinguish missing swapchain from missing presentation fences
  var empty: vk::Extension[>..] = [];
  t.assert_true(render::evaluate_wsi_extensions(empty) == render::DeviceReject.MissingSwapchain);

  let swapchain_only = [make_extension(vk::EXT_KHR_SWAPCHAIN)];
  t.assert_true(render::evaluate_wsi_extensions(swapchain_only) == render::DeviceReject.MissingPresentFenceExtension);

  let wsi_ready = [
    make_extension(vk::EXT_KHR_SWAPCHAIN),
    make_extension(vk::EXT_KHR_SWAPCHAIN_MAINTENANCE_1),
  ];
  t.assert_true(render::evaluate_wsi_extensions(wsi_ready) == render::DeviceReject.None);

  // diagnostic strings keep API floor, swapchain, and presentation fences distinct
  t.assert_true(
    render::reject_reason(render::DeviceReject.ApiVersion) !=
    render::reject_reason(render::DeviceReject.MissingPresentFenceExtension),
  );
  t.assert_true(
    render::reject_reason(render::DeviceReject.MissingPresentFenceExtension) !=
    render::reject_reason(render::DeviceReject.MissingPresentFenceFeature),
  );
  t.assert_true(
    render::reject_reason(render::DeviceReject.MissingSwapchain) !=
    render::reject_reason(render::DeviceReject.MissingPresentFenceExtension),
  );
}

fn test_wsi_extensions_and_device_skip_order(t: goosetest::Test&) {
  let all_wsi = [
    make_extension(vk::EXT_KHR_SURFACE),
    make_extension(vk::EXT_KHR_WAYLAND_SURFACE),
    make_extension(vk::EXT_KHR_GET_SURFACE_CAPABILITIES_2),
    make_extension(vk::EXT_KHR_SURFACE_MAINTENANCE_1),
  ];
  t.assert_eq("", render::find_missing_wsi_instance_ext(all_wsi));
  t.assert_eq(vk::EXT_KHR_SURFACE_MAINTENANCE_1, render::find_missing_wsi_instance_ext(all_wsi[..3]));
  t.assert_eq(vk::EXT_KHR_GET_SURFACE_CAPABILITIES_2, render::find_missing_wsi_instance_ext(all_wsi[..2]));
  t.assert_eq(vk::EXT_KHR_WAYLAND_SURFACE, render::find_missing_wsi_instance_ext(all_wsi[..1]));
  t.assert_eq(vk::EXT_KHR_SURFACE, render::find_missing_wsi_instance_ext(all_wsi[..0]));

  let saved_level = log::get_level();
  defer log::set_level(saved_level);
  log::set_level(log::Level.Off);

  // skip an unsuitable 1.3 first device and stop as soon as the 1.4 second device opens
  let devices: vk::PhysicalDevice[3] = [101, 102, 103];
  var visited: u64[>..] = [];
  let picked = render::select_device_from(devices) {
    physical => {
      visited.push(physical);
      if physical == 101 {
        render::DeviceReject.ApiVersion
      } else {
        render::DeviceReject.None
      }
    }
  };
  t.assert_true(picked);
  t.assert_eq(2, visited.len);
  t.assert_eq(101, visited[0]);
  t.assert_eq(102, visited[1]);

  // skip a device missing presentation fences and open the next suitable candidate
  visited.clear();
  let picked_wsi = render::select_device_from(devices) {
    physical => {
      visited.push(physical);
      if physical == 101 {
        render::DeviceReject.MissingPresentFenceFeature
      } else if physical == 102 {
        render::DeviceReject.MissingSwapchain
      } else {
        render::DeviceReject.None
      }
    }
  };
  t.assert_true(picked_wsi);
  t.assert_eq(3, visited.len);

  // return false cleanly when all candidates fail or the list is empty
  let failed = render::select_device_from(devices[..2]) {
    physical => if physical == 101 { render::DeviceReject.ApiVersion } else { render::DeviceReject.MissingSync2 }
  };
  t.assert_false(failed);
  let empty_failed = render::select_device_from(devices[..0]) {
    physical => render::DeviceReject.None
  };
  t.assert_false(empty_failed);
}
