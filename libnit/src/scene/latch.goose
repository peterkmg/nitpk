// Immutable layers of a committed desktop revision and their output damage.
namespace scene;

import .damage;
import src.ds.handle;
import src.geom.geom;
import src.log.log;
import src.wayland.dispatch;
import src.wayland.state;

// Immutable identity and placement. Each successful latch owns one private image reference.
struct Snapshot {
  revision: u64 = 0,
  toplevel: ds::Handle = ds::Handle {},
  surface: ds::Handle = ds::Handle {},
  commit: u64 = 0,
  image: ds::Handle = ds::Handle {},
  imported: ds::Handle = ds::Handle {},
  pixels: geom::Size = geom::Size {},
  frame: wayland::DecorationSnapshot = wayland::DecorationSnapshot {},
  mapping: geom::BufferMapping = geom::BufferMapping {},
  bounds: geom::Rect = geom::Rect {},
}

// Fractional output scale denominator (`120` = 1.0x per `wp_fractional_scale_v1`).
const SCALE_DENOM: i32 = 120;
const SCALE_ROUND: i64 = SCALE_DENOM - 1;

// Keep placement and input in logical coordinates. Round both output edges outward.
fn physical_bounds(r: geom::Rect, scale120: i32) -> geom::Rect {
  if scale120 == SCALE_DENOM { return r; }

  let x = (r.x as i64) * scale120;
  let y = (r.y as i64) * scale120;
  let right = x + (r.width as i64) * scale120;
  let bottom = y + (r.height as i64) * scale120;
  let left = (x - (if x < 0 { SCALE_ROUND } else { 0 })) / SCALE_DENOM;
  let top = (y - (if y < 0 { SCALE_ROUND } else { 0 })) / SCALE_DENOM;

  return geom::Rect {
    x: geom::clamp_i32(left),
    y: geom::clamp_i32(top),
    width: geom::clamp_i32((right + (if right > 0 { SCALE_ROUND } else { 0 })) / SCALE_DENOM - left),
    height: geom::clamp_i32((bottom + (if bottom > 0 { SCALE_ROUND } else { 0 })) / SCALE_DENOM - top),
  };
}

// Project both shared frame edges with the same rounding used for content bounds.
fn project_edge(edge: geom::Rect, visual: geom::Rect, scale120: i32) -> geom::Rect {
  var placed = edge;
  placed.x = geom::clamp_i32((visual.x as i64) + edge.x);
  placed.y = geom::clamp_i32((visual.y as i64) + edge.y);
  return placed.physical_bounds(scale120);
}

fn footprint(snap: const Snapshot&) -> geom::Rect {
  if snap.frame.outer.width == 0 { return snap.bounds; }
  return snap.bounds.union_rect(snap.frame.outer);
}

fn same_edges(a: geom::Rect, b: geom::Rect) -> bool {
  a.x == b.x && a.y == b.y && a.width == b.width && a.height == b.height
}

// Captures the latest visible revision and pins its pixels independently of the surface.
//
// **Parameters**
//
// - `state` — Committed surfaces and private images.
// - `surface` — Selected generation, never a bare wire ID.
// - `last` is the last submission for this output, or empty to pin unconditionally.
// - `scale120` is the output scale in units of 1/120.
//
// **Returns**
//
// A snapshot whose image the caller must release after the final use.
// An empty snapshot for absent, hidden, unchanged or unavailable content.
fn latch(
  state: wayland::State&,
  surface: ds::Handle,
  last: const Snapshot&,
  scale120: i32 = SCALE_DENOM,
) -> Snapshot {
  let current = state.surfaces.live_slot(surface);
  guard current && state.is_surface_visible(surface, current) else { return Snapshot {}; }

  if last.revision == state.desktop.revision
    && last.surface.same_handle(surface)
    && last.commit == current.commit_seq {
      return Snapshot {};
  }

  let image_handle = current.image;
  let commit = current.commit_seq;
  let mapping = current.mapping;
  let window = current.window;

  guard state.retain_content(image_handle) else { return Snapshot {}; }

  // retaining the image validated this slot and pins it until release
  let image .= state.contents.items[image_handle.slot];

  let pixels = geom::Size { width: image.width, height: image.height };
  let logical = mapping.logical_size(pixels);
  let visual = if window.toplevel.is_set() {
    window.visual
  } else {
    geom::Rect { x: current.offset_x, y: current.offset_y, width: logical.width, height: logical.height }
  };

  var frame = window.frame;
  if frame.outer.width > 0 {
    frame.outer = frame.outer.project_edge(visual, scale120);
    frame.inner = frame.inner.project_edge(visual, scale120);
  }

  return Snapshot {
    frame: frame,
    revision: state.desktop.revision,
    toplevel: window.toplevel,
    pixels: pixels,
    mapping: mapping,
    surface: surface,
    commit: commit,
    image: image_handle,
    imported: image.imported,
    bounds: visual.physical_bounds(scale120),
  };
}

// Classify a pair once before applying its damage to each target history.
enum SurfaceChange {
  Unchanged,
  Caption,
  Move,
  Full,
  Delta
}

fn surface_change(prev: const Snapshot&, next: const Snapshot&) -> SurfaceChange {
  let old = prev.bounds;
  let bounds = next.bounds;
  if old.x != bounds.x
    || old.y != bounds.y
    || old.width != bounds.width
    || old.height != bounds.height {
      return SurfaceChange.Move;
  }
  if prev.frame.outer.width > 0 || next.frame.outer.width > 0 {
    if prev.frame.rgb != next.frame.rgb
      || !same_edges(prev.frame.outer, next.frame.outer)
      || !same_edges(prev.frame.inner, next.frame.inner) {
        return SurfaceChange.Move;
    }
  }
  if prev.frame.caption != next.frame.caption {
    if prev.surface.same_handle(next.surface) && prev.commit == next.commit { return SurfaceChange.Caption; }
    return SurfaceChange.Move;
  }
  if !prev.surface.same_handle(next.surface) { return SurfaceChange.Full; }
  if prev.commit == next.commit { return SurfaceChange.Unchanged; }
  if next.commit < prev.commit
    || next.commit - prev.commit != 1
    || !prev.mapping.same_mapping(next.mapping) {
      return SurfaceChange.Full;
  }
  return SurfaceChange.Delta;
}

// Only the area between the top edges can contain title pixels.
fn title_bounds(frame: const wayland::DecorationSnapshot&) -> geom::Rect {
  return geom::Rect {
    x: frame.inner.x,
    y: frame.outer.y,
    width: frame.inner.width,
    height: frame.inner.y - frame.outer.y,
  };
}

// Applies a consecutive commit's damage or covers the entire change across a gap.
//
// **Parameters**
//
// - `history` — One output image awaiting repair.
// - `extent` — Physical output bounds at the origin.
// - `prev` — Last submitted scene.
// - `next` — Newly latched surface.
// - `damage` — Surface-local delta belonging to the new commit.
fn damage_surface(
  history: History&,
  extent: geom::Rect,
  prev: const Snapshot&,
  next: const Snapshot&,
  damage: const geom::Region&,
) {
  let change = surface_change(prev, next);
  if change == SurfaceChange.Caption {
    history.damage_rect(extent, title_bounds(next.frame), geom::apply_region_rect);
    return;
  }
  if change == SurfaceChange.Move {
    history.damage_move(extent, prev.footprint(), next.footprint());
    return;
  }
  let full = needs_full_damage(change, prev, next, damage);
  history.damage_stationary(extent, prev, next, damage, full);
}

// A missed delta or unmarked image replacement can change every pixel.
fn needs_full_damage(
  change: SurfaceChange,
  prev: const Snapshot&,
  next: const Snapshot&,
  damage: const geom::Region&,
) -> bool {
  change != SurfaceChange.Delta || (damage.rect_count == 0 && !prev.image.same_handle(next.image))
}

fn damage_stationary(
  history: History&,
  extent: geom::Rect,
  prev: const Snapshot&,
  next: const Snapshot&,
  damage: const geom::Region&,
  full: bool,
) {
  if history.revision == 0 { return; }
  let bounds = next.bounds;
  if full {
    log::trace("scene", "full surface damage fallback") {
      it.uint("prev_commit", prev.commit)
        .uint("next_commit", next.commit);
    };

    history.damage_rect(extent, bounds, geom::apply_region_rect);

    return;
  }

  for i in damage.rect_count {
    var area = damage.region_rect(i);
    area.x = geom::clamp_i32((area.x as i64) + bounds.x);
    area.y = geom::clamp_i32((area.y as i64) + bounds.y);

    history.damage_rect(extent, area.intersect(bounds), geom::apply_region_rect);
  }
}
