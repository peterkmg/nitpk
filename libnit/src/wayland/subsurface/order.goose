// Intrusive doubly-linked child order lists for pending and current subsurface stacks.
namespace wayland;

const LANE_PENDING: i64 = 0;
const LANE_CURRENT: i64 = 1;

const HALF_BELOW: i64 = 0;
const HALF_ABOVE: i64 = 1;

// Ordered direct children of one surface split around the parent surface (`HALF_BELOW`, `HALF_ABOVE`).
struct SubsurfaceOrder {
  halves: ds::HandleList[2] = default<ds::HandleList[2]>(),
}

// Per-lane intrusive list links stored on a `Subsurface`.
struct SubsurfaceLink {
  link: ds::HandleLink = ds::HandleLink {},
  above: bool = false,
  linked: bool = false,
}

// Maps an `above` flag to its child-order half index (`HALF_ABOVE` or `HALF_BELOW`).
inline fn order_half(above: bool) -> i64 {
  if above { HALF_ABOVE } else { HALF_BELOW }
}

// Exposes a subsurface's per-lane child-order link to `HandleList` operations.
inline fn ds::node_link(sub: wayland::Subsurface&, lane: i64) -> HandleLink& {
  return sub.links[lane].link;
}

// Detached parents have no list head, but their neighbors still need unlinking.
fn unlink_subsurface_lane(state: State&, parent: Surface?, sub_h: ds::Handle, sub: Subsurface&, lane: i64) {
  guard sub.links[lane].linked;

  let above = sub.links[lane].above;
  sub.links[lane].above = false;
  sub.links[lane].linked = false;

  if parent {
    parent.children[lane].halves[order_half(above)].list_unlink(state.subsurfaces, sub_h, sub, lane);
  } else {
    ds::list_detach_neighbors(state.subsurfaces, sub, lane);
  }
}

// Append an unlinked child to the requested half of its parent's stack.
fn append_subsurface_lane(
  state: State&,
  parent: Surface&,
  sub_h: ds::Handle,
  sub: Subsurface&,
  lane: i64,
  above: bool
) {
  sub.links[lane].above = above;
  sub.links[lane].linked = true;

  parent.children[lane].halves[order_half(above)].list_push_back(state.subsurfaces, sub_h, sub, lane);
}

// Clears both halves of a parent's order lane.
fn clear_order_lane(state: State&, parent: Surface&, lane: i64) {
  for half in 2 {
    var cur = parent.children[lane].halves[half].list_take_all();
    while cur.is_set() {
      let sub = state.subsurfaces.live_slot(cur);
      guard sub else { break; }

      let next = sub.links[lane].link.next;
      sub.links[lane] = SubsurfaceLink {};
      cur = next;
    }
  }
}

// Replace current order and positions with the pending child list.
fn apply_pending_order(state: State&, parent: Surface&) {
  state.clear_order_lane(parent, LANE_CURRENT);

  for half in 2 {
    let above = half == HALF_ABOVE;
    var cur = parent.children[LANE_PENDING].halves[half].first;
    while cur.is_set() {
      let sub = state.subsurfaces.live_slot(cur);
      guard sub else { break; }

      let next = sub.links[LANE_PENDING].link.next;
      sub.current_x = sub.pending_x;
      sub.current_y = sub.pending_y;
      sub.added = true;
      state.append_subsurface_lane(parent, cur, sub, LANE_CURRENT, above);
      cur = next;
    }
  }
}

// Validates and stages `wl_subsurface.place_above` or `wl_subsurface.place_below` in `LANE_PENDING`.
fn place_subsurface(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  sibling_id: u32,
  above: bool,
) {
  let sub = state.subsurfaces.live_slot(call.handle);
  guard sub;

  // inert subsurface after parent destruction ignores restacking requests
  let parent = state.surfaces.live_slot(sub.parent);
  guard parent && state.surfaces.is_live(sub.surface);

  let self_surface = sub.surface;
  let parent_h = sub.parent;

  let ref_surf_h, ok = srv.resolve_object(state, call.client_slot, sibling_id, ObjectKind.Surface);
  guard ok else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown sibling wl_surface");
    return;
  }

  // cannot stack relative to self
  guard !ref_surf_h.same_handle(self_surface) else {
    post_error(srv, tx, call, wl::SUBSURFACE_ERROR_BAD_SURFACE, "cannot stack subsurface relative to itself");
    return;
  }

  if ref_surf_h.same_handle(parent_h) {
    state.unlink_subsurface_lane(parent, call.handle, sub, LANE_PENDING);
    if above {
      sub.links[LANE_PENDING].above = true;
      sub.links[LANE_PENDING].linked = true;
      parent.children[LANE_PENDING].halves[HALF_ABOVE].list_push_front(
        state.subsurfaces,
        call.handle,
        sub,
        LANE_PENDING
      );
    } else {
      state.append_subsurface_lane(parent, call.handle, sub, LANE_PENDING, false);
    }
    return;
  }

  let ref_surface = state.surfaces.live_slot(ref_surf_h);
  let ref_sub_h = if ref_surface { ref_surface.subsurface } else { ds::Handle {} };
  let ref_sub = state.subsurfaces.live_slot(ref_sub_h);
  guard ref_sub && ref_sub.parent.same_handle(parent_h) && ref_sub.links[LANE_PENDING].linked else {
    post_error(srv, tx, call, wl::SUBSURFACE_ERROR_BAD_SURFACE, "reference surface is not the parent or a sibling");
    return;
  }

  state.unlink_subsurface_lane(parent, call.handle, sub, LANE_PENDING);
  let sibling .= ref_sub.links[LANE_PENDING];
  sub.links[LANE_PENDING].above = sibling.above;
  sub.links[LANE_PENDING].linked = true;

  // unlinking an adjacent child may have changed the sibling's neighbors
  let neighbors = if above {
    ds::HandleLink { prev: ref_sub_h, next: sibling.link.next }
  } else {
    ds::HandleLink { prev: sibling.link.prev, next: ref_sub_h }
  };
  let list .= parent.children[LANE_PENDING].halves[order_half(sibling.above)];
  list.list_link_between(state.subsurfaces, call.handle, sub, neighbors, LANE_PENDING);
}
