// Per-image damage ownership, clipping and loss of precision.
namespace damage_test;

import goosetest;
import src.geom.geom;
import src.scene.latch;

fn test_skipped_and_translated_damage(t: goosetest::Test&) {
  var history = scene::History { revision: 1, .. };
  defer history.reset_history(0);
  let extent = geom::Rect { width: 9, height: 6 };
  var damage = geom::Region {};
  defer damage.clear_region();

  let prev = scene::Snapshot {
    surface: ds::Handle { slot: 0, gen: 1 },
    image: ds::Handle { slot: 1, gen: 1 },
    commit: 3,
    bounds: geom::Rect { x: -2, y: 1, width: 7, height: 4 },
    ..
  };
  var next = prev;
  next.commit = 4;
  next.image = ds::Handle { slot: 1, gen: 2 };
  t.assert_true(damage.apply_region_rect(geom::RegionOp.Add, geom::Rect { x: -2, y: -2, width: 6, height: 3 }));
  t.assert_true(damage.apply_region_rect(geom::RegionOp.Add, geom::Rect {
    x: 6,
    y: 3,
    width: 2147483647,
    height: 2147483647,
  }));

  history.damage_surface(extent, prev, next, damage);
  damage.clear_region();

  t.assert_eq(2, history.dirty.rect_count);
  let first = history.dirty.region_rect(0);
  let first_expected = geom::Rect { x: 0, y: 1, width: 2, height: 1 };
  t.assert_struct_eq(first_expected, first);
  let second = history.dirty.region_rect(1);
  let second_expected = geom::Rect { x: 4, y: 4, width: 1, height: 1 };
  t.assert_struct_eq(second_expected, second);

  // a state-only final commit cannot erase the missed content update
  history.reset_history(2);
  next.commit = 5;
  next.image = prev.image;
  history.damage_surface(extent, prev, next, damage);

  t.assert_eq(1, history.dirty.rect_count);
  let full = history.dirty.region_rect(0);
  let full_expected = geom::Rect { x: 0, y: 1, width: 5, height: 4 };
  t.assert_struct_eq(full_expected, full);

  history.reset_history(3);
  next.commit = 4;
  history.damage_surface(extent, prev, next, damage);
  t.assert_eq(0, history.dirty.rect_count);

  next.image = ds::Handle { slot: 1, gen: 2 };
  history.damage_surface(extent, prev, next, damage);
  t.assert_eq(1, history.dirty.rect_count);
}

fn test_damage_matches_pixel_union(t: goosetest::Test&) {
  let extent = geom::Rect { width: 13, height: 9 };
  let rects = [
    geom::Rect { x: -2147483648, y: -2147483648, width: 2147483647, height: 2147483647 },
    geom::Rect { x: 2147483640, y: 1, width: 30, height: 2 },
    geom::Rect { x: -2, y: -1, width: 5, height: 6 },
    geom::Rect { x: 2, y: 2, width: 5, height: 3 },
    geom::Rect { x: 9, y: 7, width: 2147483647, height: 2147483647 },
    geom::Rect { x: 1, y: 7, width: 1, height: 1 },
    geom::Rect { x: 3, y: 4, width: 0, height: 2 },
  ];
  var history = scene::History { revision: 9, .. };
  defer history.reset_history(0);

  for rect in rects {
    history.damage_rect(extent, rect, geom::apply_region_rect);
  }

  var hits = default<i32[117]>();
  for i in history.dirty.rect_count {
    let box = history.dirty.region_rect(i);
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
  var history = scene::History { revision: 12, .. };
  defer history.reset_history(0);
  let extent = geom::Rect { width: 1024, height: 4 };
  for i in geom::MAX_REGION_RECTS {
    history.damage_rect(extent, geom::Rect { x: i * 2, y: 0, width: 1, height: 1 }, geom::apply_region_rect);
  }
  t.assert_eq(geom::MAX_REGION_RECTS, history.dirty.rect_count);

  history.damage_rect(extent, geom::Rect { x: 800, y: 0, width: 1, height: 1 }, geom::apply_region_rect);
  history.damage_rect(extent, extent, geom::apply_region_rect);

  t.assert_eq(0, history.revision);
  t.assert_eq(0, history.dirty.rect_count);
}
