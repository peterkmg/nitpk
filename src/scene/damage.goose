// Image-local repair regions in physical output pixels.
namespace scene;

import native.pixman.pixman;
import src.core.geometry;

// Zero revision requires a full redraw. Otherwise dirty owns all changes since revision.
struct History {
  revision: u64 = 0,
  dirty: core::RegionValue = core::RegionValue {},
}

// Discards pending damage after successful submission or loss of preservation.
//
// **Parameters**
//
// - `history` — One image's owned region.
// - `revision` — Accepted output revision, or zero to invalidate the image.
fn reset_history(history: History&, revision: u64) {
  core::clear_region(history.dirty);
  history.revision = revision;
}

// Intersects two half-open rectangles before narrowing their endpoints.
//
// **Parameters**
//
// - `bounds` — Input rectangle.
// - `clip` — Visible area in the same coordinate space.
//
// **Returns**
//
// The overlapping pixels.
// An empty rectangle for empty or disjoint inputs.
fn intersect(bounds: core::Rect, clip: core::Rect) -> core::Rect {
  let left = max(bounds.x, clip.x);
  let top = max(bounds.y, clip.y);
  let right = min((bounds.x as i64) + bounds.width, (clip.x as i64) + clip.width);
  let bottom = min((bounds.y as i64) + bounds.height, (clip.y as i64) + clip.height);
  guard right > left && bottom > top else { return core::Rect {}; }

  return core::make_rect(left, top, (right - left) as i32, (bottom - top) as i32);
}

// Reads one canonical box in nonnegative buffer or output coordinates.
//
// **Parameters**
//
// - `region` — Borrowed immutable region.
// - `index` — Box number in Pixman band order.
//
// **Returns**
//
// The box clipped at the origin before computing its signed extent.
// An empty rectangle for an invalid index or a box outside the positive quadrant.
fn region_rect(region: const core::RegionValue&, index: i32) -> core::Rect {
  guard index >= 0 && index < region.rect_count else { return core::Rect {}; }

  var left: i32 = 0;
  var top: i32 = 0;
  var right: i32 = 0;
  var bottom: i32 = 0;
  pixman::box_at(region.native, index, left, top, right, bottom);
  guard right > 0 && bottom > 0 else { return core::Rect {}; }

  left = max(0, left);
  top = max(0, top);
  return core::make_rect(left, top, right - left, bottom - top);
}

// Widens damage to a full redraw if a bounded region edit fails.
//
// **Parameters**
//
// - `history` — Destination image, including images still in flight.
// - `extent` — Physical output bounds at the origin.
// - `rect` — Changed physical pixels.
// - `Edit` — Region operation with the signature of core::apply_region_rect.
fn accumulate<Edit>(history: History&, extent: core::Rect, rect: core::Rect) {
  guard history.revision != 0;
  let clipped = intersect(rect, extent);
  if clipped.width > 0 && !Edit(history.dirty, core::RegionOp.Add, clipped) {
    reset_history(history, 0);
  }
}

// Repairs both the exposed background and the new footprint of a layer.
//
// **Parameters**
//
// - `history` — Image awaiting repair.
// - `extent` — Physical output bounds at the origin.
// - `prev` — Prior visual bounds, empty on map.
// - `next` — New visual bounds, empty on unmap.
fn damage_move(history: History&, extent: core::Rect, prev: core::Rect, next: core::Rect) {
  accumulate(history, extent, prev, core::apply_region_rect);
  accumulate(history, extent, next, core::apply_region_rect);
}
