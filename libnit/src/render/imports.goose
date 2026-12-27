// External images belong to the importing device. Each layer borrows a view for a pinned commit.
namespace render;

import os;

import .texture;
import native.linux;
import native.vulkan;
import src.ds.handle;
import src.log.log;
import src.platform.os;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;

namespace vk = vulkan;

struct ImportedImage {
  gen: u32 = 0,
  texture: Texture = Texture {},
  read_attempt: u64 = 0,
}

struct Reader {
  image: vk::Image,
  fd: i32,
}

// A driver rejecting optional import extensions must still be able to serve SHM.
fn open_logical(
  device: Device&,
  physical: vk::PhysicalDevice,
  extensions: const vk::Extension[:],
  bytes: u8[>..]&,
  config: vk::DeviceConfig&,
  sync_fd: bool,
) -> bool {
  let count = config.ext_count;
  let length = bytes.len;
  let drm = probe_imports(physical, extensions, bytes, config.ext_count, sync_fd && device.surface == 0);
  var result = vk::create_device_with(physical, config, bytes, device.handle);
  if result != vk::SUCCESS && drm != 0 {
    config.ext_count = count;
    result = vk::create_device_with(physical, config, bytes[..length], device.handle);
    device.drm_device = 0;
  } else {
    device.drm_device = drm;
  }

  return check_result("vkCreateDevice", result);
}

fn probe_imports(
  physical: vk::PhysicalDevice,
  extensions: const vk::Extension[:],
  bytes: u8[>..]&,
  count: u32&,
  enabled: bool,
) -> u64 {
  guard enabled else { return 0; }
  const for <Name> in [
    "VK_EXT_physical_device_drm",
    "VK_KHR_external_memory_fd",
    "VK_EXT_external_memory_dma_buf",
    "VK_EXT_image_drm_format_modifier",
    "VK_EXT_queue_family_foreign"
  ] {
    guard extensions.has_extension(Name) else { return 0; }
  }

  var major_id: u32 = 0;
  var minor_id: u32 = 0;
  guard vk::drm_device(physical, major_id, minor_id) != 0 else { return 0; }
  guard (vk::dma_features(physical, vk::FORMAT_BGRA8_UNORM, 0) & 4) != 0 else { return 0; }

  vk::append_extension(bytes, "VK_EXT_physical_device_drm");
  vk::append_extension(bytes, "VK_KHR_external_memory_fd");
  vk::append_extension(bytes, "VK_EXT_external_memory_dma_buf");
  vk::append_extension(bytes, "VK_EXT_image_drm_format_modifier");
  vk::append_extension(bytes, "VK_EXT_queue_family_foreign");
  count += 5;
  return linux::device_number(major_id, minor_id);
}

fn import_texture(device: const Device&, item: const wayland::DmaStorage&, texture: Texture&) -> bool {
  let width = item.width as u32;
  let height = item.height as u32;
  let handle = device.handle;
  guard width <= device.max_width && height <= device.max_height else { return false; }
  let types = vk::dma_types(handle, item.fd);
  guard types != 0 else { return false; }

  var opened = false;
  defer if !opened { device.close_texture(texture); }
  let format = vk::FORMAT_BGRA8_UNORM;
  guard vk::dma_image(handle, format, width, height, item.stride as u32, texture.image) == vk::SUCCESS else {
    return false;
  }

  var size: u64 = 0;
  var bits: u32 = 0;
  vk::image_requirements(handle, texture.image, size, bits);
  guard size > 0 && size <= item.bytes as u64 else { return false; }
  let index = device.find_memory_type(bits & types, vk::MEMORY_DEVICE_LOCAL);
  guard index >= 0 else { return false; }

  // Vulkan consumes the duplicate only when the allocation succeeds.
  let fd = platform::dup_fd_cloexec(item.fd);
  guard fd >= 0 else { return false; }
  if vk::dma_memory(handle, texture.image, size, index as u32, fd, texture.memory) != vk::SUCCESS {
    platform::close_fd(fd);
    return false;
  }

  guard vk::bind_image_memory(handle, texture.image, texture.memory) == vk::SUCCESS else { return false; }
  guard vk::create_color_view(handle, texture.image, format, vk::SWIZZLE_IDENTITY, texture.view) == vk::SUCCESS else {
    return false;
  }
  texture.width = width;
  texture.height = height;
  texture.format = wayland::ShmFormat.Argb8888;
  opened = true;
  return true;
}

fn service_imports(device: const Device&, out: Renderer&, srv: server::Server&, state: wayland::State&) {
  for handle in state.dma_jobs {
    let item = state.dma_storage.live_slot(handle);
    guard item && !item.queued else { continue; }
    let slot = item.owner.slot;
    let client = srv.live_client(slot, item.owner.gen);
    guard client else { continue; }

    while out.imports.len <= handle.slot { out.imports.push(ImportedImage {}); }
    let entry .= out.imports[handle.slot];
    let start = if log::enabled(log::Level.Debug) { clock_ns() } else { 0 };
    item.imported = device.import_texture(item, entry.texture);
    if item.imported {
      entry.gen = handle.gen;
      state.dma_imports += 1;
    } else {
      state.dma_failures += 1;
    }
    log::debug("dmabuf", "import") {
      it.flag("ok", item.imported).int("bytes", item.bytes).int("ns", clock_ns() - start);
    };
    wayland::wake_dma_client(srv, slot);
  }
  state.dma_jobs.clear();
}

fn collect_imports(
  device: const Device&,
  out: Renderer&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&
) {
  for handle in state.dma_finished {
    let item = state.dma_storage.live_slot(handle);
    guard item else { continue; }
    item.queued = false;
    if item.uses > 0 { continue; }

    if item.buffer.is_set() {
      wayland::release_dma_buffer(srv, tx, state, item.buffer);
      continue;
    }

    if item.imported {
      let entry .= out.imports[handle.slot];
      device.close_texture(entry.texture);
      entry.gen = 0;
      entry.read_attempt = 0;
    }
    platform::close_fd(item.fd);
    state.dma_bytes -= item.bytes;
    state.dma_storage.release_slot(handle);
  }
  state.dma_finished.clear();
}

// The backend closes only after client teardown and confirmed GPU retirement.
fn close_imports(device: const Device&, out: Renderer&, state: wayland::State&) {
  for &entry in out.imports {
    if entry.gen != 0 { device.close_texture(entry.texture); }
  }
  out.imports.clear();
  out.readers.clear();
  for &item, i in state.dma_storage.items {
    if !item.active { continue; }
    platform::close_fd(item.fd);
    state.dma_bytes -= item.bytes;
    state.dma_storage.release_slot(ds::Handle { slot: i as i32, gen: item.gen });
  }
  state.dma_finished.clear();
  state.dma_jobs.clear();
  state.dma_device = 0;
}

fn read_import(out: Renderer&, state: wayland::State&, handle: ds::Handle) -> vk::ImageView {
  let item = state.dma_storage.live_slot(handle);
  guard item && item.imported && handle.slot < out.imports.len else { return 0; }
  let entry .= out.imports[handle.slot];
  guard entry.gen == handle.gen else { return 0; }

  // one ownership transfer per storage, even if several surfaces share it
  if entry.read_attempt != out.read_attempt {
    entry.read_attempt = out.read_attempt;
    out.readers.push(Reader { image: entry.texture.image, fd: item.fd });
  }
  return entry.texture.view;
}

fn publish_readers(out: Renderer&, fence: i32) {
  for reader in out.readers {
    if linux::dma_buf_add_reader(reader.fd, fence) < 0 {
      log::warn("dmabuf", "could not publish implicit reader fence");
    }
  }
}
