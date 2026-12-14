// Per-image damage ownership, clipping and loss of precision.
namespace damage_test;

import goosetest;
import src.core.geometry;
import src.scene.latch;

fn test_skipped_and_translated_damage(t: goosetest::Test&) {
  var history = scene::History {
    revision: 1,
    ..
  };
  defer scene::reset_history(history, 0);
  let extent = core::make_rect(0, 0, 9, 6);
  var damage = core::RegionValue {};
  defer core::clear_region(damage);

  let prev = scene::Snapshot {
    surface: core::make_handle(0, 1),
    image: core::make_handle(1, 1),
    commit: 3,
    bounds: core::make_rect(-2, 1, 7, 4),
    ..
  };
  var next = prev;
  next.commit = 4;
  next.image = core::make_handle(1, 2);
  t.assert_true(core::apply_region_rect(damage, core::RegionOp.Add, core::make_rect(-2, -2, 6, 3)));
  t.assert_true(core::apply_region_rect(damage, core::RegionOp.Add, core::make_rect(6, 3, 2147483647, 2147483647)));

  scene::damage_surface(history, extent, prev, next, damage);
  core::clear_region(damage);

  t.assert_eq(2, history.dirty.rect_count);
  let first = scene::region_rect(history.dirty, 0);
  let first_expected = core::make_rect(0, 1, 2, 1);
  t.assert_struct_eq(first_expected, first);
  let second = scene::region_rect(history.dirty, 1);
  let second_expected = core::make_rect(4, 4, 1, 1);
  t.assert_struct_eq(second_expected, second);

  // a state-only final commit cannot erase the missed content update
  scene::reset_history(history, 2);
  next.commit = 5;
  next.image = prev.image;
  scene::damage_surface(history, extent, prev, next, damage);

  t.assert_eq(1, history.dirty.rect_count);
  let full = scene::region_rect(history.dirty, 0);
  let full_expected = core::make_rect(0, 1, 5, 4);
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
  let extent = core::make_rect(0, 0, 13, 9);
  let rects = [
    core::make_rect(-2147483648, -2147483648, 2147483647, 2147483647),
    core::make_rect(2147483640, 1, 30, 2),
    core::make_rect(-2, -1, 5, 6),
    core::make_rect(2, 2, 5, 3),
    core::make_rect(9, 7, 2147483647, 2147483647),
    core::make_rect(1, 7, 1, 1),
    core::make_rect(3, 4, 0, 2),
  ];
  var history = scene::History {
    revision: 9,
    ..
  };
  defer scene::reset_history(history, 0);

  for rect in rects {
    scene::accumulate(history, extent, rect, core::apply_region_rect);
  }

  var hits: i32[117] = [0; 117];
  for i in history.dirty.rect_count {
    let box = scene::region_rect(history.dirty, i);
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
  let extent = core::make_rect(0, 0, 1024, 4);
  for i in core::MAX_REGION_RECTS {
    scene::accumulate(history, extent, core::make_rect(i * 2, 0, 1, 1), core::apply_region_rect);
  }
  t.assert_eq(core::MAX_REGION_RECTS, history.dirty.rect_count);

  scene::accumulate(history, extent, core::make_rect(800, 0, 1, 1), core::apply_region_rect);
  scene::accumulate(history, extent, extent, core::apply_region_rect);

  t.assert_eq(0, history.revision);
  t.assert_eq(0, history.dirty.rect_count);
}
