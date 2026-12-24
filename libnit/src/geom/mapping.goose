// Integer wl_surface sampling and inverse buffer damage mapping.
namespace geom;

struct BufferMapping {
  transform: i32 = 0,
  scale: i32 = 1,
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
fn logical_size(mapping: BufferMapping, pixels: Size) -> Size {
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
  let left = box.x / scale;
  let top = box.y / scale;
  let right = (box.x + box.width - 1) / scale + 1;
  let bottom = (box.y + box.height - 1) / scale + 1;

  return Rect { x: left, y: top, width: right - left, height: bottom - top };
}
