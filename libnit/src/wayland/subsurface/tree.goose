// Read-only subsurface tree queries and combined bounds before and after commit.
namespace wayland;

const MAX_SUBSURFACE_DEPTH: i32 = 64;

// Origin offset and recursion depth carried while accumulating subsurface tree bounds.
struct BoundsOrigin {
  x: i64 = 0,
  y: i64 = 0,
  depth: i32 = 0,
}

// Walks subsurface parent links above `start_h`, returning ancestor hop count and whether `target_h`
// was encountered (or the nesting limit was exceeded).
fn walk_ancestors(state: State&, start_h: ds::Handle, target_h: ds::Handle) -> i32, bool {
  var depth: i32 = 0;
  var cur = start_h;

  for _ in MAX_SUBSURFACE_DEPTH + 1 {
    if !cur.is_set() { return depth, false; }
    if cur.same_handle(target_h) { return depth, true; }

    let surf = state.surfaces.live_slot(cur);
    if !surf || !surf.subsurface.is_set() { return depth, false; }

    let sub = state.subsurfaces.live_slot(surf.subsurface);
    if !sub || !sub.parent.is_set() { return depth, false; }

    cur = sub.parent;
    depth += 1;
  }

  return depth, true;
}

// Computes maximum pending subtree depth below `surface_h`.
recursive fn descendant_depth(state: State&, surface_h: ds::Handle, limit: i32) -> i32 {
  if limit <= 0 { return 0; }

  let surf = state.surfaces.live_slot(surface_h);
  guard surf else { return 0; }

  var deepest: i32 = 0;
  for half in 2 {
    var cur = surf.children[LANE_PENDING].halves[half].first;
    while cur.is_set() {
      let sub = state.subsurfaces.live_slot(cur);
      guard sub else { break; }

      let next = sub.links[LANE_PENDING].link.next;
      deepest = max(deepest, 1 + state.descendant_depth(sub.surface, limit - 1));
      if deepest >= limit { return limit; }

      cur = next;
    }
  }

  return deepest;
}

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
fn is_effectively_sync(state: State&, surface_h: ds::Handle) -> bool {
  var cur = surface_h;
  for _ in MAX_SUBSURFACE_DEPTH + 1 {
    let surf = state.surfaces.live_slot(cur);
    if !surf || !surf.subsurface.is_set() { return false; }

    let sub = state.subsurfaces.live_slot(surf.subsurface);

    if !sub { return false; }
    if sub.sync { return true; }
    if !state.surfaces.is_live(sub.parent) { return true; }

    cur = sub.parent;
  }

  return true;
}

// Walks subsurface parent links to the root surface of `surface_h`, or returns an empty handle if orphaned.
fn subsurface_root(state: State&, surface_h: ds::Handle) -> ds::Handle {
  var cur = surface_h;
  for _ in MAX_SUBSURFACE_DEPTH + 1 {
    let surf = state.surfaces.live_slot(cur);
    if !surf { return ds::Handle {}; }
    if !surf.subsurface.is_set() { return cur; }

    let sub = state.subsurfaces.live_slot(surf.subsurface);
    if !sub { return ds::Handle {}; }

    cur = sub.parent;
  }

  return ds::Handle {};
}

// Visibility follows popup parents too. Mapping stops at the first non-subsurface root.
fn is_tree_visible(state: State&, surface_h: ds::Handle, require_mapping: bool = false) -> bool {
  var cur = surface_h;
  var mapping = require_mapping;
  let limit = MAX_SUBSURFACE_DEPTH + state.popups.live + 2;
  for depth in limit {
    let surf = state.surfaces.live_slot(cur);
    if !surf || !surf.visible { return false; }

    if mapping && (depth > MAX_SUBSURFACE_DEPTH || !state.shm_images.is_live(surf.image)) { return false; }

    if surf.subsurface.is_set() {
      let sub = state.subsurfaces.live_slot(surf.subsurface);
      if !sub || (mapping && !sub.added) { return false; }

      cur = sub.parent;

      continue;
    }

    if mapping && !surf.window.toplevel.is_set() { return false; }
    mapping = false;

    if surf.role == SurfaceRole.XdgPopup {
      let shell = state.xdg_surfaces.live_slot(surf.xdg_surface);
      if !shell { return false; }

      let popup = state.popups.live_slot(shell.popup);
      if !popup { return false; }

      let parent_shell = state.xdg_surfaces.live_slot(popup.parent);
      if !parent_shell { return false; }

      cur = parent_shell.surface;

      continue;
    }

    return true;
  }

  return false;
}

// Computes logical size after applying the optional cached attachment.
fn prospective_surface_size(state: State&, surf: const Surface&, cc: const CachedCommit?) -> geom::Size {
  var img_h = surf.image;
  var mapping = surf.mapping;

  if cc {
    mapping = cc.mapping;
    if cc.image_kind == AttachmentKind.Replace {
      img_h = cc.image;
    } else if cc.image_kind == AttachmentKind.Detach {
      img_h = ds::Handle {};
    }
  }

  let img = state.shm_images.live_slot(img_h);
  guard img else { return geom::Size {}; }

  return mapping.logical_size(geom::Size { width: img.width, height: img.height });
}

// Unions one child surface's prospective rectangle at `at` into `bounds` and recurses into its subtree.
recursive fn accumulate_child_bounds(
  state: State&,
  surf_h: ds::Handle,
  commit_h: ds::Handle,
  at: BoundsOrigin,
  bounds: geom::Rect&,
) {
  let cc = state.cached_commits.live_slot(commit_h);
  let surf = state.surfaces.live_slot(surf_h);
  guard surf;
  let size = state.prospective_surface_size(surf, cc);
  guard size.width > 0 && size.height > 0;

  let child_rect = geom::Rect {
    x: geom::clamp_i32(at.x),
    y: geom::clamp_i32(at.y),
    width: size.width,
    height: size.height,
  };

  bounds = bounds.union_rect(child_rect);

  if cc {
    state.collect_cached_bounds(cc, at, bounds);
  } else {
    state.collect_current_bounds(surf.children[LANE_CURRENT], at, bounds);
  }
}

// Accumulates bounding rectangles of children in `order` at `origin`.
recursive fn collect_current_bounds(
  state: State&,
  order: SubsurfaceOrder,
  origin: BoundsOrigin,
  bounds: geom::Rect&,
) {
  guard origin.depth <= MAX_SUBSURFACE_DEPTH;

  for half in 2 {
    var cur = order.halves[half].first;
    while cur.is_set() {
      let sub = state.subsurfaces.live_slot(cur);
      guard sub else { break; }

      let next = sub.links[LANE_CURRENT].link.next;

      if sub.added {
        let child_at = BoundsOrigin {
          x: origin.x + sub.current_x,
          y: origin.y + sub.current_y,
          depth: origin.depth + 1,
        };

        state.accumulate_child_bounds(sub.surface, ds::Handle {}, child_at, bounds);
      }

      cur = next;
    }
  }
}

// Accumulates bounding rectangles of children captured inside `cc` at `origin`.
recursive fn collect_cached_bounds(
  state: State&,
  cc: const CachedCommit&,
  origin: BoundsOrigin,
  bounds: geom::Rect&,
) {
  guard origin.depth <= MAX_SUBSURFACE_DEPTH;

  let parent_h = cc.surface;
  var cur = cc.first_child;
  while cur.is_set() {
    let entry = state.cached_children.live_slot(cur);
    guard entry else { break; }

    let next = entry.next;
    let sub = state.subsurfaces.live_slot(entry.sub);
    if sub && sub.parent.same_handle(parent_h) {
      let child_at = BoundsOrigin {
        x: origin.x + entry.x,
        y: origin.y + entry.y,
        depth: origin.depth + 1,
      };

      state.accumulate_child_bounds(sub.surface, entry.commit, child_at, bounds);
    }

    cur = next;
  }
}

// Computes the prospective combined surface-tree bounding box (relative to `root`) before root commit publication.
fn prospective_tree_bounds(state: State&, root: const Surface&, root_size: geom::Size) -> geom::Rect {
  var bounds = geom::Rect { width: root_size.width, height: root_size.height };
  guard root_size.width > 0 && root_size.height > 0 else { return bounds; }

  for half in 2 {
    var cur = root.children[LANE_PENDING].halves[half].first;
    while cur.is_set() {
      let sub = state.subsurfaces.live_slot(cur);
      guard sub else { break; }

      let next = sub.links[LANE_PENDING].link.next;
      let child_at = BoundsOrigin { x: sub.pending_x, y: sub.pending_y, depth: 2 };

      state.accumulate_child_bounds(sub.surface, sub.staged, child_at, bounds);

      cur = next;
    }
  }

  return bounds;
}

// Computes the currently applied combined surface-tree bounding box relative to `root_h`.
fn applied_tree_bounds(state: State&, root_h: ds::Handle) -> geom::Rect {
  let root = state.surfaces.live_slot(root_h);
  guard root else { return geom::Rect {}; }
  let root_size = state.prospective_surface_size(root, null);
  var bounds = geom::Rect { width: root_size.width, height: root_size.height };
  if root_size.width <= 0 || root_size.height <= 0 { return bounds; }

  state.collect_current_bounds(root.children[LANE_CURRENT], BoundsOrigin { depth: 1 }, bounds);

  return bounds;
}
