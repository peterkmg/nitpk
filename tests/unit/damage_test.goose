// Per-image damage ownership, clipping and loss of precision.
namespace damage_test;

import goosetest;
import src.geom.geom;
import src.scene.latch;

fn test_skipped_and_translated_damage(t: goosetest::Test&) {
  var history = scene::History {
    revision: 1,
    ..
  };
  defer scene::reset_history(history, 0);
  let extent = geom::rect(0, 0, 9, 6);
  var damage = geom::Region {};
  defer geom::clear_region(damage);

  let prev = scene::Snapshot {
    surface: core::make_handle(0, 1),
    image: core::make_handle(1, 1),
    commit: 3,
    bounds: geom::rect(-2, 1, 7, 4),
    ..
  };
  var next = prev;
  next.commit = 4;
  next.image = core::make_handle(1, 2);
  t.assert_true(geom::apply_region_rect(damage, geom::RegionOp.Add, geom::rect(-2, -2, 6, 3)));
  t.assert_true(geom::apply_region_rect(damage, geom::RegionOp.Add, geom::rect(6, 3, 2147483647, 2147483647)));

  scene::damage_surface(history, extent, prev, next, damage);
  geom::clear_region(damage);

  t.assert_eq(2, history.dirty.rect_count);
  let first = geom::region_rect(history.dirty, 0);
  let first_expected = geom::rect(0, 1, 2, 1);
  t.assert_struct_eq(first_expected, first);
  let second = geom::region_rect(history.dirty, 1);
  let second_expected = geom::rect(4, 4, 1, 1);
  t.assert_struct_eq(second_expected, second);

  // a state-only final commit cannot erase the missed content update
  scene::reset_history(history, 2);
  next.commit = 5;
  next.image = prev.image;
  scene::damage_surface(history, extent, prev, next, damage);

  t.assert_eq(1, history.dirty.rect_count);
  let full = geom::region_rect(history.dirty, 0);
  let full_expected = geom::rect(0, 1, 5, 4);
  t.assert_struct_eq(full_expected, full);

  scene::reset_history(history, 3);
  next.commit = 4;
  scene::damage_surface(history, extent, prev, next, damage);
  t.assert_eq(0, history.dirty.rect_count);

  next.image = core::make_handle(1, 2);
  scene::damage_surface(history, extent, prev, next, damage);
  t.assert_eq(1, history.dirty.rect_count);
}

fn test_damage_matches_pixel_union(t: goosetest::Test&) {
  let extent = geom::rect(0, 0, 13, 9);
  let rects = [
    geom::rect(-2147483648, -2147483648, 2147483647, 2147483647),
    geom::rect(2147483640, 1, 30, 2),
    geom::rect(-2, -1, 5, 6),
    geom::rect(2, 2, 5, 3),
    geom::rect(9, 7, 2147483647, 2147483647),
    geom::rect(1, 7, 1, 1),
    geom::rect(3, 4, 0, 2),
  ];
  var history = scene::History {
    revision: 9,
    ..
  };
  defer scene::reset_history(history, 0);

  for rect in rects {
    scene::damage_rect(history, extent, rect, geom::apply_region_rect);
  }

  var hits: i32[117] = [0; 117];
  for i in history.dirty.rect_count {
    let box = geom::region_rect(history.dirty, i);
    t.assert_true(box.x >= 0 && box.y >= 0 && box.x + box.width <= 13 && box.y + box.height <= 9);
    for y in box.height {
      for x in box.width {
        hits[(box.y + y) * 13 + box.x + x] += 1;
      }
    }
  }

  for y in 9 {
    for x in 13 {
      var expected = 0;
      for rect in rects {
        if x >= rect.x && y >= rect.y && x - rect.x < rect.width && y - rect.y < rect.height {
          expected = 1;
        }
      }
      t.assert_eq(expected, hits[y * 13 + x]);
    }
  }
}

fn test_fragmentation_requires_full_redraw(t: goosetest::Test&) {
  var history = scene::History {
    revision: 12,
    ..
  };
  defer scene::reset_history(history, 0);
  let extent = geom::rect(0, 0, 1024, 4);
  for i in geom::MAX_REGION_RECTS {
    scene::damage_rect(history, extent, geom::rect(i * 2, 0, 1, 1), geom::apply_region_rect);
  }
  t.assert_eq(geom::MAX_REGION_RECTS, history.dirty.rect_count);

  scene::damage_rect(history, extent, geom::rect(800, 0, 1, 1), geom::apply_region_rect);
  scene::damage_rect(history, extent, extent, geom::apply_region_rect);

  t.assert_eq(0, history.revision);
  t.assert_eq(0, history.dirty.rect_count);
}
