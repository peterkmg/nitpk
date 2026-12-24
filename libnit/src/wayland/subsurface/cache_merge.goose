// Staging and coalescing of synchronized subsurface commits.
namespace wayland;

// Target handle and recursion depth passed through cached child list reconciliation.
struct MergeTarget {
  dst: ds::Handle = ds::Handle {},
  depth: i32 = 0,
}

// Unions `src_damage` rects into `dst`, falling back to `full_damage` if region limits are exceeded.
fn merge_cached_damage(dst: CachedCommit&, src_damage: geom::Region&, was_active: bool) {
  if dst.full_damage || src_damage.rect_count == 0 { return; }

  if !was_active {
    dst.regions.damage.move_region(src_damage);
    return;
  }

  for i in src_damage.rect_count {
    let area = src_damage.region_rect(i);
    if !dst.regions.damage.apply_region_rect(geom::RegionOp.Add, area) {
      dst.full_damage = true;
      break;
    }
  }
}

// Applies a `Replace` or `Detach` attachment update onto `dst`, returning any displaced image handle.
fn apply_cached_attachment(dst: CachedCommit&, kind: AttachmentKind, img: ds::Handle) -> ds::Handle {
  var dropped = ds::Handle {};
  if kind == AttachmentKind.Replace {
    if dst.image_kind == AttachmentKind.Replace { dropped = dst.image; }
    dst.image_kind = AttachmentKind.Replace;
    dst.image = img;
  } else if kind == AttachmentKind.Detach {
    if dst.image_kind == AttachmentKind.Replace { dropped = dst.image; }
    dst.image_kind = AttachmentKind.Detach;
    dst.image = ds::Handle {};
    dst.regions.damage.clear_region();
    dst.full_damage = false;
  }

  return dropped;
}

// Merges surface-level fields (image, mapping, regions, damage) from `src_slot` into `dst_slot`.
fn merge_cached_fields(state: State&, dst_slot: i32, src_slot: i32) -> ds::Handle {
  let dst .= state.cached_commits.items[dst_slot];
  let src .= state.cached_commits.items[src_slot];

  let remapped = dst.mapping.transform != src.mapping.transform || dst.mapping.scale != src.mapping.scale;
  let dropped = dst.apply_cached_attachment(src.image_kind, src.image);

  if src.image_kind == AttachmentKind.Replace { src.image = ds::Handle {}; }
  if remapped || src.full_damage { dst.full_damage = true; }

  dst.mapping = src.mapping;

  if src.input_changed {
    dst.regions.input.move_region(src.regions.input);
    dst.regions.default_input = src.regions.default_input;
    dst.input_changed = true;
  }

  if src.opaque_changed {
    dst.regions.opaque.move_region(src.regions.opaque);
    dst.opaque_changed = true;
  }

  dst.merge_cached_damage(src.regions.damage, true);

  return dropped;
}

// Reconciles detached lists `old_head` and `new_head` onto `target.dst`, merging matching child commits.
recursive fn merge_cached_child_lists(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  target: MergeTarget,
  old_head: ds::Handle,
  new_head: ds::Handle,
) {
  var rem_old = old_head;
  var cur = new_head;
  while cur.is_set() {
    let node = state.cached_children.live_slot(cur);
    guard node else { break; }

    let next = node.next;
    let sub_h = node.sub;
    var merged = node.commit;
    let prev_c = state.pop_matching_cached_child(rem_old, sub_h);

    if state.cached_commits.is_live(prev_c) {
      if state.cached_commits.is_live(merged) {
        srv.merge_cached_commit(tx, state, prev_c, merged, target.depth + 1);
      }

      merged = prev_c;
    }

    let updated = state.cached_children.live_slot(cur);
    if updated { updated.commit = merged; }

    state.append_cached_child_node(target.dst, cur);

    cur = next;
  }

  srv.release_cached_child_list(tx, state, rem_old, true);
}

// Merges two live commits, folding the newer `src_h` into the older `dst_h` for the same subsurface.
recursive fn merge_cached_commit(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  dst_h: ds::Handle,
  src_h: ds::Handle,
  depth: i32,
) {
  guard depth <= MAX_SUBSURFACE_DEPTH;
  guard !dst_h.same_handle(src_h);

  let surf_h = state.cached_commits.items[dst_h.slot].surface;
  let dropped = state.merge_cached_fields(dst_h.slot, src_h.slot);
  if dropped.is_set() {
    let _ = state.release_shm_image(dropped);
  }

  state.rebind_cached_callbacks(surf_h, src_h, dst_h);

  let old_head = state.detach_cached_children(dst_h);
  let new_head = state.detach_cached_children(src_h);

  state.free_cached_commit_shell(src_h);

  let target = MergeTarget { dst: dst_h, depth: depth };
  srv.merge_cached_child_lists(tx, state, target, old_head, new_head);
}

// Captures `surface_h`'s `LANE_PENDING` children (positions, order, and staged child commits) into `commit_h`.
fn snapshot_cached_children(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  surface_h: ds::Handle,
  commit_h: ds::Handle,
  merging: bool,
) {
  let surf = state.surfaces.live_slot(surface_h);
  guard surf;

  let old_head = if merging { state.detach_cached_children(commit_h) } else { ds::Handle {} };

  var new_head = ds::Handle {};
  var new_tail = ds::Handle {};

  for half in 2 {
    var cur = surf.children[LANE_PENDING].halves[half].first;
    while cur.is_set() {
      let c_sub = state.subsurfaces.live_slot(cur);
      guard c_sub else { break; }

      let next = c_sub.links[LANE_PENDING].link.next;
      let taken = c_sub.staged;

      c_sub.staged = ds::Handle {};

      let node_h = state.alloc_cached_child(cur, half == HALF_ABOVE, c_sub.pending_x, c_sub.pending_y, taken);
      if !new_head.is_set() { new_head = node_h; }

      let prev = state.cached_children.live_slot(new_tail);
      if prev { prev.next = node_h; }

      new_tail = node_h;
      cur = next;
    }
  }

  // the snapshot is already linked in paint order when there is nothing to merge
  if !old_head.is_set() {
    let commit = state.cached_commits.live_slot(commit_h);
    guard commit else { return; }

    commit.first_child = new_head;
    commit.last_child = new_tail;
    return;
  }

  let target = MergeTarget { dst: commit_h, depth: 0 };
  srv.merge_cached_child_lists(tx, state, target, old_head, new_head);
}

// Merges pending surface attachment, mapping, regions, and damage from `surf` into `cc`.
fn merge_pending_into_cached(
  surf: Surface&,
  cc: CachedCommit&,
  apply: CommitApply,
  damage: geom::Region&,
  merging: bool,
) -> ds::Handle {
  let old_mapping = if merging { cc.mapping } else { surf.mapping };
  let remapped = old_mapping.transform != surf.pending_mapping.transform
    || old_mapping.scale != surf.pending_mapping.scale;

  let dropped = cc.apply_cached_attachment(apply.kind, apply.image);

  if apply.kind == AttachmentKind.Replace && damage.rect_count == 0 {
    cc.full_damage = true;
  }

  if remapped { cc.full_damage = true; }
  cc.mapping = surf.pending_mapping;

  if surf.input_changed {
    cc.regions.input.move_region(surf.pending.input);
    cc.regions.default_input = surf.pending.default_input;
    cc.input_changed = true;
    surf.input_changed = false;
  }

  if surf.opaque_changed {
    cc.regions.opaque.move_region(surf.pending.opaque);
    cc.opaque_changed = true;
    surf.opaque_changed = false;
  }

  cc.merge_cached_damage(damage, merging);

  surf.attachment = Attachment {};
  surf.buffer_damage.clear_region();
  surf.pending.damage.clear_region();

  return dropped;
}

// Merges a validated commit on an effectively synchronized subsurface into `sub.staged`
// and captures direct children's pending order, positions, and staged commits atomically.
fn stage_cached_commit(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  surface_h: ds::Handle,
  apply: CommitApply,
  damage: geom::Region&,
) -> ds::Handle {
  let surf = state.surfaces.live_slot(surface_h);
  guard surf else { return ds::Handle {}; }

  let sub_h = surf.subsurface;
  let sub = state.subsurfaces.live_slot(sub_h);
  guard sub else { return ds::Handle {}; }

  let merging = state.cached_commits.is_live(sub.staged);
  var commit_h = sub.staged;
  if !merging {
    commit_h = state.alloc_cached_commit(sub_h, surface_h);
    guard commit_h.is_set() else { return ds::Handle {}; }

    sub.staged = commit_h;
  }

  let cc = state.cached_commits.live_slot(commit_h);
  guard cc else { return ds::Handle {}; }

  let dropped = surf.merge_pending_into_cached(cc, apply, damage, merging);
  if dropped.is_set() {
    let _ = state.release_shm_image(dropped);
  }

  srv.snapshot_cached_children(tx, state, surface_h, commit_h, merging);

  return commit_h;
}
