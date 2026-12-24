// Publication of cached commits on parent commits and transitions to desynchronized mode.
namespace wayland;

// Copies surface image, mapping, regions, and damage from `cc` onto `surf` and advances `commit_seq`.
fn apply_cached_surface_fields(state: State&, surf: Surface&, cc: CachedCommit&) -> AttachmentKind, ds::Handle {
  let prev_image = surf.image;
  let image_kind = cc.image_kind;
  let full_damage = cc.full_damage;

  if image_kind == AttachmentKind.Replace {
    surf.image = cc.image;
    cc.image = ds::Handle {};
  } else if image_kind == AttachmentKind.Detach {
    surf.image = ds::Handle {};
  }

  surf.mapping = cc.mapping;

  if cc.input_changed {
    surf.current.input.move_region(cc.regions.input);
    surf.current.default_input = cc.regions.default_input;
  }

  if cc.opaque_changed {
    surf.current.opaque.move_region(cc.regions.opaque);
  }

  if full_damage {
    surf.current.damage.clear_region();

    let img = state.shm_images.live_slot(surf.image);
    if img {
      let sz = surf.mapping.logical_size(geom::Size { width: img.width, height: img.height });
      let _ = surf.current.damage.apply_region_rect(geom::RegionOp.Add, geom::Rect {
        width: sz.width,
        height: sz.height,
      });
    }
  } else {
    surf.current.damage.move_region(cc.regions.damage);
  }

  surf.commit_seq += 1;

  return image_kind, prev_image;
}

// Applies `commit_h` to its `wl_surface`, promotes its callbacks, updates `LANE_CURRENT`,
// and recursively applies captured child commits with one depth increment per parent-child edge.
recursive fn apply_cached_commit(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  commit_h: ds::Handle,
  depth: i32,
) {
  guard depth <= MAX_SUBSURFACE_DEPTH else {
    srv.release_cached_commit(tx, state, commit_h, true);
    return;
  }

  let cc = state.cached_commits.live_slot(commit_h);
  guard cc;

  let surf_h = cc.surface;
  let surf = state.surfaces.live_slot(surf_h);
  guard surf else {
    srv.release_cached_commit(tx, state, commit_h, true);
    return;
  }

  let image_kind, prev_image = state.apply_cached_surface_fields(surf, cc);
  let seq = surf.commit_seq;
  var cur = cc.take_cached_children();

  state.free_cached_commit_shell(commit_h);

  if image_kind != AttachmentKind.Unchanged {
    let _ = state.release_shm_image(prev_image);
  }

  state.promote_cached_callbacks(surf_h, seq, commit_h);

  state.clear_order_lane(surf, LANE_CURRENT);

  while cur.is_set() {
    let node = state.cached_children.live_slot(cur);
    guard node else { break; }

    let next = node.next;
    let sub_h = node.sub;
    let above = node.above;
    let x = node.x;
    let y = node.y;
    let child_c = node.commit;

    state.cached_children.release_slot(cur);

    let c_sub = state.subsurfaces.live_slot(sub_h);
    if c_sub && c_sub.parent.same_handle(surf_h) {
      c_sub.current_x = x;
      c_sub.current_y = y;
      c_sub.added = true;

      state.append_subsurface_lane(surf, sub_h, c_sub, LANE_CURRENT, above);

      if child_c.is_set() {
        srv.apply_cached_commit(tx, state, child_c, depth + 1);
      }
    } else if child_c.is_set() {
      srv.release_cached_commit(tx, state, child_c, true);
    }

    cur = next;
  }
}

// Applies `parent_h`'s pending child order and positions into `LANE_CURRENT`,
// then applies each direct child's staged commit atomically.
fn apply_parent_subsurfaces(srv: server::Server&, tx: slice_pool<u8>&, state: State&, parent_h: ds::Handle) {
  let parent = state.surfaces.live_slot(parent_h);
  guard parent;
  state.apply_pending_order(parent);

  let heads = [
    parent.children[LANE_CURRENT].halves[HALF_BELOW].first,
    parent.children[LANE_CURRENT].halves[HALF_ABOVE].first,
  ];

  for half in 2 {
    var cur = heads[half];
    while cur.is_set() {
      let sub = state.subsurfaces.live_slot(cur);
      guard sub else { break; }

      let next = sub.links[LANE_CURRENT].link.next;
      if sub.staged.is_set() {
        let taken = sub.staged;
        sub.staged = ds::Handle {};
        srv.apply_cached_commit(tx, state, taken, 1);
      }

      cur = next;
    }
  }
}

// Recursively flushes surviving desynchronized children under `parent_h` in linear time (`LANE_PENDING` only).
recursive fn flush_desync_children(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  parent_h: ds::Handle,
  depth: i32,
) -> bool {
  guard depth <= MAX_SUBSURFACE_DEPTH else { return false; }

  let parent = state.surfaces.live_slot(parent_h);
  guard parent else { return false; }

  let heads = [
    parent.children[LANE_PENDING].halves[HALF_BELOW].first,
    parent.children[LANE_PENDING].halves[HALF_ABOVE].first,
  ];

  var applied = false;
  for half in 2 {
    var cur = heads[half];
    while cur.is_set() {
      let child = state.subsurfaces.live_slot(cur);
      guard child else { break; }

      let next = child.links[LANE_PENDING].link.next;
      if !child.sync && srv.apply_desync_transition(tx, state, cur, depth + 1) { applied = true; }

      cur = next;
    }
  }

  return applied;
}

// Applies staged state when `sub_h` transitions from effectively synchronized to desynchronized,
// and propagates the transition to desynchronized descendants in linear time.
recursive fn apply_desync_transition(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  sub_h: ds::Handle,
  depth: i32,
) -> bool {
  guard depth <= MAX_SUBSURFACE_DEPTH else { return false; }

  let sub = state.subsurfaces.live_slot(sub_h);
  guard sub else { return false; }

  let surf_h = sub.surface;
  var applied = false;
  if sub.staged.is_set() {
    let taken = sub.staged;
    sub.staged = ds::Handle {};
    srv.apply_cached_commit(tx, state, taken, depth);
    applied = true;
  }

  if srv.flush_desync_children(tx, state, surf_h, depth) { applied = true; }

  return applied;
}

// Handles `wl_subsurface.set_desync`, immediately applying cached state when transitioning
// from effectively synchronized to effectively desynchronized.
fn handle_set_desync(srv: server::Server&, tx: slice_pool<u8>&, state: State&, sub_h: ds::Handle) {
  let sub = state.subsurfaces.live_slot(sub_h);
  guard sub;

  guard sub.sync && state.is_subsurface_attached(sub);

  let surf_h = sub.surface;
  sub.sync = false;
  if state.is_effectively_sync(surf_h) { return; }

  let applied = srv.apply_desync_transition(tx, state, sub_h, 0);
  if !applied { return; }

  let root_h = state.subsurface_root(surf_h);
  let root = state.surfaces.live_slot(root_h);
  if root && root.window.toplevel.is_set() {
    srv.sync_tree_geometry(tx, state, root_h, 0);
    state.sync_root_default_geometry(root_h);
    state.desktop.revision += 1;
    srv.sync_focus(tx, state);
  }
}
