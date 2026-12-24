// Intrusive doubly-linked list primitives over generation-checked `HandlePool` storage.
namespace ds;

import .handle;

// Endpoints of an intrusive doubly-linked list over generation-checked handles (`first` to `last`).
struct HandleList {
  first: Handle = Handle {},
  last: Handle = Handle {},
}

// Intrusive doubly-linked neighbor handles embedded in a pool node.
struct HandleLink {
  prev: Handle = Handle {},
  next: Handle = Handle {},
}

// Returns the intrusive list link stored on `item` (overload via `ds::node_link` for nested or lane-indexed links).
inline fn node_link<T>(item: T&, lane: i64) -> HandleLink& {
  let _ = lane;
  return item.link;
}

// Reports whether `list` contains no elements.
inline fn list_is_empty(list: const HandleList&) -> bool {
  return !list.first.is_set();
}

// Detaches all elements from `list`, returning its previous `first` handle for bulk teardown.
inline fn list_take_all(list: HandleList&) -> Handle {
  let head = list.first;
  list = HandleList {};
  return head;
}

// Inserts detached node `h` between `neighbors.prev` and `neighbors.next` in `list`.
// Callers must pass live adjacent handles in `list`, or empty handles for list boundaries.
fn list_link_between<T>(
  list: HandleList&,
  pool: HandlePool<T>&,
  h: Handle,
  node: T&,
  neighbors: HandleLink,
  lane: i64 = 0,
) {
  let link .= node_link(node, lane);
  link = neighbors;

  let prev = pool.live_slot(neighbors.prev);
  if prev { node_link(prev, lane).next = h; } else { list.first = h; }

  let next = pool.live_slot(neighbors.next);
  if next { node_link(next, lane).prev = h; } else { list.last = h; }
}

// Appends detached node `h` to the tail (`last`) of `list`.
inline fn list_push_back<T>(
  list: HandleList&,
  pool: HandlePool<T>&,
  h: Handle,
  node: T&,
  lane: i64 = 0,
) {
  let prev_h = list.last;
  let link .= node_link(node, lane);
  link = HandleLink { prev: prev_h, next: Handle { } };

  let prev = pool.live_slot(prev_h);
  if prev {
    node_link(prev, lane).next = h;
  } else {
    list.first = h;
  }

  list.last = h;
}

// Prepends detached node `h` to the head (`first`) of `list`.
inline fn list_push_front<T>(
  list: HandleList&,
  pool: HandlePool<T>&,
  h: Handle,
  node: T&,
  lane: i64 = 0,
) {
  let next_h = list.first;
  let link .= node_link(node, lane);
  link = HandleLink { prev: Handle { }, next: next_h };

  let next = pool.live_slot(next_h);
  if next {
    node_link(next, lane).prev = h;
  } else {
    list.last = h;
  }

  list.first = h;
}

// Inserts detached node `h` immediately after live node `ref_h` in `list`.
inline fn list_insert_after<T>(
  list: HandleList&,
  pool: HandlePool<T>&,
  h: Handle,
  node: T&,
  ref_h: Handle,
  lane: i64 = 0,
) {
  let ref_node = pool.live_slot(ref_h);
  guard ref_node;

  let neighbors = HandleLink { prev: ref_h, next: node_link(ref_node, lane).next };
  list.list_link_between(pool, h, node, neighbors, lane);
}

// Inserts detached node `h` immediately before live node `ref_h` in `list`.
inline fn list_insert_before<T>(
  list: HandleList&,
  pool: HandlePool<T>&,
  h: Handle,
  node: T&,
  ref_h: Handle,
  lane: i64 = 0,
) {
  let ref_node = pool.live_slot(ref_h);
  guard ref_node;

  let neighbors = HandleLink { prev: node_link(ref_node, lane).prev, next: ref_h };
  list.list_link_between(pool, h, node, neighbors, lane);
}

// Unlinks `h` from `list` in constant time and clears its neighbor handles.
// `h` must belong to `list` or already be detached.
fn list_unlink<T>(
  list: HandleList&,
  pool: HandlePool<T>&,
  h: Handle,
  node: T&,
  lane: i64 = 0,
) {
  let link .= node_link(node, lane);
  let saved = link;
  link = HandleLink {};

  let prev = pool.live_slot(saved.prev);
  if prev {
    node_link(prev, lane).next = saved.next;
  } else if list.first.same_handle(h) {
    list.first = saved.next;
  }

  let next = pool.live_slot(saved.next);
  if next {
    node_link(next, lane).prev = saved.prev;
  } else if list.last.same_handle(h) {
    list.last = saved.prev;
  }
}

// Rewires `node`'s surviving neighbors and clears its link when the owning `HandleList` is already gone.
fn list_detach_neighbors<T>(pool: HandlePool<T>&, node: T&, lane: i64 = 0) {
  let link .= node_link(node, lane);
  let saved = link;
  link = HandleLink {};

  let prev = pool.live_slot(saved.prev);
  if prev {
    node_link(prev, lane).next = saved.next;
  }

  let next = pool.live_slot(saved.next);
  if next {
    node_link(next, lane).prev = saved.prev;
  }
}

// Removes and returns the head (`first`) handle of `list`, or an empty handle if empty or stale.
fn list_pop_front<T>(list: HandleList&, pool: HandlePool<T>&, lane: i64 = 0) -> Handle {
  let h = list.first;
  let node = pool.live_slot(h);
  guard node else { return Handle {}; }

  list.list_unlink(pool, h, node, lane);

  return h;
}

// Removes and returns the tail (`last`) handle of `list`, or an empty handle if empty or stale.
fn list_pop_back<T>(list: HandleList&, pool: HandlePool<T>&, lane: i64 = 0) -> Handle {
  let h = list.last;
  let node = pool.live_slot(h);
  guard node else { return Handle {}; }

  list.list_unlink(pool, h, node, lane);

  return h;
}

// Splices contiguous detached nodes `range` (`first..last`) between `prev_h` and `next_h` in `list`.
// Callers must pass live adjacent handles in `list`, or empty handles for list boundaries.
fn list_link_range<T>(
  list: HandleList&,
  pool: HandlePool<T>&,
  range: HandleList,
  prev_h: Handle,
  next_h: Handle,
  lane: i64 = 0,
) {
  let first = pool.live_slot(range.first);
  guard first;
  let last = pool.live_slot(range.last);
  guard last;

  node_link(first, lane).prev = prev_h;
  node_link(last, lane).next = next_h;

  let prev = pool.live_slot(prev_h);
  if prev {
    node_link(prev, lane).next = range.first;
  } else {
    list.first = range.first;
  }

  let next = pool.live_slot(next_h);
  if next {
    node_link(next, lane).prev = range.last;
  } else {
    list.last = range.last;
  }
}

// Unlinks contiguous nodes `range` (`first..last`) from `list` and clears their outer links.
// `range` must belong to `list` or already be detached.
fn list_unlink_range<T>(list: HandleList&, pool: HandlePool<T>&, range: HandleList, lane: i64 = 0) {
  let first = pool.live_slot(range.first);
  guard first;

  let last = pool.live_slot(range.last);
  guard last;

  let prev_h = node_link(first, lane).prev;
  let next_h = node_link(last, lane).next;

  node_link(first, lane).prev = Handle {};
  node_link(last, lane).next = Handle {};

  let prev = pool.live_slot(prev_h);
  if prev {
    node_link(prev, lane).next = next_h;
  } else if list.first.same_handle(range.first) {
    list.first = next_h;
  }

  let next = pool.live_slot(next_h);
  if next {
    node_link(next, lane).prev = prev_h;
  } else if list.last.same_handle(range.last) {
    list.last = prev_h;
  }
}

// Moves contiguous nodes `range` (`first..last`) to the tail (`last`) of `list`.
inline fn list_move_range_to_back<T>(
  list: HandleList&,
  pool: HandlePool<T>&,
  range: HandleList,
  lane: i64 = 0,
) {
  if range.last.same_handle(list.last) { return; }
  guard pool.is_live(range.first) && pool.is_live(range.last);

  list.list_unlink_range(pool, range, lane);
  list.list_link_range(pool, range, list.last, Handle {}, lane);
}

// Moves contiguous nodes `range` (`first..last`) to the head (`first`) of `list`.
inline fn list_move_range_to_front<T>(
  list: HandleList&,
  pool: HandlePool<T>&,
  range: HandleList,
  lane: i64 = 0,
) {
  if range.first.same_handle(list.first) { return; }
  guard pool.is_live(range.first) && pool.is_live(range.last);

  list.list_unlink_range(pool, range, lane);
  list.list_link_range(pool, range, Handle {}, list.first, lane);
}

// Moves contiguous nodes `range` (`first..last`) immediately after live `anchor_h` in `list`.
// `anchor_h` must be a live node in `list` outside `range` (endpoint anchors no-op safely).
fn list_move_range_after<T>(
  list: HandleList&,
  pool: HandlePool<T>&,
  range: HandleList,
  anchor_h: Handle,
  lane: i64 = 0,
) {
  guard !anchor_h.same_handle(range.first) && !anchor_h.same_handle(range.last);

  let first = pool.live_slot(range.first);
  guard first && pool.is_live(range.last);

  if node_link(first, lane).prev.same_handle(anchor_h) { return; }

  let anchor = pool.live_slot(anchor_h);
  guard anchor;

  list.list_unlink_range(pool, range, lane);

  let next_h = node_link(anchor, lane).next;
  list.list_link_range(pool, range, anchor_h, next_h, lane);
}

// Moves contiguous nodes `range` (`first..last`) immediately before live `anchor_h` in `list`.
// `anchor_h` must be a live node in `list` outside `range` (endpoint anchors no-op safely).
fn list_move_range_before<T>(
  list: HandleList&,
  pool: HandlePool<T>&,
  range: HandleList,
  anchor_h: Handle,
  lane: i64 = 0,
) {
  guard !anchor_h.same_handle(range.first) && !anchor_h.same_handle(range.last);

  let last = pool.live_slot(range.last);
  guard last && pool.is_live(range.first);

  if node_link(last, lane).next.same_handle(anchor_h) { return; }

  let anchor = pool.live_slot(anchor_h);
  guard anchor;

  list.list_unlink_range(pool, range, lane);

  let prev_h = node_link(anchor, lane).prev;
  list.list_link_range(pool, range, prev_h, anchor_h, lane);
}
