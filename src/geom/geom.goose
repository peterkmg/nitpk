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

// Constructs a rectangle without changing its signed extents.
//
// **Parameters**
//
// - `x` — Left edge.
// - `y` — Top edge.
// - `width` — Horizontal extent.
// - `height` — Vertical extent.
//
// **Returns**
//
// A rectangle for the caller to validate or clip.
fn rect(x: i32, y: i32, width: i32, height: i32) -> Rect {
  Rect {
    x,
    y,
    width,
    height,
  }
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

  return rect(left, top, (right - left) as i32, (bottom - top) as i32);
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
  clear_region(dest);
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
    clear_region(dest);
    return true;
  }

  var next = Region {
    rect_count: source.rect_count,
    ..
  };

  pixman::init(next.native);

  // release the provisional copy and leave dest unchanged on allocation failure
  guard pixman::copy(next.native, source.native) != 0 else {
    clear_region(next);
    return false;
  }

  move_region(dest, next);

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

  var operand = Region {
    rect_count: 1,
    ..
  };

  let width = (right - area.x) as u32;
  let height = (bottom - area.y) as u32;
  pixman::init_rect(operand.native, area.x, area.y, width, height);
  defer clear_region(operand);

  if region.rect_count == 0 {
    if op == RegionOp.Add {
      move_region(region, operand);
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
    clear_region(next);
    return false;
  }

  if next.rect_count == 0 {
    pixman::fini(next.native);
  }

  move_region(region, next);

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

  return rect(left, top, right - left, bottom - top);
}
