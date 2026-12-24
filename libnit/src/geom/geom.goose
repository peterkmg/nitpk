// Surface-local and output-space geometry primitives and bounded Pixman regions.
namespace geom;

import .mapping;
import native.pixman.pixman;

const I32_MIN: i64 = -2147483648;
const I32_MAX: i64 = 2147483647;
const MAX_REGION_RECTS: i32 = 256;

// Signed integer width/height pair used for size hints and dimensions.
struct Size {
  width: i32 = 0,
  height: i32 = 0,
}

// Signed integer rectangle used for window geometry, popup anchor rects, and output damage.
struct Rect {
  x: i32 = 0,
  y: i32 = 0,
  width: i32 = 0,
  height: i32 = 0,
}

// A nonempty region owns one initialized Pixman record. Transfer with move_region or duplicate with copy_region.
struct Region {
  native: pixman::Region32 = pixman::Region32 {},
  rect_count: i32 = 0,
}

// Rectangle operations on a finite region.
enum RegionOp {
  Add,
  Subtract,
}

// Clamps a widened `i64` coordinate into the signed 32-bit Wayland coordinate range.
//
// **Parameters**
//
// - `coordinate` — Widened coordinate value computed in `i64` to avoid debug overflow traps.
//
// **Returns**
//
// `coordinate` clamped to `[I32_MIN, I32_MAX]` as `i32`.
fn clamp_i32(coordinate: i64) -> i32 {
  if coordinate < I32_MIN {
    return I32_MIN as i32;
  }

  if coordinate > I32_MAX {
    return I32_MAX as i32;
  }

  return coordinate as i32;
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
// The overlapping area.
// An empty rectangle for empty or disjoint inputs.
fn intersect(bounds: Rect, clip: Rect) -> Rect {
  let left = max(bounds.x, clip.x);
  let top = max(bounds.y, clip.y);
  let right = min((bounds.x as i64) + bounds.width, (clip.x as i64) + clip.width);
  let bottom = min((bounds.y as i64) + bounds.height, (clip.y as i64) + clip.height);

  if right <= left || bottom <= top { return Rect {}; }

  return Rect { x: left, y: top, width: (right - left) as i32, height: (bottom - top) as i32 };
}

// Returns the bounding rectangle containing both `a` and `b` (ignoring empty rects).
fn union_rect(a: Rect, b: Rect) -> Rect {
  if a.width <= 0 || a.height <= 0 { return b; }
  if b.width <= 0 || b.height <= 0 { return a; }

  let left = min(a.x as i64, b.x);
  let top = min(a.y as i64, b.y);
  let right = max((a.x as i64) + a.width, (b.x as i64) + b.width);
  let bottom = max((a.y as i64) + a.height, (b.y as i64) + b.height);

  return Rect {
    x: clamp_i32(left),
    y: clamp_i32(top),
    width: clamp_i32(right - left),
    height: clamp_i32(bottom - top),
  };
}

// Releases any native storage and restores the empty region.
//
// **Parameters**
//
// - `region` — Region to clear.
fn clear_region(region: Region&) {
  if region.rect_count > 0 {
    pixman::fini(region.native);
    region = Region {};
  }
}

// Replaces a region by transferring ownership without allocating.
//
// **Parameters**
//
// - `dest` — Region to replace.
// - `source` — Region left empty after the transfer.
fn move_region(dest: Region&, source: Region&) {
  dest.clear_region();
  if source.rect_count > 0 {
    dest = source;
    source = Region {};
  }
}

// Copies a region independently of later edits to its source.
//
// **Parameters**
//
// - `dest` — Region to replace on success.
// - `source` — Borrowed region to copy.
//
// **Returns**
//
// `true` after replacement.
// `false` on allocation failure, leaving the destination unchanged.
fn copy_region(dest: Region&, source: const Region&) -> bool {
  if source.rect_count == 0 {
    dest.clear_region();
    return true;
  }

  var next = Region { rect_count: source.rect_count, .. };

  pixman::init(next.native);

  // release the provisional copy and leave dest unchanged on allocation failure
  guard pixman::copy(next.native, source.native) != 0 else {
    next.clear_region();
    return false;
  }

  dest.move_region(next);

  return true;
}

// Applies a half-open rectangle clipped to representable Pixman endpoints.
//
// **Parameters**
//
// - `region` — Region to edit.
// - `op` — Union or subtraction.
// - `area` — Rectangle in local coordinates.
//
// **Returns**
//
// `true` on success, including an empty rectangle.
// `false` on allocation or fragmentation failure, leaving the original region intact.
fn apply_region_rect(region: Region&, op: RegionOp, area: Rect) -> bool {
  let right = min(I32_MAX, (area.x as i64) + area.width);
  let bottom = min(I32_MAX, (area.y as i64) + area.height);

  // empty rectangles are valid no-ops
  if right <= area.x || bottom <= area.y { return true; }

  var operand = Region { rect_count: 1, .. };

  let width = (right - area.x) as u32;
  let height = (bottom - area.y) as u32;

  pixman::init_rect(operand.native, area.x, area.y, width, height);

  defer operand.clear_region();

  if region.rect_count == 0 {
    if op == RegionOp.Add {
      region.move_region(operand);
    }

    return true;
  }

  var next = Region {};
  pixman::init(next.native);

  let ok = match op {
    Add => pixman::merge(next.native, region.native, operand.native),
    Subtract => pixman::subtract(next.native, region.native, operand.native),
  };

  // free the provisional Pixman record and leave region intact on allocation failure
  guard ok != 0 else {
    pixman::fini(next.native);
    return false;
  }

  next.rect_count = pixman::count(next.native);

  // reject over-fragmented edits while keeping the previous region untouched
  guard next.rect_count <= MAX_REGION_RECTS else {
    next.clear_region();
    return false;
  }

  if next.rect_count == 0 {
    pixman::fini(next.native);
  }

  region.move_region(next);

  return true;
}

// Tests a point against the finite region, including subtraction holes.
//
// **Parameters**
//
// - `region` — Borrowed region.
// - `x` — Horizontal coordinate.
// - `y` — Vertical coordinate.
//
// **Returns**
//
// `true` inside the region.
// `false` outside it.
fn region_contains(region: const Region&, x: i32, y: i32) -> bool {
  region.rect_count > 0 && pixman::contains(region.native, x, y) != 0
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
fn region_rect(region: const Region&, index: i32) -> Rect {
  guard index >= 0 && index < region.rect_count else { return Rect {}; }

  var left: i32 = 0;
  var top: i32 = 0;
  var right: i32 = 0;
  var bottom: i32 = 0;

  pixman::box_at(region.native, index, left, top, right, bottom);

  // boxes entirely outside the positive quadrant clip to empty
  if right <= 0 || bottom <= 0 { return Rect {}; }

  left = max(0, left);
  top = max(0, top);

  return Rect { x: left, y: top, width: right - left, height: bottom - top };
}

// Computes the bounding rectangle of all boxes in `region` clipped to `clip`.
//
// **Parameters**
//
// - `region` — Borrowed immutable region.
// - `clip` — Nonnegative bounding rectangle to intersect against.
//
// **Returns**
//
// Tightest rectangle covering the clipped region, or an empty rectangle when disjoint.
fn region_bounds(region: const Region&, clip: Rect) -> Rect {
  guard region.rect_count > 0 && clip.width > 0 && clip.height > 0 else { return Rect {}; }

  var left = clip.x + clip.width;
  var top = clip.y + clip.height;
  var right = clip.x;
  var bottom = clip.y;

  for i in region.rect_count {
    let area = region.region_rect(i).intersect(clip);
    if area.width <= 0 || area.height <= 0 { continue; }
    left = min(left, area.x);
    top = min(top, area.y);
    right = max(right, area.x + area.width);
    bottom = max(bottom, area.y + area.height);
  }

  if left >= right || top >= bottom { return Rect {}; }

  return Rect { x: left, y: top, width: right - left, height: bottom - top };
}
