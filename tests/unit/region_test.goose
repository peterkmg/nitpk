// Region value semantics and representable coordinate limits.
namespace region_test;

import goosetest;
import native.pixman.pixman;
import src.geom.geom;

fn test_snapshot_owns_holes_after_source_cleanup(t: goosetest::Test&) {
  var source = geom::Region {};
  var copy = geom::Region {};
  defer geom::clear_region(source);
  defer geom::clear_region(copy);

  let bounds = geom::rect(-12, -8, 40, 30);
  let hole = geom::rect(-2, -1, 4, 2);

  t.assert_true(geom::apply_region_rect(source, geom::RegionOp.Add, bounds));
  t.assert_true(geom::apply_region_rect(source, geom::RegionOp.Subtract, hole));
  t.assert_true(geom::copy_region(copy, source));

  t.assert_true(geom::apply_region_rect(source, geom::RegionOp.Add, hole));
  t.assert_true(geom::region_contains(source, 0, 0));
  geom::clear_region(source);

  t.assert_true(geom::region_contains(copy, -12, -8));
  t.assert_false(geom::region_contains(copy, -2, -1));
  t.assert_false(geom::region_contains(copy, 1, 0));
  t.assert_true(geom::region_contains(copy, 2, 1));
  t.assert_false(geom::region_contains(copy, 28, 22));

  t.assert_true(geom::copy_region(copy, source));
  t.assert_eq(0, copy.rect_count);
}

fn test_clip_endpoints_and_ignore_empty_rects(t: goosetest::Test&) {
  var value = geom::Region {};
  defer geom::clear_region(value);

  t.assert_true(geom::apply_region_rect(value, geom::RegionOp.Add, geom::rect(5, 6, 2147483647, 2147483647)));
  t.assert_true(geom::region_contains(value, 2147483646, 2147483646));
  t.assert_false(geom::region_contains(value, 2147483647, 2147483647));
  t.assert_false(geom::region_contains(value, -1, -1));

  let cutout = geom::rect(8, 8, 2147483647, 2147483647);
  t.assert_true(geom::apply_region_rect(value, geom::RegionOp.Subtract, cutout));
  t.assert_false(geom::region_contains(value, 2147483646, 2147483646));
  t.assert_true(geom::region_contains(value, 7, 2147483646));

  let corner = geom::rect(-2147483648, -2147483648, 2, 2);
  t.assert_true(geom::apply_region_rect(value, geom::RegionOp.Add, corner));
  t.assert_true(geom::region_contains(value, -2147483648, -2147483648));

  t.assert_true(geom::apply_region_rect(value, geom::RegionOp.Add, geom::rect(2147483647, 0, 1, 1)));
  t.assert_true(geom::apply_region_rect(value, geom::RegionOp.Add, geom::rect(-2147483648, 0, -1, 1)));
  t.assert_true(geom::apply_region_rect(value, geom::RegionOp.Add, geom::rect(0, 0, 1, 0)));
  t.assert_false(geom::region_contains(value, 0, 0));
}

fn test_fragmentation_limit_preserves_value(t: goosetest::Test&) {
  var value = geom::Region {};
  defer geom::clear_region(value);

  for i in geom::MAX_REGION_RECTS {
    t.assert_true(geom::apply_region_rect(value, geom::RegionOp.Add, geom::rect(i * 2, 0, 1, 1)));
  }

  t.assert_false(geom::apply_region_rect(value, geom::RegionOp.Add, geom::rect(-2, 0, 1, 1)));
  t.assert_eq(geom::MAX_REGION_RECTS, value.rect_count);
  t.assert_false(geom::region_contains(value, -2, 0));
  t.assert_true(geom::region_contains(value, 0, 0));

  t.assert_true(geom::apply_region_rect(value, geom::RegionOp.Subtract, geom::rect(0, 0, 2147483647, 1)));
  t.assert_eq(0, value.rect_count);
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
