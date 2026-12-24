// Direct unit tests for `ds::HandlePool`, `ds::HandleList` / `HandleLink`, and `ds::SlotQueue64`.
namespace handle_list_test;

import goosetest;
import src.ds.handle;
import src.ds.handle_list;
import src.ds.slot_queue;
import src.wayland.desktop;
import src.wayland.state;
import src.wayland.subsurface.order;
import src.wayland.subsurface.subsurface;

// Asserts that `list` walks identically forward (`first..last`) and backward (`last..first`).
fn assert_order(
  t: goosetest::Test&,
  list: const ds::HandleList&,
  pool: ds::HandlePool<wayland::RegistryTombstone>&,
  expected: const ds::Handle[:],
) {
  if expected.len == 0 {
    t.assert_true(list.list_is_empty());
    t.assert_false(list.first.is_set());
    t.assert_false(list.last.is_set());
    return;
  }

  t.assert_false(list.list_is_empty());
  t.assert_true(list.first.same_handle(expected[0]));
  t.assert_true(list.last.same_handle(expected[expected.len - 1]));

  var cur = list.first;
  for i in expected.len {
    t.assert_true(cur.same_handle(expected[i]));
    let node = pool.live_slot(cur);
    t.assert_true(node != null);
    if node {
      if i == 0 {
        t.assert_false(node.link.prev.is_set());
      } else {
        t.assert_true(node.link.prev.same_handle(expected[i - 1]));
      }
      cur = node.link.next;
    }
  }
  t.assert_false(cur.is_set());

  var rev = list.last;
  for step in expected.len {
    let idx = expected.len - 1 - step;
    t.assert_true(rev.same_handle(expected[idx]));
    let node = pool.live_slot(rev);
    t.assert_true(node != null);
    if node {
      if idx == expected.len - 1 {
        t.assert_false(node.link.next.is_set());
      } else {
        t.assert_true(node.link.next.same_handle(expected[idx + 1]));
      }
      rev = node.link.prev;
    }
  }
  t.assert_false(rev.is_set());
}

fn alloc_node(pool: ds::HandlePool<wayland::RegistryTombstone>&) -> ds::Handle {
  let h = pool.next_handle();
  pool.commit_slot(wayland::RegistryTombstone { active: true, gen: h.gen, .. });
  return h;
}

fn test_handle_list_ops_and_stale_reuse(t: goosetest::Test&) {
  var pool = ds::HandlePool<wayland::RegistryTombstone> {};
  var list = ds::HandleList {};

  assert_order(t, list, pool, []);
  t.assert_false(list.list_pop_front(pool).is_set());
  t.assert_false(list.list_pop_back(pool).is_set());

  // singleton push_back and unlink back to empty
  let a = alloc_node(pool);
  list.list_push_back(pool, a, pool.items[a.slot]);
  assert_order(t, list, pool, [a]);

  list.list_unlink(pool, a, pool.items[a.slot]);
  assert_order(t, list, pool, []);

  // push_back, push_front, insert_after, insert_before
  let b = alloc_node(pool);
  let c = alloc_node(pool);
  let d = alloc_node(pool);
  list.list_push_back(pool, b, pool.items[b.slot]);
  list.list_push_front(pool, a, pool.items[a.slot]);
  list.list_insert_after(pool, c, pool.items[c.slot], a);
  list.list_insert_before(pool, d, pool.items[d.slot], b);
  assert_order(t, list, pool, [a, c, d, b]);

  // unlink interior node via detach_neighbors (simulating dead list owner)
  ds::list_detach_neighbors(pool, pool.items[c.slot]);
  assert_order(t, list, pool, [a, d, b]);
  t.assert_false(pool.items[c.slot].link.prev.is_set());
  t.assert_false(pool.items[c.slot].link.next.is_set());

  // repeat unlink on detached node leaves other list members untouched
  list.list_unlink(pool, c, pool.items[c.slot]);
  assert_order(t, list, pool, [a, d, b]);

  // recycle c's slot; stale handle c must not match new generation c2
  pool.release_slot(c);
  let c2 = alloc_node(pool);
  t.assert_eq(c.slot, c2.slot);
  t.assert_false(c.same_handle(c2));
  t.assert_false(pool.is_live(c));

  list.list_push_back(pool, c2, pool.items[c2.slot]);
  assert_order(t, list, pool, [a, d, b, c2]);

  // pop_front and pop_back
  t.assert_true(list.list_pop_front(pool).same_handle(a));
  assert_order(t, list, pool, [d, b, c2]);
  t.assert_true(list.list_pop_back(pool).same_handle(c2));
  assert_order(t, list, pool, [d, b]);

  // list_take_all resets list and returns prior head
  let taken = list.list_take_all();
  t.assert_true(taken.same_handle(d));
  t.assert_true(list.list_is_empty());
}

fn test_handle_list_range_moves_and_lanes(t: goosetest::Test&) {
  var pool = ds::HandlePool<wayland::RegistryTombstone> {};
  var list = ds::HandleList {};

  let a = alloc_node(pool);
  let b = alloc_node(pool);
  let c = alloc_node(pool);
  let d = alloc_node(pool);
  list.list_push_back(pool, a, pool.items[a.slot]);
  list.list_push_back(pool, b, pool.items[b.slot]);
  list.list_push_back(pool, c, pool.items[c.slot]);
  list.list_push_back(pool, d, pool.items[d.slot]);
  assert_order(t, list, pool, [a, b, c, d]);

  // move multi-node range [b..c] to front and back
  let mid = ds::HandleList { first: b, last: c };
  list.list_move_range_to_front(pool, mid);
  assert_order(t, list, pool, [b, c, a, d]);
  list.list_move_range_to_front(pool, mid);
  assert_order(t, list, pool, [b, c, a, d]);

  list.list_move_range_to_back(pool, mid);
  assert_order(t, list, pool, [a, d, b, c]);
  list.list_move_range_to_back(pool, mid);
  assert_order(t, list, pool, [a, d, b, c]);

  // move singleton range [d..d] after b and before a
  let single = ds::HandleList { first: d, last: d };
  list.list_move_range_after(pool, single, b);
  assert_order(t, list, pool, [a, b, d, c]);
  list.list_move_range_before(pool, single, a);
  assert_order(t, list, pool, [d, a, b, c]);

  // stale or endpoint anchors leave list untouched
  let stale = ds::Handle { slot: 99, gen: 1 };
  list.list_move_range_after(pool, mid, stale);
  list.list_move_range_before(pool, mid, stale);
  list.list_move_range_after(pool, single, d);
  list.list_move_range_before(pool, single, d);
  list.list_move_range_after(pool, mid, b);
  list.list_move_range_before(pool, mid, c);
  assert_order(t, list, pool, [d, a, b, c]);

  // verify independent subsurface lanes on the same pool slots
  var subs = ds::HandlePool<wayland::Subsurface> {};
  var pending = ds::HandleList {};
  var current = ds::HandleList {};

  let s0 = subs.next_handle();
  subs.commit_slot(wayland::Subsurface { active: true, gen: s0.gen, .. });
  let s1 = subs.next_handle();
  subs.commit_slot(wayland::Subsurface { active: true, gen: s1.gen, .. });

  // pending: [s0, s1], current: [s1, s0]
  pending.list_push_back(subs, s0, subs.items[s0.slot], 0);
  pending.list_push_back(subs, s1, subs.items[s1.slot], 0);
  current.list_push_back(subs, s1, subs.items[s1.slot], 1);
  current.list_push_back(subs, s0, subs.items[s0.slot], 1);

  // unlinking s0 from lane 0 must not disturb lane 1
  pending.list_unlink(subs, s0, subs.items[s0.slot], 0);
  t.assert_true(pending.first.same_handle(s1));
  t.assert_true(pending.last.same_handle(s1));
  t.assert_false(subs.items[s1.slot].links[0].link.prev.is_set());

  t.assert_true(current.first.same_handle(s1));
  t.assert_true(current.last.same_handle(s0));
  t.assert_true(subs.items[s1.slot].links[1].link.next.same_handle(s0));
  t.assert_true(subs.items[s0.slot].links[1].link.prev.same_handle(s1));
}

fn test_slot_queue_64_fifo_dedup_and_remove(t: goosetest::Test&) {
  var q = ds::SlotQueue64 {};
  t.assert_true(q.slot_queue_is_empty());
  t.assert_eq(-1, q.slot_queue_pop());

  // out-of-range slots are rejected
  t.assert_false(q.slot_queue_push(-1));
  t.assert_false(q.slot_queue_push(64));
  t.assert_false(q.slot_queue_contains(-1));
  t.assert_false(q.slot_queue_contains(64));

  // push deduplicates and preserves FIFO order across wrap-around
  t.assert_true(q.slot_queue_push(3));
  t.assert_false(q.slot_queue_push(3));
  t.assert_true(q.slot_queue_push(7));
  t.assert_true(q.slot_queue_push(63));
  t.assert_true(q.slot_queue_contains(7));
  t.assert_eq(3, q.len);

  // remove interior entry while keeping order of remaining slots
  t.assert_true(q.slot_queue_remove(7));
  t.assert_false(q.slot_queue_remove(7));
  t.assert_false(q.slot_queue_contains(7));
  t.assert_eq(3, q.slot_queue_pop());
  t.assert_eq(63, q.slot_queue_pop());
  t.assert_eq(-1, q.slot_queue_pop());
  t.assert_true(q.slot_queue_is_empty());

  // fill to capacity, pop 4 slots so head wraps past 63, then remove across wrap boundary
  for i in 64 { t.assert_true(q.slot_queue_push(i as i32)); }
  t.assert_false(q.slot_queue_push(0));
  t.assert_eq(64, q.len);

  for i in 4 { t.assert_eq(i as i32, q.slot_queue_pop()); }
  t.assert_eq(4, q.head);
  t.assert_eq(60, q.len);

  // re-enqueue 0..3 at physical indices 0..3 (wrapped past 63)
  for i in 4 { t.assert_true(q.slot_queue_push(i as i32)); }
  t.assert_eq(64, q.len);
  t.assert_eq(4, q.head);

  // remove one entry before the wrap (62) and one after the wrap (1)
  t.assert_true(q.slot_queue_remove(62));
  t.assert_true(q.slot_queue_remove(1));
  t.assert_eq(62, q.len);
  t.assert_false(q.slot_queue_contains(62));
  t.assert_false(q.slot_queue_contains(1));

  // drain and verify exact FIFO order across the wrap boundary
  for i in 4..64 {
    if i == 62 { continue; }
    t.assert_eq(i as i32, q.slot_queue_pop());
  }
  t.assert_eq(0, q.slot_queue_pop());
  t.assert_eq(2, q.slot_queue_pop());
  t.assert_eq(3, q.slot_queue_pop());
  t.assert_eq(-1, q.slot_queue_pop());
  t.assert_true(q.slot_queue_is_empty());
  t.assert_eq(0, q.mask);

  // clear resets non-empty state
  t.assert_true(q.slot_queue_push(5));
  q.slot_queue_clear();
  t.assert_true(q.slot_queue_is_empty());
  t.assert_eq(0, q.mask);
}

fn test_handle_pool_freelist_and_rollover(t: goosetest::Test&) {
  var pool = ds::HandlePool<wayland::RegistryTombstone> {};
  t.assert_eq(-1, pool.free_head);
  t.assert_eq(0, pool.live);

  // mix commit_slot and claim_slot allocations
  let h0 = pool.next_handle();
  pool.commit_slot(wayland::RegistryTombstone { active: true, gen: h0.gen, .. });
  let h1 = pool.next_handle();
  let s1 .= pool.claim_slot();
  s1.active = true;
  s1.gen = h1.gen;
  let h2 = pool.next_handle();
  pool.commit_slot(wayland::RegistryTombstone { active: true, gen: h2.gen, .. });
  t.assert_eq(3, pool.live);
  t.assert_eq(-1, pool.free_head);

  // multi-slot LIFO release order: release h0 then h2 -> free_head == 2 -> next_free == 0 -> -1
  pool.release_slot(h0);
  t.assert_eq(2, pool.live);
  t.assert_eq(h0.slot, pool.free_head);
  pool.release_slot(h2);
  t.assert_eq(1, pool.live);
  t.assert_eq(h2.slot, pool.free_head);
  t.assert_eq(h0.slot, pool.items[h2.slot].next_free);

  // double release is a safe no-op
  pool.release_slot(h2);
  t.assert_eq(1, pool.live);
  t.assert_eq(h2.slot, pool.free_head);

  // claim_slot pops h2 first with gen == 2, then commit_slot pops h0 with gen == 2
  let h2_b = pool.next_handle();
  t.assert_eq(h2.slot, h2_b.slot);
  t.assert_eq(2, h2_b.gen);
  let s2 .= pool.claim_slot();
  s2.active = true;
  s2.gen = h2_b.gen;
  t.assert_eq(2, pool.live);
  t.assert_eq(h0.slot, pool.free_head);
  t.assert_eq(-1, pool.items[h2_b.slot].next_free);

  // releasing stale handle h2 must not disturb live h2_b
  pool.release_slot(h2);
  t.assert_true(pool.is_live(h2_b));
  t.assert_eq(2, pool.live);

  let h0_b = pool.next_handle();
  t.assert_eq(h0.slot, h0_b.slot);
  t.assert_eq(2, h0_b.gen);
  pool.commit_slot(wayland::RegistryTombstone { active: true, gen: h0_b.gen, .. });
  t.assert_eq(3, pool.live);
  t.assert_eq(-1, pool.free_head);

  // generation rollover wraps MAX_HANDLE_GEN -> 1 (never 0)
  pool.items[h1.slot].gen = ds::MAX_HANDLE_GEN;
  pool.release_slot(ds::Handle { slot: h1.slot, gen: ds::MAX_HANDLE_GEN });
  let h1_wrap = pool.next_handle();
  t.assert_eq(h1.slot, h1_wrap.slot);
  t.assert_eq(1, h1_wrap.gen);
}
