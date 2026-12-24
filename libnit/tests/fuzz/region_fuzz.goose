// Fuzz target for `geom::Region` arithmetic and `native/pixman` C-shim ownership invariants.
namespace region_fuzz;

import goosetest;
import src.geom.geom;

const MAX_OPS: i64 = 64;

// Decodes one signed coordinate from `raw`, mapping high bits to boundary values so extreme
// clamping paths are explored alongside small overlapping surface-local rectangles.
//
// **Parameters**
//
// - `raw` — Fuzzed byte encoding either a small signed offset or a 32-bit boundary sentinel.
//
// **Returns**
//
// Signed 32-bit coordinate value.
fn decode_coord(raw: u8) -> i32 {
  if raw == 254 {
    return -2147483648;
  }
  if raw == 255 {
    return 2147483647;
  }
  return (raw as i32) - 127;
}

// Exercises sequences of rectangle unions, subtractions, copies, and point queries across the
// Goose geometry wrapper and the native Pixman C shim.
//
// **Parameters**
//
// - `t` — Test context for region invariants.
// - `data` — Raw fuzzed command stream (5 bytes per operation: op, x, y, width, height).
fn fuzz_region_ops(t: goosetest::Test&, data: const u8[:]) {
  var region = geom::Region {};
  var snapshot = geom::Region {};
  defer region.clear_region();
  defer snapshot.clear_region();

  var offset: i64 = 0;
  var steps: i64 = 0;
  while offset + 5 <= data.len && steps < MAX_OPS {
    let op = if (data[offset] & 1) == 0 {
      geom::RegionOp.Add
    } else {
      geom::RegionOp.Subtract
    };
    let rect = geom::Rect {
      x: decode_coord(data[offset + 1]),
      y: decode_coord(data[offset + 2]),
      width: decode_coord(data[offset + 3]),
      height: decode_coord(data[offset + 4]),
    };
    let _ = region.apply_region_rect(op, rect);
    t.assert_true(region.rect_count >= 0);
    t.assert_true(region.rect_count <= geom::MAX_REGION_RECTS);
    offset += 5;
    steps += 1;
  }

  t.assert_true(snapshot.copy_region(region));
  t.assert_eq(region.rect_count, snapshot.rect_count);

  // verify copy matches source at a sample of coordinates before and after clearing source
  var probe_x: i32 = -16;
  while probe_x <= 16 {
    let expected = region.region_contains(probe_x, probe_x);
    t.assert_eq(expected, snapshot.region_contains(probe_x, probe_x));
    probe_x += 8;
  }

  let before_clear = region.region_contains(0, 0);
  region.clear_region();
  t.assert_eq(0, region.rect_count);
  t.assert_eq(before_clear, snapshot.region_contains(0, 0));
}
