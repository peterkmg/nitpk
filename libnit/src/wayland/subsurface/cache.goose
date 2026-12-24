// Lifetime of synchronized subsurface commits and their captured child lists.
namespace wayland;

// Synchronized surface commit captured until its direct parent commits (or `set_desync` flushes it).
struct CachedCommit {
  active: bool = false,
  gen: u32 = 0,
  next_free: i32 = -1,
  subsurface: ds::Handle = ds::Handle {},
  surface: ds::Handle = ds::Handle {},
  link: ds::HandleLink = ds::HandleLink {},
  image_kind: AttachmentKind = AttachmentKind.Unchanged,
  image: ds::Handle = ds::Handle {},
  mapping: geom::BufferMapping = geom::BufferMapping {},
  regions: SurfaceRegions = SurfaceRegions {},
  input_changed: bool = false,
  opaque_changed: bool = false,
  full_damage: bool = false,
  first_child: ds::Handle = ds::Handle {},
  last_child: ds::Handle = ds::Handle {},
}

// Intrusive child snapshot node stored in `state.cached_children` for one parent `CachedCommit`.
struct CachedChild {
  active: bool = false,
  gen: u32 = 0,
  next_free: i32 = -1,
  next: ds::Handle = ds::Handle {},
  sub: ds::Handle = ds::Handle {},
  above: bool = false,
  x: i32 = 0,
  y: i32 = 0,
  commit: ds::Handle = ds::Handle {},
}

// Reinitializes a `CachedCommit` slot in place without copying large temporaries.
fn init_cached_commit_slot(cc: CachedCommit&, gen: u32, sub_h: ds::Handle, surf_h: ds::Handle) {
  cc.active = true;
  cc.gen = gen;
  cc.subsurface = sub_h;
  cc.surface = surf_h;
  cc.link = ds::HandleLink {};
  cc.image_kind = AttachmentKind.Unchanged;
  cc.image = ds::Handle {};
  cc.mapping = geom::BufferMapping {};
  cc.regions.clear_surface_regions();
  cc.input_changed = false;
  cc.opaque_changed = false;
  cc.full_damage = false;
  cc.first_child = ds::Handle {};
  cc.last_child = ds::Handle {};
}

// Allocates a `CachedCommit` and appends it to `sub_h`'s chronological commit list.
fn alloc_cached_commit(state: State&, sub_h: ds::Handle, surf_h: ds::Handle) -> ds::Handle {
  let sub = state.subsurfaces.live_slot(sub_h);
  guard sub else { return ds::Handle {}; }

  let handle = state.cached_commits.next_handle();
  let slot .= state.cached_commits.claim_slot();
  slot.init_cached_commit_slot(handle.gen, sub_h, surf_h);

  sub.cached_commits.list_push_back(state.cached_commits, handle, slot);
  return handle;
}

// Unlinks `commit_h` from its owning `Subsurface`, clears its shell fields, and frees its slot.
fn free_cached_commit_shell(state: State&, commit_h: ds::Handle) {
  let cc = state.cached_commits.live_slot(commit_h);
  guard cc;

  let sub_h = cc.subsurface;
  cc.regions.clear_surface_regions();
  cc.image = ds::Handle {};

  let sub = state.subsurfaces.live_slot(sub_h);
  if sub {
    sub.cached_commits.list_unlink(state.cached_commits, commit_h, cc);
    if sub.staged.same_handle(commit_h) { sub.staged = ds::Handle {}; }
  } else {
    ds::list_detach_neighbors(state.cached_commits, cc);
  }

  state.cached_commits.release_slot(commit_h);
}

// Allocates a detached `CachedChild` snapshot node storing child `sub_h`'s placement and captured `commit_h`.
fn alloc_cached_child(
  state: State&,
  sub_h: ds::Handle,
  above: bool,
  x: i32,
  y: i32,
  commit_h: ds::Handle
) -> ds::Handle {
  let handle = state.cached_children.next_handle();
  state.cached_children.commit_slot(CachedChild {
    active: true,
    gen: handle.gen,
    next: ds::Handle {},
    sub: sub_h,
    above: above,
    x: x,
    y: y,
    commit: commit_h,
  });

  return handle;
}

// Appends one `CachedChild` node onto `commit_h`'s child snapshot list.
fn append_cached_child_node(state: State&, commit_h: ds::Handle, node_h: ds::Handle) {
  let node = state.cached_children.live_slot(node_h);
  guard node;
  node.next = ds::Handle {};

  let cc = state.cached_commits.live_slot(commit_h);
  guard cc;

  let prev_last = cc.last_child;
  if !cc.first_child.is_set() { cc.first_child = node_h; }

  cc.last_child = node_h;

  let prev = state.cached_children.live_slot(prev_last);
  if prev { prev.next = node_h; }
}

// Detaches and returns `cc`'s intrusive `CachedChild` singly-linked list head.
inline fn take_cached_children(cc: CachedCommit&) -> ds::Handle {
  let head = cc.first_child;
  cc.first_child = ds::Handle {};
  cc.last_child = ds::Handle {};

  return head;
}

// Detaches and returns `commit_h`'s intrusive `CachedChild` singly-linked list head.
fn detach_cached_children(state: State&, commit_h: ds::Handle) -> ds::Handle {
  let cc = state.cached_commits.live_slot(commit_h);
  guard cc else { return ds::Handle {}; }

  return cc.take_cached_children();
}

// Unlinks and frees the first node matching `sub_h` from detached list `head`, returning its captured commit.
fn pop_matching_cached_child(state: State&, head: ds::Handle&, sub_h: ds::Handle) -> ds::Handle {
  var prev_h = ds::Handle {};
  var cur = head;
  while cur.is_set() {
    let node = state.cached_children.live_slot(cur);
    guard node else { break; }

    let next = node.next;
    if node.sub.same_handle(sub_h) {
      let prev_c = node.commit;
      if prev_h.is_set() {
        let prev = state.cached_children.live_slot(prev_h);
        if prev { prev.next = next; }
      } else {
        head = next;
      }

      state.cached_children.release_slot(cur);

      return prev_c;
    }

    prev_h = cur;
    cur = next;
  }

  return ds::Handle {};
}

// Releases every node in detached `CachedChild` list `head` and discards any captured child commits.
recursive fn release_cached_child_list(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  head: ds::Handle,
  notify: bool,
) {
  var cur = head;
  while cur.is_set() {
    let node = state.cached_children.live_slot(cur);
    guard node else { break; }

    let next = node.next;
    let child_c = node.commit;

    state.cached_children.release_slot(cur);

    if child_c.is_set() {
      srv.release_cached_commit(tx, state, child_c, notify);
    }

    cur = next;
  }
}

// Discards `commit_h`, releasing its unapplied image, retiring its callbacks, and discarding captured children.
recursive fn release_cached_commit(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  commit_h: ds::Handle,
  notify: bool,
) {
  let cc = state.cached_commits.live_slot(commit_h);
  guard cc;

  let surf_h = cc.surface;
  let drop_img = if cc.image_kind == AttachmentKind.Replace { cc.image } else { ds::Handle {} };

  cc.image = ds::Handle {};

  let children = cc.take_cached_children();
  state.free_cached_commit_shell(commit_h);

  if drop_img.is_set() {
    let _ = state.release_shm_image(drop_img);
  }

  if surf_h.is_set() {
    srv.retire_cached_callbacks(tx, state, surf_h, commit_h, notify);
  }

  srv.release_cached_child_list(tx, state, children, notify);
}

// Discards every live `CachedCommit` owned by `sub_h` (both staged and ancestor-captured).
fn discard_subsurface_commits(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  sub_h: ds::Handle,
  notify: bool
) {
  loop {
    let sub = state.subsurfaces.live_slot(sub_h);
    guard sub && !sub.cached_commits.list_is_empty() else { break; }

    srv.release_cached_commit(tx, state, sub.cached_commits.first, notify);
  }
}

// Resolves the image a state-only commit inherits, honoring all unapplied cached commits in order.
fn effective_prev_image(state: State&, surface: Surface&) -> ds::Handle {
  if !surface.subsurface.is_set() { return surface.image; }

  let sub = state.subsurfaces.live_slot(surface.subsurface);
  if !sub { return surface.image; }

  var cur = sub.cached_commits.last;
  while cur.is_set() {
    let cc = state.cached_commits.live_slot(cur);
    guard cc else { break; }

    if cc.image_kind == AttachmentKind.Replace { return cc.image; }
    if cc.image_kind == AttachmentKind.Detach { return ds::Handle {}; }

    cur = cc.link.prev;
  }

  return surface.image;
}
