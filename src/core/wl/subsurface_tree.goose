// Subsurface tree synchronization, desync transitions, and combined tree bounds.
namespace core;

// Reports whether `surface_h` is effectively synchronized (directly or via any synchronized ancestor).
//
// **Parameters**
//
// - `state` - Core state owning surfaces and subsurfaces.
// - `surface_h` - Surface handle to test.
//
// **Returns**
//
// `true` if `surface_h` is a subsurface that is synchronized or has a synchronized ancestor.
// `false` for main surfaces, desynchronized trees, or stale handles.
fn is_effectively_sync(state: State&, surface_h: Handle) -> bool {
  var cur = surface_h;
  for _ in MAX_SUBSURFACE_DEPTH + 1 {
    let surf = live_slot(state.surfaces, cur);
    if !surf || !is_set(surf.subsurface) { return false; }

    let sub = live_slot(state.subsurfaces, surf.subsurface);
    if !sub { return false; }
    if sub.sync { return true; }
    if !is_live(state.surfaces, sub.parent) { return true; }

    cur = sub.parent;
  }
  return true;
}

// Walks subsurface parent links to the root surface of `surface_h`, or returns an empty handle if orphaned.
fn subsurface_root(state: State&, surface_h: Handle) -> Handle {
  var cur = surface_h;
  for _ in MAX_SUBSURFACE_DEPTH + 1 {
    let surf = live_slot(state.surfaces, cur);
    if !surf { return Handle {}; }
    if !is_set(surf.subsurface) { return cur; }

    let sub = live_slot(state.subsurfaces, surf.subsurface);
    if !sub || !is_live(state.surfaces, sub.parent) { return Handle {}; }
    cur = sub.parent;
  }
  return Handle {};
}

// Reports whether a subsurface and every ancestor up to a mapped root are mapped and added.
//
// **Parameters**
//
// - `state` - Core state owning surfaces, subsurfaces, and SHM images.
// - `surface_h` - Subsurface `wl_surface` handle.
//
// **Returns**
//
// `true` if `surface_h` has a live image, was added by its parent, and every ancestor is mapped.
fn is_subsurface_mapped(state: State&, surface_h: Handle) -> bool {
  var cur = surface_h;
  for _ in MAX_SUBSURFACE_DEPTH + 1 {
    let surf = live_slot(state.surfaces, cur);
    if !surf || !is_live(state.shm_images, surf.image) { return false; }

    if !is_set(surf.subsurface) {
      return is_set(surf.window.toplevel);
    }

    let sub = live_slot(state.subsurfaces, surf.subsurface);
    if !sub || !sub.added || !is_live(state.surfaces, sub.parent) { return false; }
    cur = sub.parent;
  }
  return false;
}

// Reports whether `surface_h` and every ancestor up to its root have `visible == true`.
fn is_tree_visible(state: State&, surface_h: Handle) -> bool {
  var cur = surface_h;
  for _ in MAX_SUBSURFACE_DEPTH + 1 {
    let surf = live_slot(state.surfaces, cur);
    if !surf || !surf.visible { return false; }
    if !is_set(surf.subsurface) { return true; }

    let sub = live_slot(state.subsurfaces, surf.subsurface);
    if !sub || !is_live(state.surfaces, sub.parent) { return false; }
    cur = sub.parent;
  }
  return false;
}

// Resolves the image a state-only commit inherits, honoring all unapplied cached commits in order.
fn effective_prev_image(state: State&, surface: Surface&) -> Handle {
  if !is_set(surface.subsurface) { return surface.image; }

  let sub = live_slot(state.subsurfaces, surface.subsurface);
  if !sub { return surface.image; }

  var cur = sub.cached_tail;
  while is_set(cur) {
    let cc = live_slot(state.cached_commits, cur);
    guard cc else { break; }
    if cc.image_kind == AttachmentKind.Replace { return cc.image; }
    if cc.image_kind == AttachmentKind.Detach { return Handle {}; }
    cur = cc.prev_for_sub;
  }

  return surface.image;
}

// Applies `parent_h`'s pending child order and positions into `LANE_CURRENT`,
// then applies each direct child's staged commit atomically.
fn apply_parent_subsurfaces(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, parent_h: Handle) {
  apply_pending_order(state, parent_h);

  var staged: Handle[>..] = [];
  for half in 2 {
    let parent = live_slot(state.surfaces, parent_h);
    guard parent else { break; }
    var cur = parent.children[LANE_CURRENT].halves[half].first;

    while is_set(cur) {
      let sub = live_slot(state.subsurfaces, cur);
      guard sub else { break; }
      let next = sub.links[LANE_CURRENT].next;
      if is_set(sub.staged) {
        staged.push(sub.staged);
        sub.staged = Handle {};
      }
      cur = next;
    }
  }

  for commit_h in staged {
    apply_cached_commit(srv, tx, state, commit_h, 1);
  }
}

// Recursively flushes surviving desynchronized children under `parent_h` in linear time (`LANE_PENDING` only).
recursive fn flush_desync_children(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  parent_h: Handle,
  depth: i32,
) -> bool {
  guard depth <= MAX_SUBSURFACE_DEPTH else { return false; }

  var applied = false;
  for half in 2 {
    let parent = live_slot(state.surfaces, parent_h);
    guard parent else { return applied; }
    var cur = parent.children[LANE_PENDING].halves[half].first;

    while is_set(cur) {
      let child = live_slot(state.subsurfaces, cur);
      guard child else { break; }
      let next = child.links[LANE_PENDING].next;
      if !child.sync {
        if apply_desync_transition(srv, tx, state, cur, depth + 1) { applied = true; }
      }
      cur = next;
    }
  }
  return applied;
}

// Applies staged state when `sub_h` transitions from effectively synchronized to desynchronized,
// and propagates the transition to desynchronized descendants in linear time.
recursive fn apply_desync_transition(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  sub_h: Handle,
  depth: i32,
) -> bool {
  guard depth <= MAX_SUBSURFACE_DEPTH else { return false; }

  let sub = live_slot(state.subsurfaces, sub_h);
  guard sub else { return false; }

  let surf_h = sub.surface;
  var applied = false;
  if is_set(sub.staged) {
    let taken = sub.staged;
    sub.staged = Handle {};
    apply_cached_commit(srv, tx, state, taken, depth);
    applied = true;
  }

  if flush_desync_children(srv, tx, state, surf_h, depth) { applied = true; }
  return applied;
}

// Returns the bounding rectangle containing both `a` and `b` (ignoring empty rects).
fn union_rect(a: geom::Rect, b: geom::Rect) -> geom::Rect {
  if a.width <= 0 || a.height <= 0 { return b; }
  if b.width <= 0 || b.height <= 0 { return a; }

  let left = min(a.x as i64, b.x);
  let top = min(a.y as i64, b.y);
  let right = max((a.x as i64) + a.width, (b.x as i64) + b.width);
  let bottom = max((a.y as i64) + a.height, (b.y as i64) + b.height);
  return geom::rect(
    geom::clamp_i32(left),
    geom::clamp_i32(top),
    geom::clamp_i32(right - left),
    geom::clamp_i32(bottom - top),
  );
}

// Computes the logical size of `surf_h` as it will appear once `commit_h` (if set) applies.
fn prospective_surface_size(state: State&, surf_h: Handle, commit_h: Handle) -> geom::Size {
  let surf = live_slot(state.surfaces, surf_h);
  guard surf else { return geom::Size {}; }

  var img_h = surf.image;
  var mapping = surf.mapping;
  let cc = live_slot(state.cached_commits, commit_h);
  if cc {
    mapping = cc.mapping;
    if cc.image_kind == AttachmentKind.Replace {
      img_h = cc.image;
    } else if cc.image_kind == AttachmentKind.Detach {
      img_h = Handle {};
    }
  }

  let img = live_slot(state.shm_images, img_h);
  guard img else { return geom::Size {}; }
  return geom::logical_size(mapping, geom::Size {
    width: img.width,
    height: img.height
  });
}

// Accumulates bounding rectangles of already-current children under `parent_h` at origin `(ox, oy)`.
recursive fn collect_current_bounds(
  state: State&,
  parent_h: Handle,
  ox: i64,
  oy: i64,
  bounds: geom::Rect&,
  depth: i32,
) {
  guard depth <= MAX_SUBSURFACE_DEPTH;
  let parent = live_slot(state.surfaces, parent_h);
  guard parent;

  for half in 2 {
    var cur = parent.children[LANE_CURRENT].halves[half].first;
    while is_set(cur) {
      let sub = live_slot(state.subsurfaces, cur);
      guard sub else { break; }
      let next = sub.links[LANE_CURRENT].next;
      if sub.added {
        let size = prospective_surface_size(state, sub.surface, Handle {});
        if size.width > 0 && size.height > 0 {
          let cx = ox + sub.current_x;
          let cy = oy + sub.current_y;
          bounds = union_rect(bounds, geom::rect(geom::clamp_i32(cx), geom::clamp_i32(cy), size.width, size.height));
          collect_current_bounds(state, sub.surface, cx, cy, bounds, depth + 1);
        }
      }
      cur = next;
    }
  }
}

// Accumulates bounding rectangles of children captured inside `commit_h` at origin `(ox, oy)`.
recursive fn collect_cached_bounds(
  state: State&,
  commit_h: Handle,
  ox: i64,
  oy: i64,
  bounds: geom::Rect&,
  depth: i32,
) {
  guard depth <= MAX_SUBSURFACE_DEPTH;
  let cc = live_slot(state.cached_commits, commit_h);
  guard cc;

  let parent_h = cc.surface;
  var cur = cc.first_child;
  while is_set(cur) {
    let entry = live_slot(state.cached_children, cur);
    guard entry else { break; }
    let next = entry.next;
    let sub = live_slot(state.subsurfaces, entry.sub);
    if sub && same_handle(sub.parent, parent_h) {
      let size = prospective_surface_size(state, sub.surface, entry.commit);
      if size.width > 0 && size.height > 0 {
        let cx = ox + entry.x;
        let cy = oy + entry.y;
        bounds = union_rect(bounds, geom::rect(geom::clamp_i32(cx), geom::clamp_i32(cy), size.width, size.height));
        if is_live(state.cached_commits, entry.commit) {
          collect_cached_bounds(state, entry.commit, cx, cy, bounds, depth + 1);
        } else {
          collect_current_bounds(state, sub.surface, cx, cy, bounds, depth + 1);
        }
      }
    }
    cur = next;
  }
}

// Computes the prospective combined surface-tree bounding box (relative to `root_h`) before root commit publication.
fn prospective_tree_bounds(state: State&, root_h: Handle, root_size: geom::Size) -> geom::Rect {
  var bounds = geom::rect(0, 0, root_size.width, root_size.height);
  guard root_size.width > 0 && root_size.height > 0 else { return bounds; }

  let root = live_slot(state.surfaces, root_h);
  guard root else { return bounds; }

  for half in 2 {
    var cur = root.children[LANE_PENDING].halves[half].first;
    while is_set(cur) {
      let sub = live_slot(state.subsurfaces, cur);
      guard sub else { break; }
      let next = sub.links[LANE_PENDING].next;
      let size = prospective_surface_size(state, sub.surface, sub.staged);
      if size.width > 0 && size.height > 0 {
        let cx = sub.pending_x as i64;
        let cy = sub.pending_y as i64;
        bounds = union_rect(bounds, geom::rect(sub.pending_x, sub.pending_y, size.width, size.height));
        if is_live(state.cached_commits, sub.staged) {
          collect_cached_bounds(state, sub.staged, cx, cy, bounds, 2);
        } else {
          collect_current_bounds(state, sub.surface, cx, cy, bounds, 2);
        }
      }
      cur = next;
    }
  }
  return bounds;
}

// Computes the currently applied combined surface-tree bounding box relative to `root_h`.
fn applied_tree_bounds(state: State&, root_h: Handle) -> geom::Rect {
  let root_size = prospective_surface_size(state, root_h, Handle {});
  var bounds = geom::rect(0, 0, root_size.width, root_size.height);
  if root_size.width <= 0 || root_size.height <= 0 { return bounds; }
  collect_current_bounds(state, root_h, 0, 0, bounds, 1);
  return bounds;
}
