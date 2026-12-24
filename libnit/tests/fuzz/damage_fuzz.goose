// Fuzz targets for scene damage history, surface-delta projection, and fragmentation overflow.
namespace damage_fuzz;

import binary;
import slice_pool;

import goosetest;
import native.linux;
import src.geom.geom;
import src.io.fd_queue;
import src.log.level;
import src.scene.damage;
import src.scene.latch;
import src.server.lifecycle;
import src.wayland.state;

const MAX_DAMAGE_STEPS: i64 = 48;
const MAX_SURFACE_RECTS: i64 = 16;

// Maps a single fuzzed byte to extreme signed 32-bit coordinates or small local offsets.
//
// **Parameters**
//
// - `raw` — Fuzzed byte.
//
// **Returns**
//
// Signed 32-bit coordinate value.
fn decode_coord(raw: u8) -> i32 {
  if raw == 254 { return -2147483648; }
  if raw == 255 { return 2147483647; }
  return (raw as i32) - 64;
}

// Verifies structural and bounding invariants on a `scene::History` against `extent`.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `history` — Damage history under test.
// - `extent` — Non-negative physical output bounds at the origin.
fn assert_history_invariants<C>(t: C&, history: const scene::History&, extent: geom::Rect) {
  t.assert_true(history.dirty.rect_count >= 0);
  t.assert_true(history.dirty.rect_count <= geom::MAX_REGION_RECTS);

  if history.revision == 0 {
    t.assert_eq(0, history.dirty.rect_count);
    return;
  }

  for i in history.dirty.rect_count {
    let box = history.dirty.region_rect(i);
    t.assert_true(box.width > 0 && box.height > 0);
    t.assert_true(box.x >= 0 && box.y >= 0);
    t.assert_true((box.x as i64) + box.width <= (extent.x as i64) + extent.width);
    t.assert_true((box.y as i64) + box.height <= (extent.y as i64) + extent.height);
  }
}

// Checks `damage_rect`, `damage_move`, and `reset_history` against a pixel-exact 16x16 oracle.
//
// **Parameters**
//
// - `t` — Test context for oracle assertions.
// - `data` — Fuzzed command bytes.
fn run_damage_oracle<C>(t: C&, data: const u8[:]) {
  let extent_w = ((data[1] as i32) & 15) + 1;
  let extent_h = ((data[2] as i32) & 15) + 1;
  let extent = geom::Rect { width: extent_w, height: extent_h };

  var history = scene::History { revision: 1, .. };
  defer history.reset_history(0);

  var oracle = default<u8[256]>();
  var offset: i64 = 3;
  var steps: i64 = 0;

  while offset + 5 <= data.len && steps < MAX_DAMAGE_STEPS {
    let op = data[offset] & 3;
    let rect = geom::Rect {
      x: decode_coord(data[offset + 1]),
      y: decode_coord(data[offset + 2]),
      width: decode_coord(data[offset + 3]),
      height: decode_coord(data[offset + 4]),
    };
    offset += 5;
    steps += 1;

    if op == 1 {
      history.damage_move(extent, rect, rect);
    } else if op == 2 {
      history.reset_history((steps as u64) + 1);
      for i in 256 { oracle[i] = 0; }
      assert_history_invariants(t, history, extent);
      continue;
    } else {
      history.damage_rect(extent, rect, geom::apply_region_rect);
    }

    let clipped = rect.intersect(extent);
    if clipped.width > 0 && clipped.height > 0 {
      for y in clipped.height {
        for x in clipped.width {
          oracle[(clipped.y + y) * 16 + (clipped.x + x)] = 1;
        }
      }
    }

    assert_history_invariants(t, history, extent);

    if history.revision != 0 {
      for y in extent_h {
        for x in extent_w {
          t.assert_eq(oracle[y * 16 + x] != 0, history.dirty.region_contains(x, y));
        }
      }
    }
  }
}

// Drives disjoint 1x1 damage rectangles across `MAX_REGION_RECTS` to verify fragmentation widening.
//
// **Parameters**
//
// - `t` — Test context for fragmentation assertions.
// - `data` — Fuzzed stride, count, and jitter bytes.
fn run_damage_fragmentation<C>(t: C&, data: const u8[:]) {
  let extent = geom::Rect { width: 2048, height: 256 };
  var history = scene::History { revision: 7, .. };
  defer history.reset_history(0);

  let step_x = ((data[1] as i32) & 7) + 2;
  let step_y = ((data[2] as i32) & 7) + 2;
  let raw_count = ((data[3] as i64) + 1) * 2;
  let max_count = (geom::MAX_REGION_RECTS as i64) + 48;
  let limit = if raw_count > max_count { max_count } else { raw_count };

  var x: i32 = 0;
  var y: i32 = 0;
  for i in limit {
    let jitter = if 4 + i < data.len { (data[4 + i] as i32) & 1 } else { 0 };
    history.damage_rect(extent, geom::Rect { x: x + jitter, y: y, width: 1, height: 1 }, geom::apply_region_rect);
    assert_history_invariants(t, history, extent);

    x += step_x;
    if x + 2 >= extent.width {
      x = 0;
      y += step_y;
      if y >= extent.height { y = 0; }
    }
  }

  // once widened to full redraw, further damage must remain a safe no-op with empty dirty storage
  if history.revision == 0 {
    history.damage_rect(extent, geom::Rect { width: 10, height: 10 }, geom::apply_region_rect);
    t.assert_eq(0, history.revision);
    t.assert_eq(0, history.dirty.rect_count);
  }
}

// Exercises `damage_rect`, `damage_move`, and fragmentation overflow widening to full redraw.
//
// **Parameters**
//
// - `t` — Test context for damage history invariants.
// - `data` — Raw fuzzed byte stream.
fn fuzz_damage_history(t: goosetest::Test&, data: const u8[:]) {
  guard data.len >= 4 else { return; }

  let prev_log = log::get_level();
  log::set_level(log::Level.Off);
  defer log::set_level(prev_log);

  if (data[0] & 1) == 0 {
    run_damage_oracle(t, data);
  } else {
    run_damage_fragmentation(t, data);
  }
}

// Populates `damage` from up to `rect_count` 4-byte rectangles in `data`, advancing `offset`.
//
// **Parameters**
//
// - `damage` — Region cleared and refilled with surface-local damage boxes.
// - `data` — Fuzzed byte slice.
// - `offset` — Current read offset advanced past consumed rectangles.
// - `rect_count` — Requested box count.
fn fill_surface_damage(damage: geom::Region&, data: const u8[:], offset: i64&, rect_count: i64) {
  damage.clear_region();
  var r_i: i64 = 0;
  while r_i < rect_count && r_i < MAX_SURFACE_RECTS && offset + 4 <= data.len {
    let d_rect = geom::Rect {
      x: decode_coord(data[offset]),
      y: decode_coord(data[offset + 1]),
      width: decode_coord(data[offset + 2]),
      height: decode_coord(data[offset + 3]),
    };
    let _ = damage.apply_region_rect(geom::RegionOp.Add, d_rect);
    offset += 4;
    r_i += 1;
  }
}

// A clipped buffer rectangle must stay inside the transformed logical extent.
fn check_mapped_damage<C>(t: C&, mapping: geom::BufferMapping, pixels: geom::Size, area: geom::Rect) {
  let size = mapping.logical_size(pixels);
  let mapped = mapping.buffer_damage_rect(pixels, area);
  t.assert_true(mapped.x >= 0 && mapped.y >= 0);
  t.assert_true(mapped.x + mapped.width <= size.width && mapped.y + mapped.height <= size.height);
  let clipped = area.intersect(geom::Rect { width: pixels.width, height: pixels.height });
  t.assert_eq(clipped.width == 0, mapped.width == 0);
  t.assert_eq(clipped.height == 0, mapped.height == 0);
}

// Exercises `scene::damage_surface` across moves, commit gaps, unmarked updates, and local deltas.
//
// **Parameters**
//
// - `t` — Test context for surface damage invariants.
// - `data` — Raw fuzzed byte stream encoding snapshots and surface-local damage rectangles.
fn fuzz_damage_surface(t: goosetest::Test&, data: const u8[:]) {
  guard data.len >= 12 else { return; }

  let prev_log = log::get_level();
  log::set_level(log::Level.Off);
  defer log::set_level(prev_log);

  let extent = geom::Rect { width: ((data[0] as i32) & 127) + 1, height: ((data[1] as i32) & 127) + 1 };
  var history = scene::History { revision: 1, .. };
  defer history.reset_history(0);

  var prev = scene::Snapshot {
    surface: ds::Handle { slot: 0, gen: 1 },
    commit: 1,
    image: ds::Handle { slot: 1, gen: 1 },
    bounds: geom::Rect { width: 16, height: 16 },
  };

  var damage = geom::Region {};
  defer damage.clear_region();

  var offset: i64 = 2;
  var steps: i64 = 0;

  while offset + 10 <= data.len && steps < MAX_DAMAGE_STEPS {
    let flags = data[offset];
    let bounds = geom::Rect {
      x: decode_coord(data[offset + 1]),
      y: decode_coord(data[offset + 2]),
      width: decode_coord(data[offset + 3]),
      height: decode_coord(data[offset + 4]),
    };
    let mapping = geom::BufferMapping {
      transform: (flags >> 1) & 7,
      scale: ((flags >> 4) as i32) + 1,
    };
    let pixels = geom::Size { width: extent.width * mapping.scale, height: extent.height * mapping.scale };
    check_mapped_damage(t, mapping, pixels, bounds);

    let commit_delta = (data[offset + 5] & 3) as u64;
    let img_gen = ((data[offset + 6] & 3) as u32) + 1;
    let surf_gen = ((data[offset + 7] & 1) as u32) + 1;
    let rect_count = (data[offset + 8] & 7) as i64;
    let reset_rev = (data[offset + 9] & 3) as u64;
    offset += 10;
    steps += 1;

    if (flags & 1) != 0 { history.reset_history(reset_rev); }
    damage.fill_surface_damage(data, offset, rect_count);

    let next = scene::Snapshot {
      surface: ds::Handle { slot: 0, gen: surf_gen },
      commit: prev.commit + commit_delta,
      image: ds::Handle { slot: 1, gen: img_gen },
      bounds: bounds,
      mapping: mapping,
      pixels: pixels,
    };

    history.damage_surface(extent, prev, next, damage);
    assert_history_invariants(t, history, extent);
    prev = next;
  }
}
