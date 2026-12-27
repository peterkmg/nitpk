// Region value semantics and representable coordinate limits.
namespace region_test;

import goosetest;
import native.pixman.pixman;
import src.geom.geom;

fn test_snapshot_owns_holes_after_source_cleanup(t: goosetest::Test&) {
  var source = geom::Region {};
  var copy = geom::Region {};
  defer source.clear_region();
  defer copy.clear_region();

  let bounds = geom::Rect { x: -12, y: -8, width: 40, height: 30 };
  let hole = geom::Rect { x: -2, y: -1, width: 4, height: 2 };

  t.assert_true(source.apply_region_rect(geom::RegionOp.Add, bounds));
  t.assert_true(source.apply_region_rect(geom::RegionOp.Subtract, hole));
  t.assert_true(copy.copy_region(source));

  t.assert_true(source.apply_region_rect(geom::RegionOp.Add, hole));
  t.assert_true(source.region_contains(0, 0));
  source.clear_region();

  t.assert_true(copy.region_contains(-12, -8));
  t.assert_false(copy.region_contains(-2, -1));
  t.assert_false(copy.region_contains(1, 0));
  t.assert_true(copy.region_contains(2, 1));
  t.assert_false(copy.region_contains(28, 22));

  t.assert_true(copy.copy_region(source));
  t.assert_eq(0, copy.rect_count);
}

fn test_clip_endpoints_and_ignore_empty_rects(t: goosetest::Test&) {
  var value = geom::Region {};
  defer value.clear_region();

  t.assert_true(value.apply_region_rect(geom::RegionOp.Add, geom::Rect {
    x: 5,
    y: 6,
    width: 2147483647,
    height: 2147483647,
  }));
  t.assert_true(value.region_contains(2147483646, 2147483646));
  t.assert_false(value.region_contains(2147483647, 2147483647));
  t.assert_false(value.region_contains(-1, -1));

  let cutout = geom::Rect { x: 8, y: 8, width: 2147483647, height: 2147483647 };
  t.assert_true(value.apply_region_rect(geom::RegionOp.Subtract, cutout));
  t.assert_false(value.region_contains(2147483646, 2147483646));
  t.assert_true(value.region_contains(7, 2147483646));

  let corner = geom::Rect { x: -2147483648, y: -2147483648, width: 2, height: 2 };
  t.assert_true(value.apply_region_rect(geom::RegionOp.Add, corner));
  t.assert_true(value.region_contains(-2147483648, -2147483648));

  t.assert_true(value.apply_region_rect(geom::RegionOp.Add, geom::Rect { x: 2147483647, y: 0, width: 1, height: 1 }));
  t.assert_true(value.apply_region_rect(geom::RegionOp.Add, geom::Rect {
    x: -2147483648,
    y: 0,
    width: -1,
    height: 1,
  }));
  t.assert_true(value.apply_region_rect(geom::RegionOp.Add, geom::Rect { width: 1, height: 0 }));
  t.assert_false(value.region_contains(0, 0));
}

fn test_fragmentation_limit_preserves_value(t: goosetest::Test&) {
  var value = geom::Region {};
  defer value.clear_region();

  for i in geom::MAX_REGION_RECTS {
    t.assert_true(value.apply_region_rect(geom::RegionOp.Add, geom::Rect { x: i * 2, y: 0, width: 1, height: 1 }));
  }

  t.assert_false(value.apply_region_rect(geom::RegionOp.Add, geom::Rect { x: -2, y: 0, width: 1, height: 1 }));
  t.assert_eq(geom::MAX_REGION_RECTS, value.rect_count);
  t.assert_false(value.region_contains(-2, 0));
  t.assert_true(value.region_contains(0, 0));

  t.assert_true(value.apply_region_rect(geom::RegionOp.Subtract, geom::Rect { width: 2147483647, height: 1 }));
  t.assert_eq(0, value.rect_count);
}

// The same shape crosses the output origin before a move and lies fully inside it afterwards.
fn test_translated_hole_matches_clipped_paint(t: goosetest::Test&) {
  var local = geom::Region {};
  var moved = geom::Region {};
  defer local.clear_region();
  defer moved.clear_region();

  for offset in [0 as i32, 12] {
    let outer = geom::Rect { x: offset - 8, y: offset - 6, width: 20, height: 16 };
    let hole = geom::Rect { x: offset - 2, y: offset - 3, width: 6, height: 7 };

    var shape = geom::Region {};
    defer shape.clear_region();
    t.assert_true(shape.apply_region_rect(geom::RegionOp.Add, outer));
    t.assert_true(shape.apply_region_rect(geom::RegionOp.Subtract, hole));

    if offset == 0 {
      local.move_region(shape);
    } else {
      moved.move_region(shape);
    }
  }

  for y in 26 as i32 {
    for x in 26 as i32 {
      let hit = local.region_contains(x - 12, y - 12);
      t.assert_eq(hit, moved.region_contains(x, y));

      var painted = false;
      for i in moved.rect_count {
        let area = moved.region_rect(i);
        if x >= area.x && x < area.x + area.width && y >= area.y && y < area.y + area.height {
          painted = true;
          break;
        }
      }

      t.assert_eq(hit, painted);
    }
  }
}

// Forces odd-offset packing (offsetof == 1) for both Region32 and i32 box_at outputs.
struct OddPackedRegion {
  lead: u8 = 0,
  region: pixman::Region32 = pixman::Region32 {},
  sep: u8 = 0,
  x1: i32 = 0,
  y1: i32 = 0,
  x2: i32 = 0,
  y2: i32 = 0,
}

fn test_unaligned_packed_region_and_aliasing(t: goosetest::Test&) {
  var a = OddPackedRegion {};
  var b = OddPackedRegion {};
  pixman::init_rect(a.region, 2, 3, 10, 8);
  pixman::init_rect(b.region, 14, 3, 6, 8);
  defer pixman::fini(a.region);
  defer pixman::fini(b.region);

  // self-copy and in-place merge/subtract must not alias-corrupt heap region data
  t.assert_ne(0, pixman::copy(a.region, a.region));
  t.assert_ne(0, pixman::merge(a.region, a.region, b.region));
  t.assert_eq(2, pixman::count(a.region));
  t.assert_ne(0, pixman::contains(a.region, 2, 3));
  t.assert_ne(0, pixman::contains(a.region, 19, 10));
  t.assert_eq(0, pixman::contains(a.region, 12, 3));

  pixman::box_at(a.region, 1, a.x1, a.y1, a.x2, a.y2);
  t.assert_eq(14, a.x1);
  t.assert_eq(3, a.y1);
  t.assert_eq(20, a.x2);
  t.assert_eq(11, a.y2);

  t.assert_ne(0, pixman::subtract(a.region, a.region, a.region));
  t.assert_eq(0, pixman::count(a.region));
}
