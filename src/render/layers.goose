// Retained textures follow surface generations across stacking changes.
namespace render;

import os;

import .staging;
import native.vulkan;
import src.core.dispatch;
import src.core.state;
import src.geom.geom;
import src.log.log;
import src.scene.damage;
import src.scene.latch;
import src.wire.server;

namespace vk = vulkan;

struct Layer {
  surface: core::Handle,
  source: vk::Buffer = 0,
  previous: scene::Snapshot = scene::Snapshot {},
  area: geom::Rect = geom::Rect {},
  restore: vk::Image = 0,
  texture: Texture = Texture {},
  staging: DirectStaging = DirectStaging {},
}

// Pin after acquisition. A failed preparation unwinds every pin without repaint credit.
fn latch_frame(
  srv: wire::Server&, tx: slice_pool<u8>&, out: Renderer&, state: core::State&, frame: Frame&,
) -> bool {
  if log::frame_trace_enabled() { out.trace.wake_ns = clock_ns(); }
  var next = state.desktop.bottom;
  while core::is_set(next) {
    let handle = next;
    let current = core::live_slot(state.surfaces, handle);
    guard current else { return false; }
    next = current.window.above;
    if !current.visible || srv.clients[current.client_slot].closing { continue; }

    let empty = scene::Snapshot {};
    let snap = scene::latch(state, handle, empty, out.scale120);
    guard core::is_set(snap.image) else { return false; }
    out.pending.push(snap);
    if snap.pixels.width as u32 > out.pipeline.max_width || snap.pixels.height as u32 > out.pipeline.max_height {
      wire::post_error(
        srv, tx, current.client_slot, wire::DISPLAY_ID, wl::DISPLAY_ERROR_NO_MEMORY, "SHM exceeds texture limits",
      );
      return false;
    }
    frame.snapshot = snap;
  }
  frame.is_clear = out.pending.len == 0;
  return true;
}

// Compare paint positions. A reordered pair damages both footprints even without a new image.
fn damage_stack(out: Renderer&, state: core::State&) {
  for i in max(out.pending.len, out.painted.len) {
    let prev = if i < out.painted.len { out.painted[i] } else { scene::Snapshot {} };
    let next = if i < out.pending.len { out.pending[i] } else { scene::Snapshot {} };
    let same = core::same_handle(prev.surface, next.surface);
    if same && prev.commit == next.commit && prev.bounds.x == next.bounds.x && prev.bounds.y == next.bounds.y &&
      prev.bounds.width == next.bounds.width && prev.bounds.height == next.bounds.height { continue; }

    let current = core::live_slot(state.surfaces, next.surface);
    for &target in out.targets {
      let extent = geom::rect(0, 0, target.width as i32, target.height as i32);
      if current && same && out.scale120 == 120 {
        scene::damage_surface(target.history, extent, prev, next, current.current.damage);
      } else {
        scene::damage_move(target.history, extent, prev.bounds, next.bounds);
      }
    }
  }
}

fn release_pins(state: core::State&, snapshots: const scene::Snapshot[:], retired: bool) {
  for snap in snapshots {
    let image = core::live_slot(state.shm_images, snap.image);
    if image && image.direct_slot >= 0 { state.direct_slots.slots[image.direct_slot].in_flight = false; }
    let _ = core::release_shm_image(state, snap.image);
    if retired {
      let surface = core::live_slot(state.surfaces, snap.surface);
      if surface && core::same_handle(surface.window.toplevel, snap.toplevel) {
        surface.painted = max(surface.painted, snap.commit);
      }
    }
  }
}

fn close_layers(device: const Device&, out: Renderer&) {
  for &layer in out.layers {
    close_texture(device, layer.texture);
    close_direct_staging(device, layer.staging);
  }
  out.layers.clear();
}

// Transfer ownership across single-window and multi-window frames after the previous fence.
fn reconcile_layers(device: const Device&, out: Renderer&) {
  if out.pending.len <= 1 {
    if out.layers.len == 0 { return; }
    for &layer in out.layers {
      if out.pending.len == 1 && core::same_handle(layer.surface, out.pending[0].surface) {
        out.texture = layer.texture;
        layer.texture = Texture {};
        out.tex_surface = layer.surface;
        out.tex_image = layer.previous.image;
        out.tex_commit = layer.previous.commit;
        out.tex_epoch = out.epoch;
      }
    }
    close_layers(device, out);
    return;
  }

  if out.texture.image != 0 {
    out.layers.push(Layer {
      surface: out.last.surface,
      previous: if core::same_handle(out.tex_image, out.last.image) { out.last } else { scene::Snapshot {} },
      texture: out.texture,
      ..
    });
    out.texture = Texture {};
  }

  // steady stacks already have a cache entry at each paint position
  if out.layers.len == out.pending.len {
    var matched = true;
    for snap, i in out.pending {
      if !core::same_handle(snap.surface, out.layers[i].surface) {
        matched = false;
        break;
      }
    }
    if matched { return; }
  }

  // free departed windows before allocating new textures. Never cache past the mapped set.
  var kept: i64 = 0;
  for i in out.layers.len {
    var keep = false;
    for snap in out.pending {
      if core::same_handle(snap.surface, out.layers[i].surface) {
        keep = true;
        break;
      }
    }
    if keep {
      if kept != i { out.layers[kept] = out.layers[i]; }
      kept += 1;
    } else {
      close_texture(device, out.layers[i].texture);
      close_direct_staging(device, out.layers[i].staging);
    }
  }
  while out.layers.len > kept { let _ = out.layers.pop(); }
}

fn prepare_layers(device: const Device&, out: Renderer&, state: core::State&) -> bool {
  out.quads.clear();
  for snap, i in out.pending {
    var index = i;
    while index < out.layers.len && !core::same_handle(out.layers[index].surface, snap.surface) { index += 1; }
    if index == out.layers.len {
      out.layers.push(Layer {
        surface: snap.surface,
        ..
      });
    }
    if index != i {
      let tmp = out.layers[index];
      out.layers[index] = out.layers[i];
      out.layers[i] = tmp;
    }

    let layer .= out.layers[i];
    let img = core::live_slot(state.shm_images, snap.image);
    guard img else { return false; }
    let w = img.width as u32;
    let h = img.height as u32;
    let texture .= layer.texture;
    if texture.width != w || texture.height != h || texture.format != img.format {
      close_texture(device, texture);
      guard open_sampled_texture(device, out.pipeline, w, h, img.format, texture) else { return false; }
      layer.previous = scene::Snapshot {};
    }

    layer.source = 0;
    layer.restore = 0;
    if out.saved != 0 && out.saved_epoch == out.epoch && core::same_handle(out.saved_image, snap.image) &&
      core::same_handle(out.saved_surface, snap.surface) {
        layer.restore = out.saved;
    } else if !core::same_handle(layer.previous.image, snap.image) {
      layer.area = upload_damage(state, img, layer.previous, snap);
      var upload = Frame {};
      guard stage_pixels(device, out, state, img, layer.staging, upload) else { return false; }
      layer.source = upload.src_buf;
    }
    out.quads.push(Quad {
      descriptor: texture.descriptor,
      bounds: snap.bounds,
      clip: snap.bounds,
      transform: snap.mapping.transform,
    });
  }
  if core::is_set(out.tex_surface) || out.saved != 0 { invalidate_replays(out); }
  return true;
}

fn record_layers(out: Renderer&, target: const Target&, result: SubmitOutcome&) {
  let cmd = out.gfx_cmd;
  if out.query_pool != 0 { vk::write_timestamp(cmd, vk::STAGE_TOP_OF_PIPE, out.query_pool, 0); }
  for &layer in out.layers {
    if layer.restore != 0 {
      restore_texture_from_saved(cmd, layer.restore, layer.texture);
      out.restores += 1;
      continue;
    }
    if layer.source == 0 { continue; }
    let texture .= layer.texture;
    record_upload(cmd, texture, layer.source, layer.area);
    let _ = finish_texture_upload_barrier(cmd, texture, target, false);
    result.upload_bytes += if layer.area.width > 0 {
      (layer.area.width as i64) * layer.area.height * 4
    } else {
      (texture.width as i64) * texture.height * 4
    };
  }
  if out.query_pool != 0 { vk::write_timestamp(cmd, vk::STAGE_COPY, out.query_pool, 1); }
  result.coverage = finish_composite(cmd, out.pipeline, target, out.quads, CompositeOptions {}, out.query_pool);
}
