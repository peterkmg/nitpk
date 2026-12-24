// Owned committed wl_surface.frame callback batch storage, commit, and retirement.
namespace wayland;

import .repaint;

const MAX_PENDING_FRAME_CBS: i64 = 16;
const MAX_SURFACE_FRAME_BATCHES: i64 = 16;
const MAX_FRAME_BATCHES: i64 = 256;

// Outcome of attempting to deliver or retire a committed frame callback batch.
enum FrameDelivery {
  Delivered,
  Held,
  Stale,
  AlreadyRetired,
}

// Committed `wl_surface.frame` callback batch owned independently of pending surface requests.
struct CommittedFrameBatch {
  active: bool = false,
  gen: u32 = 0,
  next_free: i32 = -1,
  client: ds::Handle = ds::Handle {},
  surface: ds::Handle = ds::Handle {},
  link: ds::HandleLink = ds::HandleLink {},
  commit: u64 = 0,
  detached: bool = false,
  ready: bool = false,
  cached_commit: ds::Handle = ds::Handle {},
  callbacks: u32[..16] = [],
}

// Unlinks one live batch from its surface in constant time, including out-of-order cancellation.
//
// **Parameters**
//
// - `state` — Core state owning the surface and its batch list.
// - `batch` — Live batch linked into a live surface.
// - `entry` - Resolved batch to unlink.
fn unlink_surface_batch(state: State&, batch: ds::Handle, entry: CommittedFrameBatch&) {
  let surface = state.surfaces.live_slot(entry.surface);
  guard surface;

  surface.batches.list_unlink(state.frame_batches, batch, entry);
  surface.batch_count -= 1;
}

// Compacts retired batch handles out of `state.frame_queue` in place.
//
// **Parameters**
//
// - `state` — Core state owning the committed frame queue and batch pool.
fn compact_frame_queue(state: State&) {
  if state.frame_batches.live == 0 {
    state.frame_queue.clear();
    return;
  }

  var write_idx: i64 = 0;
  for i in state.frame_queue.len {
    let handle = state.frame_queue[i];
    if state.frame_batches.is_live(handle) {
      if write_idx != i {
        state.frame_queue[write_idx] = handle;
      }

      write_idx += 1;
    }
  }

  state.frame_queue.resize(write_idx, ds::Handle {});
}

// Unlinks a committed batch and returns its slot to the pool free-list.
//
// **Parameters**
//
// - `state` — Core state owning the committed batch pool.
// - `batch` — Generation-checked committed batch handle to release.
fn release_frame_batch(state: State&, batch: ds::Handle) {
  let entry = state.frame_batches.live_slot(batch);
  guard entry;

  state.release_live_batch(batch, entry);
}

// Release a batch already validated by the queue walk.
fn release_live_batch(state: State&, batch: ds::Handle, entry: CommittedFrameBatch&) {
  if entry.callbacks.len > 0 {
    state.unlink_surface_batch(batch, entry);
    entry.callbacks.clear();
  }

  state.frame_batches.release_slot(batch);
}

// Stages `delete_id` without `done` for the callbacks of a destroyed surface.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table and staging buffer.
// - `tx` — Shared transmit byte pool.
// - `client_slot` — Owning client slot index.
// - `callbacks` — Callback wire IDs to remove.
fn retire_callback_ids(srv: server::Server&, tx: slice_pool<u8>&, client_slot: i32, callbacks: const u32[:]) {
  for cb_id in callbacks {
    srv.retire_callback_id(tx, client_slot, cb_id);
  }
}

// Stage deletion next to its optional done event. The caller flushes the entire batch.
fn retire_callback_id(srv: server::Server&, tx: slice_pool<u8>&, client_slot: i32, cb_id: u32) {
  srv.destroy_object(tx, client_slot, cb_id, false);
  if cb_id <= wire::MAX_CLIENT_ID {
    wl::send_display_delete_id(srv.out_buf, wire::DISPLAY_ID, cb_id);
  }
}

// Retires every pending or committed callback owned by a surface.
// When `notify_client` is `true`, emits `delete_id` without `done` for all surface callbacks,
// including detached batches whose completion owner still retires the batch slot separately.
//
// **Parameters**
//
// - `srv` — Wire server owning client slots and wire objects.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning surfaces and committed frame batches.
// - `surface` — Live surface handle being destroyed or torn down.
// - `client_slot` — Owning client slot index.
// - `notify_client` — `true` on `wl_surface.destroy`, `false` on full client disconnect.
fn retire_surface_callbacks(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  surface: ds::Handle,
  client_slot: i32,
  notify_client: bool,
) {
  let target = state.surfaces.live_slot(surface);
  guard target;

  // detached submissions retain their own slots, but lose all callback authority
  var handle = target.batches.first;
  loop {
    let entry = state.frame_batches.live_slot(handle);
    if !entry { break; }

    let next = entry.link.next;
    if notify_client {
      srv.retire_callback_ids(tx, client_slot, entry.callbacks);
    }

    if entry.detached {
      state.unlink_surface_batch(handle, entry);
      entry.callbacks.clear();
    } else {
      state.release_live_batch(handle, entry);
    }

    handle = next;
  }

  if notify_client {
    srv.retire_callback_ids(tx, client_slot, target.pending_frame_cbs);
    srv.queue_events(tx, client_slot);
  }
  target.pending_frame_cbs.clear();

  if state.frame_batches.live == 0 {
    state.frame_queue.clear();
  }
}

// Reinitializes a frame batch slot in place with its owner metadata and committed callback IDs.
//
// **Parameters**
//
// - `batch` — Frame batch slot to reset in place.
// - `gen` — Non-zero generation counter assigned to this slot lifecycle.
// - `client` — Generation-checked owning connection handle.
// - `surface` — Generation-checked owning surface handle.
// - `callbacks` — Committed `wl_callback` wire IDs copied into this batch.
fn init_frame_batch(
  batch: CommittedFrameBatch&,
  gen: u32,
  client: ds::Handle,
  surface: ds::Handle,
  callbacks: const u32[:],
) {
  batch.active = true;
  batch.gen = gen;
  batch.client = client;
  batch.surface = surface;
  batch.link = ds::HandleLink {};
  batch.detached = false;
  batch.ready = false;
  batch.cached_commit = ds::Handle {};
  batch.callbacks.clear();
  batch.callbacks.append(callbacks);
}

// Reports whether `surface`'s pending frame callbacks can fit within per-surface and global batch limits.
inline fn can_commit_frame_callbacks(state: const State&, surface: const Surface&) -> bool {
  return surface.pending_frame_cbs.len == 0
    || (surface.batch_count < MAX_SURFACE_FRAME_BATCHES && state.frame_batches.live < MAX_FRAME_BATCHES);
}

// Moves a surface's uncommitted frame callbacks into an owned committed batch queued for repaint,
// resetting recycled batch slots in place without copying a full struct temporary.
// Posts `no_memory` if per-surface or global committed batch limits are exceeded.
//
// **Parameters**
//
// - `srv` — Wire server owning client slots and error delivery.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning surfaces and committed frame batches.
// - `call` — Request metadata for the committed surface.
//
// **Returns**
//
// `true` if all pending callbacks were queued or the surface had none.
// `false` for a stale surface or after posting a batch limit error.
fn commit_frame_callbacks(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  cached_commit: ds::Handle = ds::Handle {},
) -> bool {
  let target = state.surfaces.live_slot(call.handle);
  guard target else { return false; }

  if target.pending_frame_cbs.len == 0 { return true; }

  // enforce bounded per-surface and global committed batch limits
  guard state.can_commit_frame_callbacks(target) else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "too many committed frame callbacks");
    return false;
  }

  if state.frame_queue.len >= MAX_FRAME_BATCHES || state.frame_queue.len > 2 * state.frame_batches.live {
    state.compact_frame_queue();
  }

  let client = ds::Handle { slot: call.client_slot, gen: srv.clients[call.client_slot].gen };

  let handle = state.frame_batches.next_handle();
  let slot .= state.frame_batches.claim_slot();
  slot.init_frame_batch(handle.gen, client, call.handle, target.pending_frame_cbs);
  target.batches.list_push_back(state.frame_batches, handle, slot);

  let cached = cached_commit.is_set();
  slot.cached_commit = cached_commit;
  slot.commit = if cached { 0 } else { target.commit_seq + 1 };
  target.pending_frame_cbs.clear();
  target.batch_count += 1;
  state.frame_queue.push(handle);

  if state.frame_batches.live > state.max_frame_batches {
    state.max_frame_batches = state.frame_batches.live;
  }

  return true;
}

// Rebinds cached frame batches tagged with `from_commit` onto `to_commit` during commit merging.
fn rebind_cached_callbacks(state: State&, surface_h: ds::Handle, from_commit: ds::Handle, to_commit: ds::Handle) {
  let surface = state.surfaces.live_slot(surface_h);
  guard surface;

  var handle = surface.batches.first;
  while handle.is_set() {
    let entry = state.frame_batches.live_slot(handle);
    guard entry else { break; }

    if entry.cached_commit.same_handle(from_commit) {
      entry.cached_commit = to_commit;
    }

    handle = entry.link.next;
  }
}

// Promotes cached frame batches belonging to `commit_h` on `surface_h` to `commit_seq` in FIFO order.
fn promote_cached_callbacks(state: State&, surface_h: ds::Handle, commit_seq: u64, commit_h: ds::Handle) {
  let surface = state.surfaces.live_slot(surface_h);
  guard surface;

  var handle = surface.batches.first;
  while handle.is_set() {
    let entry = state.frame_batches.live_slot(handle);
    guard entry else { break; }

    if entry.cached_commit.same_handle(commit_h) {
      entry.cached_commit = ds::Handle {};
      entry.commit = commit_seq;
    }

    handle = entry.link.next;
  }
}

// Retires cached frame batches belonging to `commit_h` on `surface_h`, preserving other batches.
fn retire_cached_callbacks(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  surface_h: ds::Handle,
  commit_h: ds::Handle,
  notify_client: bool,
) {
  let surface = state.surfaces.live_slot(surface_h);
  guard surface;

  let client_slot = surface.client_slot;
  var retired_any = false;
  var handle = surface.batches.first;
  while handle.is_set() {
    let entry = state.frame_batches.live_slot(handle);
    guard entry else { break; }

    let next = entry.link.next;
    if entry.cached_commit.same_handle(commit_h) {
      if notify_client {
        srv.retire_callback_ids(tx, client_slot, entry.callbacks);
        retired_any = true;
      }

      state.release_live_batch(handle, entry);
    }

    handle = next;
  }

  if notify_client && retired_any {
    srv.queue_events(tx, client_slot);
  }
  if state.frame_batches.live == 0 {
    state.frame_queue.clear();
  }
}
