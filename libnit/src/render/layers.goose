// Retained textures follow surface generations across stacking changes.
namespace render;

import os;

import .caption;
import .staging;
import native.vulkan;
import src.ds.handle;
import src.geom.geom;
import src.log.log;
import src.scene.damage;
import src.scene.latch;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;

namespace vk = vulkan;

struct Layer {
  surface: ds::Handle,
  source: vk::Buffer = 0,
  previous: scene::Snapshot = scene::Snapshot {},
  area: geom::Rect = geom::Rect {},
  restore: vk::Image = 0,
  texture: Texture = Texture {},
  staging: DirectStaging = DirectStaging {},
  caption: CaptionTexture = CaptionTexture {},
}

// Result of latching the committed paint stack for a single frame submission.
enum LatchStatus {
  Ready,
  ExceedsLimits { client_slot: i32 },
  Unavailable,
}

// Pin after acquisition. A failed preparation unwinds every pin without repaint credit.
fn latch_frame(
  srv: server::Server&,
  out: Renderer&,
  state: wayland::State&,
  frame: Frame&,
) -> LatchStatus {
  out.scale120 = state.output.scale120 as i32;
  let pending .= out.pending();

  if log::frame_trace_enabled() {
    out.trace.wake_ns = clock_ns();
  }

  wayland::collect_paint_order(srv, state, out.surfaces);

  for handle in out.surfaces {
    let empty = scene::Snapshot {};
    let snap = scene::latch(state, handle, empty, out.scale120);
    guard snap.image.is_set() else { return LatchStatus.Unavailable; }

    pending.push(snap);

    if snap.pixels.width as u32 > out.pipeline.max_width || snap.pixels.height as u32 > out.pipeline.max_height {
      let current = state.surfaces.live_slot(handle);
      guard current else { return LatchStatus.Unavailable; }
      return LatchStatus.ExceedsLimits { client_slot: current.client_slot };
    }
  }

  frame.is_clear = pending.len == 0;
  if !frame.is_clear { frame.snapshot = pending[pending.len - 1]; }

  return LatchStatus.Ready;
}

// Compare paint positions. A reordered pair damages both footprints even without a new image.
fn damage_stack(out: Renderer&, state: wayland::State&) {
  let painted .= out.painted();
  let pending .= out.pending();

  for i in max(pending.len, painted.len) {
    let prev = if i < painted.len { painted[i] } else { scene::Snapshot {} };
    let next = if i < pending.len { pending[i] } else { scene::Snapshot {} };
    let change = scene::surface_change(prev, next);
    if change == scene::SurfaceChange.Unchanged { continue; }

    if change == scene::SurfaceChange.Caption {
      for &target in out.targets {
        let extent = geom::Rect { width: target.width as i32, height: target.height as i32 };
        target.history.damage_rect(extent, scene::title_bounds(next.frame), geom::apply_region_rect);
      }
      continue;
    }

    let current: wayland::Surface? = if change != scene::SurfaceChange.Move && out.scale120 == scene::SCALE_DENOM {
      state.surfaces.live_slot(next.surface)
    } else {
      null
    };

    let full = current && scene::needs_full_damage(change, prev, next, current.current.damage);

    for &target in out.targets {
      let extent = geom::Rect { width: target.width as i32, height: target.height as i32 };

      if current {
        target.history.damage_stationary(extent, prev, next, current.current.damage, full);
      } else {
        target.history.damage_move(extent, prev.footprint(), next.footprint());
      }
    }
  }
}

fn release_pins(state: wayland::State&, snapshots: const scene::Snapshot[:], retired: bool) {
  for snap in snapshots {
    let _ = state.release_content(snap.image, true);

    if retired {
      let surface = state.surfaces.live_slot(snap.surface);
      if surface && surface.window.toplevel.same_handle(snap.toplevel) {
        surface.painted = max(surface.painted, snap.commit);
      }
    }
  }
}

fn close_layers(device: const Device&, out: Renderer&) {
  for &layer in out.layers {
    device.close_caption(layer.caption);
    device.close_texture(layer.texture);
    device.close_direct_staging(layer.staging);
  }

  out.layers.clear();
}

// Collapses cached multi-window layers back into the single-window texture cache when `<= 1`
// surface remains mapped.
fn collapse_single_layer(device: const Device&, out: Renderer&) {
  if out.layers.len == 0 { return; }

  out.invalidate_command_caches();

  let pending .= out.pending();
  for &layer in out.layers {
    if pending.len == 1 && layer.texture.image != 0 && layer.surface.same_handle(pending[0].surface) {
      out.texture = layer.texture;
      layer.texture = Texture {};
      out.tex_surface = layer.surface;
      out.tex_image = layer.previous.image;
      out.tex_commit = layer.previous.commit;
      out.tex_epoch = out.epoch;
    }
  }

  device.close_layers(out);
}

// Frees layer caches for surfaces that left `out.pending()` and compacts the surviving entries.
fn prune_stale_layers(device: const Device&, out: Renderer&) {
  let pending .= out.pending();
  var kept: i64 = 0;
  for i in out.layers.len {
    var keep = false;
    for snap in pending {
      if snap.surface.same_handle(out.layers[i].surface) {
        keep = true;
        break;
      }
    }

    if keep {
      if kept != i { out.layers[kept] = out.layers[i]; }
      kept += 1;
    } else {
      device.close_caption(out.layers[i].caption);
      device.close_texture(out.layers[i].texture);
      device.close_direct_staging(out.layers[i].staging);
    }
  }

  while out.layers.len > kept { let _ = out.layers.pop(); }
}

// Transfer ownership across single-window and multi-window frames after the previous fence.
fn reconcile_layers(device: const Device&, out: Renderer&) {
  if !out.needs_layers() {
    device.collapse_single_layer(out);
    return;
  }

  if out.texture.image != 0 {
    out.invalidate_command_caches();
    out.layers.push(Layer {
      surface: out.last.surface,
      previous: if out.tex_image.same_handle(out.last.image) { out.last } else { scene::Snapshot {} },
      texture: out.texture,
      ..
    });

    out.texture = Texture {};
  }
}

// The prefix before i is already in paint order and survives pruning.
fn align_layer(device: const Device&, out: Renderer&, surface: ds::Handle, i: i64, pruned: bool&) {
  var index = i;
  while index < out.layers.len && !out.layers[index].surface.same_handle(surface) {
    if !pruned {
      device.prune_stale_layers(out);
      pruned = true;
      continue;
    }

    index += 1;
  }

  if index == out.layers.len {
    out.layers.push(Layer { surface: surface, .. });
  }

  if index != i {
    let tmp = out.layers[index];
    out.layers[index] = out.layers[i];
    out.layers[i] = tmp;
  }
}

fn stage_layer(
  device: const Device&,
  out: Renderer&,
  state: wayland::State&,
  layer: Layer&,
  snap: const scene::Snapshot&,
  img: wayland::Content&,
) -> bool {
  let w = img.width as u32;
  let h = img.height as u32;
  let texture .= layer.texture;

  if texture.width != w || texture.height != h || texture.format != img.format {
    device.close_texture(texture);
    guard device.open_sampled_texture(out.pipeline, w, h, img.format, texture) else { return false; }

    layer.previous = scene::Snapshot {};
  }

  layer.source = 0;
  layer.restore = 0;
  if out.saved != 0
    && out.saved_epoch == out.epoch
    && out.saved_image.same_handle(snap.image)
    && out.saved_surface.same_handle(snap.surface) {
      layer.restore = out.saved;
  } else if !layer.previous.image.same_handle(snap.image) {
    layer.area = state.upload_damage(img, layer.previous, snap);

    var upload = Frame {};
    guard device.stage_pixels(out, state, img, layer.staging, upload) else { return false; }

    layer.source = upload.src_buf;
  }
  return true;
}

fn prepare_layers(device: const Device&, out: Renderer&, state: wayland::State&) -> bool {
  let pending .= out.pending();
  out.quads.clear();
  out.read_attempt += 1;

  // prune before allocating for a changed stack, skipping a separate scan on steady frames
  var pruned = out.layers.len != pending.len;
  if pruned { device.prune_stale_layers(out); }

  for snap, i in pending {
    device.align_layer(out, snap.surface, i, pruned);
    let layer .= out.layers[i];
    let img = state.contents.live_slot(snap.image);
    guard img else { return false; }

    var view: vk::ImageView = 0;
    if snap.imported.is_set() {
      view = out.read_import(state, snap.imported);
      guard view != 0 else { return false; }
      if layer.texture.image != 0 { device.close_texture(layer.texture); }
      layer.source = 0;
      layer.restore = 0;
    } else {
      guard device.stage_layer(out, state, layer, snap, img) else { return false; }
      view = layer.texture.view;
    }

    out.quads.push(Quad {
      view: view,
      bounds: snap.bounds,
      clip: snap.bounds,
      frame: snap.frame,
      sample: snap.sample_rect(),
      transform: snap.mapping.transform,
    });

    if snap.frame.caption != 0 || layer.caption.texture.image != 0 {
      guard device.prepare_caption(out, state, layer, snap) else { return false; }
    }
  }

  if out.tex_surface.is_set() || out.saved != 0 {
    out.invalidate_replays();
  }

  return true;
}

fn record_layers(out: Renderer&, target: const Target&, result: SubmitOutcome&, family: u32) {
  let cmd = out.gfx_cmd;
  if out.query_pool != 0 {
    vk::write_timestamp(cmd, vk::STAGE_TOP_OF_PIPE, out.query_pool, 0);
  }

  for reader in out.readers { vk::dma_acquire(cmd, reader.image, family); }

  for &layer in out.layers {
    if layer.caption.upload {
      let strip .= layer.caption.texture;
      record_upload(cmd, strip, layer.caption.staging.buffer, geom::Rect {});
      let _ = finish_texture_upload_barrier(cmd, strip, target, Redraw.Skip);
      result.upload_bytes += (strip.width as i64) * strip.height * 4;
    }

    if layer.restore != 0 {
      restore_texture_from_saved(cmd, layer.restore, layer.texture);
      out.restores += 1;
      continue;
    }

    if layer.source == 0 { continue; }

    let texture .= layer.texture;
    record_upload(cmd, texture, layer.source, layer.area);

    let _ = finish_texture_upload_barrier(cmd, texture, target, Redraw.Skip);

    result.upload_bytes += if layer.area.width > 0 {
      (layer.area.width as i64) * layer.area.height * 4
    } else {
      (texture.width as i64) * texture.height * 4
    };
  }

  if out.query_pool != 0 {
    vk::write_timestamp(cmd, vk::STAGE_COPY, out.query_pool, 1);
  }

  let opts = CompositeOptions { redraw: target.redraw_mode(), .. };
  if out.effects.pipeline.parameters != 0 {
    result.coverage = finish_composite(cmd, out.effects.pipeline, target, out.clear_color, out.quads, opts);
  } else {
    result.coverage = finish_composite(cmd, out.pipeline, target, out.clear_color, out.quads, opts);
  }

  for reader in out.readers { vk::dma_release(cmd, reader.image, family); }

  if out.query_pool != 0 {
    vk::write_timestamp(cmd, vk::STAGE_ALL_COMMANDS, out.query_pool, 2);
  }
}
