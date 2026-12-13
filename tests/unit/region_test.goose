// Region value semantics and representable coordinate limits.
namespace region_test;

import goosetest;
import src.core.geometry;

fn test_snapshot_owns_holes_after_source_cleanup(t: goosetest::Test&) {
  var source = core::RegionValue {};
  var copy = core::RegionValue {};
  defer core::clear_region(source);
  defer core::clear_region(copy);

  let bounds = core::make_rect(-12, -8, 40, 30);
  let hole = core::make_rect(-2, -1, 4, 2);

  t.assert_true(core::apply_region_rect(source, core::RegionOp.Add, bounds));
  t.assert_true(core::apply_region_rect(source, core::RegionOp.Subtract, hole));
  t.assert_true(core::copy_region(copy, source));

  t.assert_true(core::apply_region_rect(source, core::RegionOp.Add, hole));
  t.assert_true(core::region_contains(source, 0, 0));
  core::clear_region(source);

  t.assert_true(core::region_contains(copy, -12, -8));
  t.assert_false(core::region_contains(copy, -2, -1));
  t.assert_false(core::region_contains(copy, 1, 0));
  t.assert_true(core::region_contains(copy, 2, 1));
  t.assert_false(core::region_contains(copy, 28, 22));

  t.assert_true(core::copy_region(copy, source));
  t.assert_eq(0, copy.rect_count);
}

fn test_clip_endpoints_and_ignore_empty_rects(t: goosetest::Test&) {
  var value = core::RegionValue {};
  defer core::clear_region(value);

  t.assert_true(core::apply_region_rect(value, core::RegionOp.Add, core::make_rect(5, 6, 2147483647, 2147483647)));
  t.assert_true(core::region_contains(value, 2147483646, 2147483646));
  t.assert_false(core::region_contains(value, 2147483647, 2147483647));
  t.assert_false(core::region_contains(value, -1, -1));

  let cutout = core::make_rect(8, 8, 2147483647, 2147483647);
  t.assert_true(core::apply_region_rect(value, core::RegionOp.Subtract, cutout));
  t.assert_false(core::region_contains(value, 2147483646, 2147483646));
  t.assert_true(core::region_contains(value, 7, 2147483646));

  let corner = core::make_rect(-2147483648, -2147483648, 2, 2);
  t.assert_true(core::apply_region_rect(value, core::RegionOp.Add, corner));
  t.assert_true(core::region_contains(value, -2147483648, -2147483648));

  t.assert_true(core::apply_region_rect(value, core::RegionOp.Add, core::make_rect(2147483647, 0, 1, 1)));
  t.assert_true(core::apply_region_rect(value, core::RegionOp.Add, core::make_rect(-2147483648, 0, -1, 1)));
  t.assert_true(core::apply_region_rect(value, core::RegionOp.Add, core::make_rect(0, 0, 1, 0)));
  t.assert_false(core::region_contains(value, 0, 0));
}

fn test_fragmentation_limit_preserves_value(t: goosetest::Test&) {
  var value = core::RegionValue {};
  defer core::clear_region(value);

  for i in core::MAX_REGION_RECTS {
    t.assert_true(core::apply_region_rect(value, core::RegionOp.Add, core::make_rect(i * 2, 0, 1, 1)));
  }

  t.assert_false(core::apply_region_rect(value, core::RegionOp.Add, core::make_rect(-2, 0, 1, 1)));
  t.assert_eq(core::MAX_REGION_RECTS, value.rect_count);
  t.assert_false(core::region_contains(value, -2, 0));
  t.assert_true(core::region_contains(value, 0, 0));

  t.assert_true(core::apply_region_rect(value, core::RegionOp.Subtract, core::make_rect(0, 0, 2147483647, 1)));
  t.assert_eq(0, value.rect_count);
}
