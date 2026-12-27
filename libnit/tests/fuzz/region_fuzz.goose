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

  // track a small independent coverage map, including the negative quadrant
  var covered = default<bool[64]>();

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

    if region.apply_region_rect(op, rect) {
      let right = (rect.x as i64) + rect.width;
      let bottom = (rect.y as i64) + rect.height;

      for i in covered.len {
        let x = (i % 8) * 4 - 16;
        let y = (i / 8) * 4 - 16;
        if x >= rect.x && x < right && y >= rect.y && y < bottom {
          covered[i] = op == geom::RegionOp.Add;
        }
      }
    }

    t.assert_true(region.rect_count >= 0);
    t.assert_true(region.rect_count <= geom::MAX_REGION_RECTS);
    offset += 5;
    steps += 1;
  }

  t.assert_true(snapshot.copy_region(region));
  t.assert_eq(region.rect_count, snapshot.rect_count);

  for point in [-16, -8, 0, 8, 16] {
    let v = point as i32;
    t.assert_eq(region.region_contains(v, v), snapshot.region_contains(v, v));
  }

  region.clear_region();
  t.assert_eq(0, region.rect_count);

  check_coverage(t, snapshot, covered);
}

// Checks signed hits and the nonnegative paint boxes against the independent edit history.
fn check_coverage(t: goosetest::Test&, snapshot: const geom::Region&, covered: const bool[:]) {
  for i in covered.len {
    let x = ((i % 8) * 4 - 16) as i32;
    let y = ((i / 8) * 4 - 16) as i32;
    t.assert_eq(covered[i], snapshot.region_contains(x, y));
    if x < 0 || y < 0 { continue; }

    var painted = false;
    for j in snapshot.rect_count {
      let area = snapshot.region_rect(j);
      if x >= area.x && x < area.x + area.width && y >= area.y && y < area.y + area.height {
        painted = true;
        break;
      }
    }

    t.assert_eq(covered[i], painted);
  }
}
