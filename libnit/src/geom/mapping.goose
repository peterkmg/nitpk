// Committed wl_surface sampling and inverse buffer damage mapping.
namespace geom;

struct BufferMapping {
  transform: i32 = 0,
  scale: i32 = 1,
  // source is 24.8 fixed point after transform and integer scale
  source: Rect = Rect {},
  destination: Size = Size {},
}

// Computes the surface extent after undoing the client's rotation and scale.
//
// **Parameters**
//
// - `mapping` specifies the transform and positive integer scale.
// - `pixels` gives the raw buffer dimensions.
//
// **Returns**
//
// The logical size for divisible dimensions, or zero for an invalid size.
fn transformed_size(mapping: BufferMapping, pixels: Size) -> Size {
  let scale = mapping.scale;

  if pixels.width % scale != 0 || pixels.height % scale != 0 {
    return Size {};
  }

  let w = pixels.width / scale;
  let h = pixels.height / scale;

  if mapping.transform % 2 == 1 {
    return Size { width: h, height: w };
  }

  return Size { width: w, height: h };
}

// Returns the surface extent after viewport cropping and scaling.
//
// **Parameters**
//
// - `mapping` is the committed transform, scale and viewport.
// - `pixels` is the raw buffer size.
//
// **Returns**
//
// Logical dimensions, or zero without a valid buffer.
fn logical_size(mapping: BufferMapping, pixels: Size) -> Size {
  return mapping.viewport_size(mapping.transformed_size(pixels));
}

fn viewport_size(mapping: const BufferMapping&, size: Size) -> Size {
  if size.width == 0 { return Size {}; }
  if mapping.destination.width > 0 { return mapping.destination; }
  let src = mapping.source;
  if src.width > 0 {
    return Size { width: src.width / 256, height: src.height / 256 };
  }
  return size;
}

inline fn has_viewport(mapping: const BufferMapping&) -> bool {
  return mapping.source.width > 0 || mapping.destination.width > 0;
}

// Checks whether partial byte copies preserve the surface-to-buffer correspondence.
//
// **Parameters**
//
// - `mapping` includes the optional explicit viewport destination.
// - `pixels` is the buffer extent in texels.
//
// **Returns**
//
// True for an untransformed image with no crop and one texel per surface pixel.
inline fn identity_sampling(mapping: const BufferMapping&, pixels: Size) -> bool {
  let dest = mapping.destination;
  return mapping.scale == 1
    && mapping.transform == 0
    && mapping.source.width == 0
    && (dest.width == 0 || (dest.width == pixels.width && dest.height == pixels.height));
}

fn same_mapping(a: const BufferMapping&, b: const BufferMapping&) -> bool {
  return a.transform == b.transform
    && a.scale == b.scale
    && a.source.width == b.source.width
    && a.source.height == b.source.height
    && a.source.x == b.source.x
    && a.source.y == b.source.y
    && a.destination.width == b.destination.width
    && a.destination.height == b.destination.height;
}

// Clip before multiplying by the destination extent. Both factors then fit in 31 bits.
struct DamageAxis {
  pixels: i32,
  origin: i32,
  span: i32,
  dest: i32,
}

fn project_damage(axis: DamageAxis, edge: i32, scale: i32, upper: bool) -> i32 {
  var offset = edge as i64;
  var length = axis.pixels as i64;
  if axis.span > 0 {
    // conservatively enclose the edge in 24.8 before projecting it
    offset = (offset * 256 + (if upper { scale - 1 } else { 0 })) / scale - axis.origin;
    length = axis.span;
  }
  if offset <= 0 { return 0; }
  if offset >= length { return axis.dest; }
  return ((offset * axis.dest + (if upper { length - 1 } else { 0 })) / length) as i32;
}

// Maps clipped half-open buffer edges to surface coordinates, rounding damage outwards.
//
// **Parameters**
//
// - `mapping` specifies the client's flip followed by counterclockwise rotation.
// - `pixels` gives the raw buffer dimensions, divisible by the scale.
// - `area` is a buffer-space damage rectangle.
//
// **Returns**
//
// The covered logical pixels, or an empty rectangle outside the buffer.
fn buffer_damage_rect(mapping: BufferMapping, pixels: Size, area: Rect) -> Rect {
  let clipped = area.intersect(Rect { width: pixels.width, height: pixels.height });
  if clipped.width == 0 { return Rect {}; }

  // undo rotation before the vertical-axis flip
  let x = clipped.x;
  let y = clipped.y;
  let w = clipped.width;
  let h = clipped.height;
  let rotation = mapping.transform % 4;

  var box = match rotation {
    1 => Rect { x: pixels.height - y - h, y: x, width: h, height: w },
    2 => Rect { x: pixels.width - x - w, y: pixels.height - y - h, width: w, height: h },
    3 => Rect { x: y, y: pixels.width - x - w, width: h, height: w },
    _ => clipped,
  };

  if mapping.transform >= 4 {
    let width = if rotation % 2 == 1 { pixels.height } else { pixels.width };
    box.x = width - box.x - box.width;
  }

  let scale = mapping.scale;
  if mapping.has_viewport() {
    let dst = mapping.logical_size(pixels);
    let src = mapping.source;
    let width = if rotation % 2 == 1 { pixels.height } else { pixels.width };
    let height = if rotation % 2 == 1 { pixels.width } else { pixels.height };
    let horizontal = DamageAxis { pixels: width, origin: src.x, span: src.width, dest: dst.width };
    let vertical = DamageAxis { pixels: height, origin: src.y, span: src.height, dest: dst.height };
    let left = horizontal.project_damage(box.x, scale, false);
    let top = vertical.project_damage(box.y, scale, false);
    let right = horizontal.project_damage(box.x + box.width, scale, true);
    let bottom = vertical.project_damage(box.y + box.height, scale, true);
    if right <= left || bottom <= top { return Rect {}; }
    return Rect { x: left, y: top, width: right - left, height: bottom - top };
  }

  let left = box.x / scale;
  let top = box.y / scale;
  let right = (box.x + box.width - 1) / scale + 1;
  let bottom = (box.y + box.height - 1) / scale + 1;

  return Rect { x: left, y: top, width: right - left, height: bottom - top };
}
