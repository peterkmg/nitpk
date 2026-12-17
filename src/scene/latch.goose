// One visible surface and its last visual bounds for damage-aware redraws.
namespace scene;

import .damage;
import src.core.dispatch;
import src.core.state;
import src.geom.geom;
import src.log.log;

// Immutable identity and placement. Each successful latch owns one private image reference.
struct Snapshot {
  surface: core::Handle = core::Handle {},
  commit: u64 = 0,
  image: core::Handle = core::Handle {},
  pixels: geom::Size = geom::Size {},
  mapping: geom::BufferMapping = geom::BufferMapping {},
  bounds: geom::Rect = geom::Rect {},
}

// Captures the latest visible revision and pins its pixels independently of the surface.
//
// **Parameters**
//
// - `state` — Committed surfaces and private images.
// - `surface` — Selected generation, never a bare wire ID.
// - `last` — Last successfully submitted revision for this output.
//
// **Returns**
//
// A snapshot whose image the caller must release after the final use.
// An empty snapshot for absent, hidden, unchanged or unavailable content.
fn latch(state: core::State&, surface: core::Handle, last: const Snapshot&) -> Snapshot {
  if !core::is_surface_visible(state, surface) { return Snapshot {}; }

  let current = core::live_slot(state.surfaces, surface);
  guard current else { return Snapshot {}; }

  if core::same_handle(last.surface, surface) && last.commit == current.commit_seq {
    return Snapshot {};
  }

  let image_handle = current.image;
  let commit = current.commit_seq;
  let mapping = current.mapping;
  let offset_x = current.offset_x;
  let offset_y = current.offset_y;

  guard core::retain_shm_image(state, image_handle) else { return Snapshot {}; }

  let image = core::live_slot(state.shm_images, image_handle);
  guard image else { return Snapshot {}; }

  let pixels = geom::Size {
    width: image.width,
    height: image.height
  };
  let logical = geom::logical_size(mapping, pixels);
  return Snapshot {
    pixels: pixels,
    mapping: mapping,
    surface: surface,
    commit: commit,
    image: image_handle,
    bounds: geom::rect(offset_x, offset_y, logical.width, logical.height),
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
  history: History&, extent: geom::Rect, prev: const Snapshot&, next: const Snapshot&, damage: const geom::Region&,
) {
  if history.revision == 0 { return; }

  let old = prev.bounds;
  let bounds = next.bounds;
  let moved = old.x != bounds.x || old.y != bounds.y || old.width != bounds.width || old.height != bounds.height;
  let adjacent = core::same_handle(prev.surface, next.surface)
    && next.commit > prev.commit && next.commit - prev.commit == 1;

  if moved {
    damage_move(history, extent, old, bounds);
    return;
  }

  // skipped deltas are unavailable and an unmarked replacement may change every pixel
  let remapped = prev.mapping.transform != next.mapping.transform || prev.mapping.scale != next.mapping.scale;
  if remapped || !adjacent || (damage.rect_count == 0 && !core::same_handle(prev.image, next.image)) {
    log::trace("scene", "full surface damage fallback") {
      it.uint("prev_commit", prev.commit).uint("next_commit", next.commit);
    };
    damage_rect(history, extent, bounds, geom::apply_region_rect);
    return;
  }

  for i in damage.rect_count {
    var area = geom::region_rect(damage, i);
    area.x = geom::clamp_i32((area.x as i64) + bounds.x);
    area.y = geom::clamp_i32((area.y as i64) + bounds.y);
    damage_rect(history, extent, geom::intersect(area, bounds), geom::apply_region_rect);
  }
}

// Sampled image limits sent once before the child server can hand off content.
struct Limits {
  width: u32 = 0,
  height: u32 = 0,
}

// Main-thread commit and handoff stage timestamps passed with a scene update when tracing is on.
struct HandoffTrace {
  active: bool = false,
  is_clear: bool = false,
  commit: core::CommitTrace = core::CommitTrace {},
  replaced: u64 = 0,
  latch_ns: i64 = 0,
  qcopy_ns: i64 = 0,
  enqueue_ns: i64 = 0,
}

// A single worker message owns its cloned damage and packed replacement pixels.
// Surface and image handles are comparison keys only on the receiving thread.
struct Update {
  snapshot: Snapshot = Snapshot {},
  full: bool = false,
  damage: geom::Region = geom::Region {},
  format: core::ShmFormat = core::ShmFormat.Xrgb8888,
  trace: HandoffTrace = HandoffTrace {},
  bytes: u8[>..] = [],
}
