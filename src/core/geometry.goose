// Surface-local geometry and owned region values shared by Wayland and xdg-shell.
namespace core;

import native.pixman.pixman;

const I32_MIN: i64 = -2147483648;
const I32_MAX: i64 = 2147483647;
const MAX_REGION_RECTS: i32 = 256;

// Signed integer width/height pair used for size hints and dimensions.
struct Size {
  width: i32 = 0,
  height: i32 = 0,
}

// Signed integer rectangle used for window geometry and popup anchor rects.
struct Rect {
  x: i32 = 0,
  y: i32 = 0,
  width: i32 = 0,
  height: i32 = 0,
}

// A nonempty value owns one initialized Pixman record. Transfer with move_region or duplicate with copy_region.
struct RegionValue {
  native: pixman::Region32 = pixman::Region32 {},
  rect_count: i32 = 0,
}

// Rectangle operations on a finite region.
enum RegionOp {
  Add,
  Subtract,
}

// Constructs a surface-local rectangle without changing its signed extents.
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
fn make_rect(x: i32, y: i32, width: i32, height: i32) -> Rect {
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

// Releases any native storage and restores the empty value.
//
// **Parameters**
//
// - `value` — Region to clear.
fn clear_region(value: RegionValue&) {
  if value.rect_count > 0 {
    pixman::fini(value.native);
    value = RegionValue {};
  }
}

// Replaces a region by transferring ownership without allocating.
//
// **Parameters**
//
// - `dest` — Region to replace.
// - `source` — Region left empty after the transfer.
fn move_region(dest: RegionValue&, source: RegionValue&) {
  clear_region(dest);
  if source.rect_count > 0 {
    dest = source;
    source = RegionValue {};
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
fn copy_region(dest: RegionValue&, source: const RegionValue&) -> bool {
  if source.rect_count == 0 {
    clear_region(dest);
    return true;
  }

  var next = RegionValue {
    rect_count: source.rect_count,
    ..
  };

  pixman::init(next.native);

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
// - `value` — Region to edit.
// - `op` — Union or subtraction.
// - `rect` — Rectangle in surface-local coordinates.
//
// **Returns**
//
// `true` on success, including an empty rectangle.
// `false` on allocation or fragmentation failure, leaving the original region intact.
fn apply_region_rect(value: RegionValue&, op: RegionOp, rect: Rect) -> bool {
  let right = min(I32_MAX, (rect.x as i64) + rect.width);
  let bottom = min(I32_MAX, (rect.y as i64) + rect.height);

  guard right > rect.x && bottom > rect.y else { return true; }

  var operand = RegionValue {
    rect_count: 1,
    ..
  };

  let width = (right - rect.x) as u32;
  let height = (bottom - rect.y) as u32;
  pixman::init_rect(operand.native, rect.x, rect.y, width, height);
  defer clear_region(operand);

  if value.rect_count == 0 {
    if op == RegionOp.Add {
      move_region(value, operand);
    }

    return true;
  }

  var next = RegionValue {};

  pixman::init(next.native);

  let ok = match op {
    Add => pixman::merge(next.native, value.native, operand.native),
    Subtract => pixman::subtract(next.native, value.native, operand.native),
  };

  guard ok != 0 else {
    pixman::fini(next.native);
    return false;
  }

  next.rect_count = pixman::count(next.native);

  guard next.rect_count <= MAX_REGION_RECTS else {
    clear_region(next);
    return false;
  }

  if next.rect_count == 0 {
    pixman::fini(next.native);
  }

  move_region(value, next);

  return true;
}

// Tests a point against the finite region, including subtraction holes.
//
// **Parameters**
//
// - `value` — Borrowed region.
// - `x` — Horizontal coordinate.
// - `y` — Vertical coordinate.
//
// **Returns**
//
// `true` inside the region.
// `false` outside it.
fn region_contains(value: const RegionValue&, x: i32, y: i32) -> bool {
  value.rect_count > 0 && pixman::contains(value.native, x, y) != 0
}
