// Generation-checked cached commit pool for atomic multi-level synchronized subsurface publication.
namespace core;

// Synchronized surface commit captured until its direct parent commits (or `set_desync` flushes it).
struct CachedCommit {
  active: bool = false,
  gen: u32 = 0,
  subsurface: Handle = Handle {},
  surface: Handle = Handle {},
  prev_for_sub: Handle = Handle {},
  next_for_sub: Handle = Handle {},
  image_kind: AttachmentKind = AttachmentKind.Unchanged,
  image: Handle = Handle {},
  mapping: geom::BufferMapping = geom::BufferMapping {},
  regions: SurfaceRegions = SurfaceRegions {},
  input_changed: bool = false,
  opaque_changed: bool = false,
  full_damage: bool = false,
  first_child: Handle = Handle {},
  last_child: Handle = Handle {},
}

// Target handle and recursion depth passed through cached child list reconciliation.
struct MergeTarget {
  dst: Handle = Handle {},
  depth: i32 = 0,
}

// Reinitializes a `CachedCommit` slot in place without copying large temporaries.
fn init_cached_commit_slot(cc: CachedCommit&, gen: u32, sub_h: Handle, surf_h: Handle, prev_h: Handle) {
  cc.active = true;
  cc.gen = gen;
  cc.subsurface = sub_h;
  cc.surface = surf_h;
  cc.prev_for_sub = prev_h;
  cc.next_for_sub = Handle {};
  cc.image_kind = AttachmentKind.Unchanged;
  cc.image = Handle {};
  cc.mapping = geom::BufferMapping {};
  clear_surface_regions(cc.regions);
  cc.input_changed = false;
  cc.opaque_changed = false;
  cc.full_damage = false;
  cc.first_child = Handle {};
  cc.last_child = Handle {};
}

// Detaches and returns `commit_h`'s intrusive `CachedChild` singly-linked list head.
fn detach_cached_children(state: State&, commit_h: Handle) -> Handle {
  let cc = live_slot(state.cached_commits, commit_h);
  guard cc else { return Handle {}; }
  let head = cc.first_child;
  cc.first_child = Handle {};
  cc.last_child = Handle {};
  return head;
}

// Allocates a `CachedCommit` and appends it to `sub_h`'s chronological commit list.
fn alloc_cached_commit(state: State&, sub_h: Handle, surf_h: Handle) -> Handle {
  let sub = live_slot(state.subsurfaces, sub_h);
  guard sub else { return Handle {}; }

  let tail = sub.cached_tail;
  let handle = next_handle(state.cached_commits, state.free_cached_commits);
  if state.free_cached_commits.len > 0 {
    let _ = state.free_cached_commits.pop();
  } else {
    state.cached_commits.push(CachedCommit {});
  }

  init_cached_commit_slot(state.cached_commits[handle.slot], handle.gen, sub_h, surf_h, tail);
  state.live_cached_commits += 1;

  let prev = live_slot(state.cached_commits, tail);
  if prev { prev.next_for_sub = handle; }

  let owner = live_slot(state.subsurfaces, sub_h);
  if owner {
    if !is_set(owner.cached_head) { owner.cached_head = handle; }
    owner.cached_tail = handle;
  }
  return handle;
}

// Unlinks `commit_h` from its owning `Subsurface`'s chronological commit list and `staged` pointer.
fn unlink_cached_commit(state: State&, commit_h: Handle) {
  let cc = live_slot(state.cached_commits, commit_h);
  guard cc;

  let sub_h = cc.subsurface;
  let prev_h = cc.prev_for_sub;
  let next_h = cc.next_for_sub;
  cc.prev_for_sub = Handle {};
  cc.next_for_sub = Handle {};

  let prev = live_slot(state.cached_commits, prev_h);
  if prev { prev.next_for_sub = next_h; }
  let next = live_slot(state.cached_commits, next_h);
  if next { next.prev_for_sub = prev_h; }

  let sub = live_slot(state.subsurfaces, sub_h);
  guard sub;
  if same_handle(sub.cached_head, commit_h) { sub.cached_head = next_h; }
  if same_handle(sub.cached_tail, commit_h) { sub.cached_tail = prev_h; }
  if same_handle(sub.staged, commit_h) { sub.staged = Handle {}; }
}

// Releases the `CachedCommit` slot shell after its children and payload have been drained.
fn free_cached_commit_shell(state: State&, commit_h: Handle) {
  unlink_cached_commit(state, commit_h);
  let cc = live_slot(state.cached_commits, commit_h);
  guard cc;
  clear_surface_regions(cc.regions);
  cc.image = Handle {};
  release_slot(state.cached_commits, state.free_cached_commits, state.live_cached_commits, commit_h);
}

// Discards `commit_h`, releasing its unapplied image, retiring its callbacks, and discarding captured children.
recursive fn release_cached_commit(
  srv: wire::Server&, tx: slice_pool<u8>&, state: State&, commit_h: Handle, notify: bool,
) {
  let cc = live_slot(state.cached_commits, commit_h);
  guard cc;

  let surf_h = cc.surface;
  let drop_img = if cc.image_kind == AttachmentKind.Replace { cc.image } else { Handle {} };
  cc.image = Handle {};

  var cur = detach_cached_children(state, commit_h);
  free_cached_commit_shell(state, commit_h);

  if is_set(drop_img) { let _ = release_shm_image(state, drop_img); }
  if is_set(surf_h) { retire_cached_callbacks(srv, tx, state, surf_h, commit_h, notify); }

  while is_set(cur) {
    let node = live_slot(state.cached_children, cur);
    guard node else { break; }
    let next = node.next;
    let child_c = node.commit;
    release_slot(state.cached_children, state.free_cached_children, state.live_cached_children, cur);
    if is_set(child_c) { release_cached_commit(srv, tx, state, child_c, notify); }
    cur = next;
  }
}

// Discards every live `CachedCommit` owned by `sub_h` (both staged and ancestor-captured).
fn discard_subsurface_commits(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, sub_h: Handle, notify: bool) {
  loop {
    let sub = live_slot(state.subsurfaces, sub_h);
    guard sub && is_set(sub.cached_head) else { break; }
    release_cached_commit(srv, tx, state, sub.cached_head, notify);
  }
}

// Unions `src_damage` rects into `dst`, falling back to `full_damage` if region limits are exceeded.
fn merge_cached_damage(dst: CachedCommit&, src_damage: geom::Region&, was_active: bool) {
  if dst.full_damage || src_damage.rect_count == 0 { return; }
  if !was_active {
    geom::move_region(dst.regions.damage, src_damage);
    return;
  }
  for i in src_damage.rect_count {
    let area = geom::region_rect(src_damage, i);
    if !geom::apply_region_rect(dst.regions.damage, geom::RegionOp.Add, area) {
      dst.full_damage = true;
      break;
    }
  }
}

// Merges surface-level fields (image, mapping, regions, damage) from `src_slot` into `dst_slot`.
fn merge_cached_fields(state: State&, dst_slot: i32, src_slot: i32) -> Handle {
  var dropped = Handle {};
  let src_kind = state.cached_commits[src_slot].image_kind;
  let src_img = state.cached_commits[src_slot].image;
  let src_map = state.cached_commits[src_slot].mapping;
  let dst_map = state.cached_commits[dst_slot].mapping;
  let remapped = dst_map.transform != src_map.transform || dst_map.scale != src_map.scale;

  if src_kind == AttachmentKind.Replace {
    if state.cached_commits[dst_slot].image_kind == AttachmentKind.Replace {
      dropped = state.cached_commits[dst_slot].image;
    }
    state.cached_commits[dst_slot].image_kind = AttachmentKind.Replace;
    state.cached_commits[dst_slot].image = src_img;
    state.cached_commits[src_slot].image = Handle {};
  } else if src_kind == AttachmentKind.Detach {
    if state.cached_commits[dst_slot].image_kind == AttachmentKind.Replace {
      dropped = state.cached_commits[dst_slot].image;
    }
    state.cached_commits[dst_slot].image_kind = AttachmentKind.Detach;
    state.cached_commits[dst_slot].image = Handle {};
    geom::clear_region(state.cached_commits[dst_slot].regions.damage);
    state.cached_commits[dst_slot].full_damage = false;
  }

  if remapped || state.cached_commits[src_slot].full_damage {
    state.cached_commits[dst_slot].full_damage = true;
  }
  state.cached_commits[dst_slot].mapping = src_map;

  if state.cached_commits[src_slot].input_changed {
    geom::move_region(state.cached_commits[dst_slot].regions.input, state.cached_commits[src_slot].regions.input);
    state.cached_commits[dst_slot].regions.default_input = state.cached_commits[src_slot].regions.default_input;
    state.cached_commits[dst_slot].input_changed = true;
  }
  if state.cached_commits[src_slot].opaque_changed {
    geom::move_region(state.cached_commits[dst_slot].regions.opaque, state.cached_commits[src_slot].regions.opaque);
    state.cached_commits[dst_slot].opaque_changed = true;
  }

  var src_dmg = geom::Region {};
  geom::move_region(src_dmg, state.cached_commits[src_slot].regions.damage);
  merge_cached_damage(state.cached_commits[dst_slot], src_dmg, true);
  geom::clear_region(src_dmg);
  return dropped;
}

// Reconciles detached lists `old_head` and `new_head` onto `target.dst`, merging matching child commits.
recursive fn merge_cached_child_lists(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  target: MergeTarget,
  old_head: Handle,
  new_head: Handle,
) {
  var rem_old = old_head;
  var cur = new_head;
  while is_set(cur) {
    let node = live_slot(state.cached_children, cur);
    guard node else { break; }
    let next = node.next;
    let sub_h = node.sub;
    var merged = node.commit;
    let prev_c = pop_matching_cached_child(state, rem_old, sub_h);
    if is_live(state.cached_commits, prev_c) && is_live(state.cached_commits, merged) {
      merge_cached_commit(srv, tx, state, prev_c, merged, target.depth + 1);
      merged = prev_c;
    } else if is_live(state.cached_commits, prev_c) {
      merged = prev_c;
    }
    let updated = live_slot(state.cached_children, cur);
    if updated { updated.commit = merged; }
    append_cached_child_node(state, target.dst, cur);
    cur = next;
  }

  while is_set(rem_old) {
    let node = live_slot(state.cached_children, rem_old);
    guard node else { break; }
    let next = node.next;
    let old_c = node.commit;
    release_slot(state.cached_children, state.free_cached_children, state.live_cached_children, rem_old);
    if is_live(state.cached_commits, old_c) { release_cached_commit(srv, tx, state, old_c, true); }
    rem_old = next;
  }
}

// Merges a newer captured commit `src_h` into an older captured commit `dst_h` for the same subsurface.
recursive fn merge_cached_commit(
  srv: wire::Server&, tx: slice_pool<u8>&, state: State&, dst_h: Handle, src_h: Handle, depth: i32,
) {
  guard depth <= MAX_SUBSURFACE_DEPTH;
  guard !same_handle(dst_h, src_h);
  guard is_live(state.cached_commits, dst_h) && is_live(state.cached_commits, src_h);

  let surf_h = state.cached_commits[dst_h.slot].surface;
  let dropped = merge_cached_fields(state, dst_h.slot, src_h.slot);
  if is_set(dropped) { let _ = release_shm_image(state, dropped); }
  rebind_cached_callbacks(state, surf_h, src_h, dst_h);

  let old_head = detach_cached_children(state, dst_h);
  let new_head = detach_cached_children(state, src_h);
  free_cached_commit_shell(state, src_h);

  let target = MergeTarget {
    dst: dst_h,
    depth: depth
  };
  merge_cached_child_lists(srv, tx, state, target, old_head, new_head);
}

// Captures `surface_h`'s `LANE_PENDING` children (positions, order, and staged child commits) into `commit_h`.
fn snapshot_cached_children(
  srv: wire::Server&, tx: slice_pool<u8>&, state: State&, surface_h: Handle, commit_h: Handle, merging: bool,
) {
  let old_head = if merging { detach_cached_children(state, commit_h) } else { Handle {} };

  var new_head = Handle {};
  var new_tail = Handle {};
  for half in 2 {
    let surf = live_slot(state.surfaces, surface_h);
    guard surf else { break; }
    var cur = surf.children[LANE_PENDING].halves[half].first;
    while is_set(cur) {
      let c_sub = live_slot(state.subsurfaces, cur);
      guard c_sub else { break; }
      let next = c_sub.links[LANE_PENDING].next;
      let taken = c_sub.staged;
      c_sub.staged = Handle {};
      let node_h = alloc_cached_child(state, cur, half == HALF_ABOVE, c_sub.pending_x, c_sub.pending_y, taken);
      if !is_set(new_head) { new_head = node_h; }
      let prev = live_slot(state.cached_children, new_tail);
      if prev { prev.next = node_h; }
      new_tail = node_h;
      cur = next;
    }
  }

  let target = MergeTarget {
    dst: commit_h,
    depth: 0
  };
  merge_cached_child_lists(srv, tx, state, target, old_head, new_head);
}

// Merges pending surface attachment, mapping, regions, and damage from `surf` into `cc`.
fn merge_pending_into_cached(
  surf: Surface&, cc: CachedCommit&, apply: CommitApply, damage: geom::Region&, merging: bool,
) -> Handle {
  let old_mapping = if merging { cc.mapping } else { surf.mapping };
  let remapped = old_mapping.transform != surf.pending_mapping.transform ||
    old_mapping.scale != surf.pending_mapping.scale;

  var dropped = Handle {};
  if apply.kind == AttachmentKind.Replace {
    if cc.image_kind == AttachmentKind.Replace { dropped = cc.image; }
    cc.image_kind = AttachmentKind.Replace;
    cc.image = apply.image;
    if damage.rect_count == 0 { cc.full_damage = true; }
  } else if apply.kind == AttachmentKind.Detach {
    if cc.image_kind == AttachmentKind.Replace { dropped = cc.image; }
    cc.image_kind = AttachmentKind.Detach;
    cc.image = Handle {};
    geom::clear_region(cc.regions.damage);
    cc.full_damage = false;
  }

  if remapped { cc.full_damage = true; }
  cc.mapping = surf.pending_mapping;
  if surf.input_changed {
    geom::move_region(cc.regions.input, surf.pending.input);
    cc.regions.default_input = surf.pending.default_input;
    cc.input_changed = true;
    surf.input_changed = false;
  }
  if surf.opaque_changed {
    geom::move_region(cc.regions.opaque, surf.pending.opaque);
    cc.opaque_changed = true;
    surf.opaque_changed = false;
  }
  merge_cached_damage(cc, damage, merging);
  surf.attachment = Attachment {};
  geom::clear_region(surf.buffer_damage);
  geom::clear_region(surf.pending.damage);
  return dropped;
}

// Merges a validated commit on an effectively synchronized subsurface into `sub.staged`
// and captures direct children's pending order, positions, and staged commits atomically.
fn stage_cached_commit(
  srv: wire::Server&, tx: slice_pool<u8>&, state: State&, surface_h: Handle, apply: CommitApply, damage: geom::Region&,
) -> Handle {
  let surf = live_slot(state.surfaces, surface_h);
  guard surf else { return Handle {}; }
  let sub_h = surf.subsurface;
  let sub = live_slot(state.subsurfaces, sub_h);
  guard sub else { return Handle {}; }

  let merging = is_live(state.cached_commits, sub.staged);
  let commit_h = if merging { sub.staged } else { alloc_cached_commit(state, sub_h, surface_h) };
  guard is_set(commit_h) else { return Handle {}; }
  let owner_sub = live_slot(state.subsurfaces, sub_h);
  if owner_sub { owner_sub.staged = commit_h; }

  let cur_surf = live_slot(state.surfaces, surface_h);
  let cc = live_slot(state.cached_commits, commit_h);
  guard cur_surf && cc else { return Handle {}; }

  let dropped = merge_pending_into_cached(cur_surf, cc, apply, damage, merging);
  if is_set(dropped) { let _ = release_shm_image(state, dropped); }
  snapshot_cached_children(srv, tx, state, surface_h, commit_h, merging);
  return commit_h;
}

// Copies surface image, mapping, regions, and damage from `cc` onto `surf` and advances `commit_seq`.
fn apply_cached_surface_fields(state: State&, surf: Surface&, cc: CachedCommit&) -> AttachmentKind, Handle {
  let prev_image = surf.image;
  let image_kind = cc.image_kind;
  let full_damage = cc.full_damage;
  if image_kind == AttachmentKind.Replace {
    surf.image = cc.image;
    cc.image = Handle {};
  } else if image_kind == AttachmentKind.Detach {
    surf.image = Handle {};
  }
  surf.mapping = cc.mapping;
  if cc.input_changed {
    geom::move_region(surf.current.input, cc.regions.input);
    surf.current.default_input = cc.regions.default_input;
  }
  if cc.opaque_changed { geom::move_region(surf.current.opaque, cc.regions.opaque); }
  geom::move_region(surf.current.damage, cc.regions.damage);
  if full_damage {
    geom::clear_region(surf.current.damage);
    let img = live_slot(state.shm_images, surf.image);
    if img {
      let sz = geom::logical_size(surf.mapping, geom::Size {
        width: img.width,
        height: img.height
      });
      let _ = geom::apply_region_rect(surf.current.damage, geom::RegionOp.Add, geom::rect(0, 0, sz.width, sz.height));
    }
  }
  surf.commit_seq += 1;
  return image_kind, prev_image;
}

// Applies `commit_h` to its `wl_surface`, promotes its callbacks, updates `LANE_CURRENT`,
// and recursively applies captured child commits with one depth increment per parent-child edge.
recursive fn apply_cached_commit(
  srv: wire::Server&, tx: slice_pool<u8>&, state: State&, commit_h: Handle, depth: i32,
) {
  guard depth <= MAX_SUBSURFACE_DEPTH;
  let cc = live_slot(state.cached_commits, commit_h);
  guard cc;
  let surf_h = cc.surface;
  let surf = live_slot(state.surfaces, surf_h);
  guard surf else {
    release_cached_commit(srv, tx, state, commit_h, true);
    return;
  }
  let image_kind, prev_image = apply_cached_surface_fields(state, surf, cc);
  let seq = surf.commit_seq;
  var cur = detach_cached_children(state, commit_h);

  free_cached_commit_shell(state, commit_h);
  if image_kind != AttachmentKind.Unchanged { let _ = release_shm_image(state, prev_image); }
  promote_cached_callbacks(state, surf_h, seq, commit_h);

  clear_order_lane(state, surf_h, LANE_CURRENT);
  while is_set(cur) {
    let node = live_slot(state.cached_children, cur);
    guard node else { break; }
    let next = node.next;
    let sub_h = node.sub;
    let above = node.above;
    let x = node.x;
    let y = node.y;
    let child_c = node.commit;
    release_slot(state.cached_children, state.free_cached_children, state.live_cached_children, cur);

    let c_sub = live_slot(state.subsurfaces, sub_h);
    if c_sub && same_handle(c_sub.parent, surf_h) {
      c_sub.current_x = x;
      c_sub.current_y = y;
      c_sub.added = true;
      append_subsurface_lane(state, surf_h, sub_h, LANE_CURRENT, above);
      if is_set(child_c) { apply_cached_commit(srv, tx, state, child_c, depth + 1); }
    } else if is_set(child_c) {
      release_cached_commit(srv, tx, state, child_c, true);
    }
    cur = next;
  }
}
