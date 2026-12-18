// Intrusive doubly-linked child order lists for pending and current subsurface stacks.
namespace core;

const LANE_PENDING: i64 = 0;
const LANE_CURRENT: i64 = 1;

const HALF_BELOW: i64 = 0;
const HALF_ABOVE: i64 = 1;

// Doubly-linked list endpoints for one half (below or above parent) of a child stack.
struct SubsurfaceList {
  first: Handle = Handle {},
  last: Handle = Handle {},
}

// Ordered direct children of one surface split around the parent surface (`HALF_BELOW`, `HALF_ABOVE`).
struct SubsurfaceOrder {
  halves: SubsurfaceList[2] = [SubsurfaceList {}; 2],
}

// Per-lane intrusive list links stored on a `Subsurface`.
struct SubsurfaceLink {
  prev: Handle = Handle {},
  next: Handle = Handle {},
  above: bool = false,
  linked: bool = false,
}

// Unlinks `sub_h` from `lane` on `parent_h` in constant time.
fn unlink_subsurface_lane(state: State&, parent_h: Handle, sub_h: Handle, lane: i64) {
  let sub = live_slot(state.subsurfaces, sub_h);
  guard sub && sub.links[lane].linked;

  let link = sub.links[lane];
  let prev_h = link.prev;
  let next_h = link.next;
  let above = link.above;
  sub.links[lane] = SubsurfaceLink {};

  let prev = live_slot(state.subsurfaces, prev_h);
  if prev { prev.links[lane].next = next_h; }

  let next = live_slot(state.subsurfaces, next_h);
  if next { next.links[lane].prev = prev_h; }

  let parent = live_slot(state.surfaces, parent_h);
  guard parent;

  let list .= parent.children[lane].halves[if above { HALF_ABOVE } else { HALF_BELOW }];
  if !is_set(prev_h) { list.first = next_h; }
  if !is_set(next_h) { list.last = prev_h; }
}

// Appends an unlinked `sub_h` at the top of `parent_h`'s `below` or `above` list in `lane`.
fn append_subsurface_lane(state: State&, parent_h: Handle, sub_h: Handle, lane: i64, above: bool) {
  let parent = live_slot(state.surfaces, parent_h);
  guard parent;

  let half = if above { HALF_ABOVE } else { HALF_BELOW };
  let old_last = parent.children[lane].halves[half].last;
  let sub = live_slot(state.subsurfaces, sub_h);
  guard sub;

  sub.links[lane] = SubsurfaceLink {
    prev: old_last,
    next: Handle {},
    above: above,
    linked: true,
  };

  let prev = live_slot(state.subsurfaces, old_last);
  if prev { prev.links[lane].next = sub_h; }

  let list .= parent.children[lane].halves[half];
  if !is_set(list.first) { list.first = sub_h; }
  list.last = sub_h;
}

// Prepends an unlinked `sub_h` at the bottom of `parent_h`'s `below` or `above` list in `lane`.
fn prepend_subsurface_lane(state: State&, parent_h: Handle, sub_h: Handle, lane: i64, above: bool) {
  let parent = live_slot(state.surfaces, parent_h);
  guard parent;

  let half = if above { HALF_ABOVE } else { HALF_BELOW };
  let old_first = parent.children[lane].halves[half].first;
  let sub = live_slot(state.subsurfaces, sub_h);
  guard sub;

  sub.links[lane] = SubsurfaceLink {
    prev: Handle {},
    next: old_first,
    above: above,
    linked: true,
  };

  let next = live_slot(state.subsurfaces, old_first);
  if next { next.links[lane].prev = sub_h; }

  let list .= parent.children[lane].halves[half];
  list.first = sub_h;
  if !is_set(list.last) { list.last = sub_h; }
}

// Inserts an unlinked `sub_h` immediately above or below sibling `ref_h` in `LANE_PENDING`.
fn insert_subsurface_relative(state: State&, parent_h: Handle, sub_h: Handle, ref_h: Handle, place_above: bool) {
  let ref_sub = live_slot(state.subsurfaces, ref_h);
  guard ref_sub && ref_sub.links[LANE_PENDING].linked;

  let above = ref_sub.links[LANE_PENDING].above;
  let neighbor = if place_above { ref_sub.links[LANE_PENDING].next } else { ref_sub.links[LANE_PENDING].prev };

  let sub = live_slot(state.subsurfaces, sub_h);
  guard sub;

  sub.links[LANE_PENDING] = SubsurfaceLink {
    prev: if place_above { ref_h } else { neighbor },
    next: if place_above { neighbor } else { ref_h },
    above: above,
    linked: true,
  };

  if place_above {
    ref_sub.links[LANE_PENDING].next = sub_h;
  } else {
    ref_sub.links[LANE_PENDING].prev = sub_h;
  }

  let nb = live_slot(state.subsurfaces, neighbor);
  if nb {
    if place_above {
      nb.links[LANE_PENDING].prev = sub_h;
    } else {
      nb.links[LANE_PENDING].next = sub_h;
    }
    return;
  }

  let parent = live_slot(state.surfaces, parent_h);
  guard parent;

  let list .= parent.children[LANE_PENDING].halves[if above { HALF_ABOVE } else { HALF_BELOW }];
  if place_above {
    list.last = sub_h;
  } else {
    list.first = sub_h;
  }
}

// Detaches every child entry in one list of `lane` without touching the other lane.
fn clear_list_lane(state: State&, list: SubsurfaceList&, lane: i64) {
  var cur = list.first;
  while is_set(cur) {
    let sub = live_slot(state.subsurfaces, cur);
    guard sub else { break; }
    let next = sub.links[lane].next;
    sub.links[lane] = SubsurfaceLink {};
    cur = next;
  }
  list = SubsurfaceList {};
}

// Clears both halves (`below` and `above`) of `lane` on `parent_h`.
fn clear_order_lane(state: State&, parent_h: Handle, lane: i64) {
  let parent = live_slot(state.surfaces, parent_h);
  guard parent;

  clear_list_lane(state, parent.children[lane].halves[HALF_BELOW], lane);
  clear_list_lane(state, parent.children[lane].halves[HALF_ABOVE], lane);
}

// Copies one half (`below` or `above`) from `LANE_PENDING` into `LANE_CURRENT`, applying positions.
fn copy_pending_half_to_current(state: State&, parent_h: Handle, above: bool) {
  let parent = live_slot(state.surfaces, parent_h);
  guard parent;

  var cur = parent.children[LANE_PENDING].halves[if above { HALF_ABOVE } else { HALF_BELOW }].first;
  while is_set(cur) {
    let sub = live_slot(state.subsurfaces, cur);
    guard sub else { break; }

    let next = sub.links[LANE_PENDING].next;
    sub.current_x = sub.pending_x;
    sub.current_y = sub.pending_y;
    sub.added = true;

    append_subsurface_lane(state, parent_h, cur, LANE_CURRENT, above);
    cur = next;
  }
}

// Replaces `LANE_CURRENT` on `parent_h` with `LANE_PENDING`, applying pending child positions.
fn apply_pending_order(state: State&, parent_h: Handle) {
  clear_order_lane(state, parent_h, LANE_CURRENT);
  copy_pending_half_to_current(state, parent_h, false);
  copy_pending_half_to_current(state, parent_h, true);
}

// Validates and stages `wl_subsurface.place_above` or `wl_subsurface.place_below` in `LANE_PENDING`.
fn place_subsurface(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  sibling_id: u32,
  above: bool,
) {
  let sub = live_slot(state.subsurfaces, call.handle);
  guard sub;

  let self_surface = sub.surface;
  let parent_h = sub.parent;

  // inert subsurface after parent destruction ignores restacking requests
  guard is_live(state.surfaces, self_surface) && is_live(state.surfaces, parent_h);

  let ref_surf_h, ok = resolve_object(srv, state, call.client_slot, sibling_id, ObjectKind.Surface);
  guard ok else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown sibling wl_surface");
    return;
  }

  // cannot stack relative to self
  guard !same_handle(ref_surf_h, self_surface) else {
    post_error(srv, tx, call, wl::SUBSURFACE_ERROR_BAD_SURFACE, "cannot stack subsurface relative to itself");
    return;
  }

  if same_handle(ref_surf_h, parent_h) {
    unlink_subsurface_lane(state, parent_h, call.handle, LANE_PENDING);
    if above {
      prepend_subsurface_lane(state, parent_h, call.handle, LANE_PENDING, true);
    } else {
      append_subsurface_lane(state, parent_h, call.handle, LANE_PENDING, false);
    }
    return;
  }

  let ref_surface = live_slot(state.surfaces, ref_surf_h);
  let ref_sub_h = if ref_surface { ref_surface.subsurface } else { Handle {} };
  let ref_sub = live_slot(state.subsurfaces, ref_sub_h);
  guard ref_sub && same_handle(ref_sub.parent, parent_h) && ref_sub.links[LANE_PENDING].linked else {
    post_error(srv, tx, call, wl::SUBSURFACE_ERROR_BAD_SURFACE, "reference surface is not the parent or a sibling");
    return;
  }

  unlink_subsurface_lane(state, parent_h, call.handle, LANE_PENDING);
  insert_subsurface_relative(state, parent_h, call.handle, ref_sub_h, above);
}

// Intrusive child snapshot node stored in `state.cached_children` for one parent `CachedCommit`.
struct CachedChild {
  active: bool = false,
  gen: u32 = 0,
  next: Handle = Handle {},
  sub: Handle = Handle {},
  above: bool = false,
  x: i32 = 0,
  y: i32 = 0,
  commit: Handle = Handle {},
}

// Appends one `CachedChild` node onto `commit_h`'s child snapshot list.
fn append_cached_child_node(state: State&, commit_h: Handle, node_h: Handle) {
  let node = live_slot(state.cached_children, node_h);
  guard node;
  node.next = Handle {};

  let cc = live_slot(state.cached_commits, commit_h);
  guard cc;
  let prev_last = cc.last_child;
  if !is_set(cc.first_child) { cc.first_child = node_h; }
  cc.last_child = node_h;

  let prev = live_slot(state.cached_children, prev_last);
  if prev { prev.next = node_h; }
}

// Allocates and appends one `CachedChild` node onto `commit_h`'s child snapshot list.
fn alloc_cached_child(state: State&, sub_h: Handle, above: bool, x: i32, y: i32, commit_h: Handle) -> Handle {
  let handle = next_handle(state.cached_children, state.free_cached_children);
  if state.free_cached_children.len > 0 {
    let _ = state.free_cached_children.pop();
  } else {
    state.cached_children.push(CachedChild {});
  }
  state.cached_children[handle.slot] = CachedChild {
    active: true,
    gen: handle.gen,
    next: Handle {},
    sub: sub_h,
    above: above,
    x: x,
    y: y,
    commit: commit_h,
  };
  state.live_cached_children += 1;
  return handle;
}

// Unlinks and frees the first node matching `sub_h` from detached list `head`, returning its captured commit.
fn pop_matching_cached_child(state: State&, head: Handle&, sub_h: Handle) -> Handle {
  var prev_h = Handle {};
  var cur = head;
  while is_set(cur) {
    let node = live_slot(state.cached_children, cur);
    guard node else { break; }
    let next = node.next;
    if same_handle(node.sub, sub_h) {
      let prev_c = node.commit;
      if is_set(prev_h) {
        let prev = live_slot(state.cached_children, prev_h);
        if prev { prev.next = next; }
      } else {
        head = next;
      }
      release_slot(state.cached_children, state.free_cached_children, state.live_cached_children, cur);
      return prev_c;
    }
    prev_h = cur;
    cur = next;
  }
  return Handle {};
}
