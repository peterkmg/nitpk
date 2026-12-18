// Owned committed wl_surface.frame callback batch storage, commit, and retirement.
namespace core;

import .repaint;

// Unlinks one live batch from its surface in constant time, including out-of-order cancellation.
//
// **Parameters**
//
// - `state` — Core state owning the surface and its batch list.
// - `batch` — Live batch linked into a live surface.
fn unlink_surface_batch(state: State&, batch: Handle) {
  let entry = live_slot(state.frame_batches, batch);
  guard entry;

  let surface_handle = entry.surface;
  let prev = entry.prev;
  let next = entry.next;

  let surface = live_slot(state.surfaces, surface_handle);
  guard surface;

  let prev_batch = live_slot(state.frame_batches, prev);
  if prev_batch {
    prev_batch.next = next;
  } else {
    surface.first_batch = next;
  }

  let next_batch = live_slot(state.frame_batches, next);
  if next_batch {
    next_batch.prev = prev;
  } else {
    surface.last_batch = prev;
  }

  surface.batch_count -= 1;

  // clear links on the unlinked batch so detached slots never retain stale neighbors
  let unlinked = live_slot(state.frame_batches, batch);
  if unlinked {
    unlinked.prev = Handle {};
    unlinked.next = Handle {};
  }
}

// Compacts retired batch handles out of `state.frame_queue` in place.
//
// **Parameters**
//
// - `state` — Core state owning the committed frame queue and batch pool.
fn compact_frame_queue(state: State&) {
  if state.live_frame_batches == 0 {
    state.frame_queue.clear();
    return;
  }

  var write_idx: i64 = 0;
  for i in state.frame_queue.len {
    let handle = state.frame_queue[i];
    if is_live(state.frame_batches, handle) {
      if write_idx != i {
        state.frame_queue[write_idx] = handle;
      }

      write_idx += 1;
    }
  }

  state.frame_queue.resize(write_idx, Handle {});
}

// Unlinks a committed batch and returns its slot to the pool free-list.
//
// **Parameters**
//
// - `state` — Core state owning the committed batch pool.
// - `batch` — Generation-checked committed batch handle to release.
fn release_frame_batch(state: State&, batch: Handle) {
  let entry = live_slot(state.frame_batches, batch);
  guard entry;

  let has_callbacks = entry.callbacks.len > 0;
  let surface_handle = entry.surface;

  if has_callbacks && is_live(state.surfaces, surface_handle) {
    unlink_surface_batch(state, batch);
  }

  let cleared = live_slot(state.frame_batches, batch);
  if cleared {
    cleared.callbacks.clear();
  }

  release_slot(state.frame_batches, state.free_frame_batches, state.live_frame_batches, batch);
}

// Stages `delete_id` without `done` for the callbacks of a destroyed surface.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table and staging buffer.
// - `tx` — Shared transmit byte pool.
// - `client_slot` — Owning client slot index.
// - `callbacks` — Callback wire IDs to remove.
fn retire_callback_ids(srv: wire::Server&, tx: slice_pool<u8>&, client_slot: i32, callbacks: const u32[:]) {
  for cb_id in callbacks {
    wire::destroy_object(srv, tx, client_slot, cb_id, false);

    if cb_id <= wire::MAX_CLIENT_ID {
      wl::send_display_delete_id(srv.out_buf, wire::DISPLAY_ID, cb_id);
    }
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
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  surface: Handle,
  client_slot: i32,
  notify_client: bool,
) {
  let initial = live_slot(state.surfaces, surface);
  guard initial;

  // detached submissions retain their own slots, but lose all callback authority
  var handle = initial.first_batch;
  loop {
    let entry = live_slot(state.frame_batches, handle);
    if !entry { break; }

    let next = entry.next;
    let detached = entry.detached;
    if notify_client {
      retire_callback_ids(srv, tx, client_slot, entry.callbacks);
    }

    if detached {
      unlink_surface_batch(state, handle);

      let remaining = live_slot(state.frame_batches, handle);
      if remaining {
        remaining.callbacks.clear();
      }
    } else {
      release_frame_batch(state, handle);
    }

    handle = next;
  }

  let final_surface = live_slot(state.surfaces, surface);
  if final_surface {
    if notify_client {
      retire_callback_ids(srv, tx, client_slot, final_surface.pending_frame_cbs);
      wire::queue_events(srv, tx, client_slot);
    }

    final_surface.pending_frame_cbs.clear();
  }

  if state.live_frame_batches == 0 {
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
// - `prev` — Previous batch handle in the surface's commit order.
// - `callbacks` — Committed `wl_callback` wire IDs copied into this batch.
fn init_frame_batch(
  batch: CommittedFrameBatch&,
  gen: u32,
  client: Handle,
  surface: Handle,
  prev: Handle,
  callbacks: const u32[:],
) {
  batch.active = true;
  batch.gen = gen;
  batch.client = client;
  batch.surface = surface;
  batch.prev = prev;
  batch.next = Handle {};
  batch.detached = false;
  batch.ready = false;
  batch.cached_commit = Handle {};
  batch.callbacks.clear();
  batch.callbacks.append(callbacks);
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
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  cached_commit: Handle = Handle {},
) -> bool {
  let initial = live_slot(state.surfaces, call.handle);
  guard initial else { return false; }

  if initial.pending_frame_cbs.len == 0 { return true; }

  // enforce bounded per-surface and global committed batch limits
  guard initial.batch_count < MAX_SURFACE_FRAME_BATCHES
    && state.live_frame_batches < MAX_FRAME_BATCHES else {
      post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "too many committed frame callbacks");
      return false;
  }

  if state.frame_queue.len >= MAX_FRAME_BATCHES || state.frame_queue.len > 2 * state.live_frame_batches {
    compact_frame_queue(state);
  }

  let handle = next_handle(state.frame_batches, state.free_frame_batches);
  if state.free_frame_batches.len > 0 {
    let _ = state.free_frame_batches.pop();
  } else {
    state.frame_batches.push(CommittedFrameBatch {});
  }

  let client = make_handle(call.client_slot, srv.clients[call.client_slot].gen);
  let surface = live_slot(state.surfaces, call.handle);
  guard surface else { return false; }

  let prev_batch = live_slot(state.frame_batches, surface.last_batch);
  if prev_batch {
    prev_batch.next = handle;
  } else {
    surface.first_batch = handle;
  }

  init_frame_batch(
    state.frame_batches[handle.slot],
    handle.gen,
    client,
    call.handle,
    surface.last_batch,
    surface.pending_frame_cbs,
  );

  let cached = is_set(cached_commit);
  state.frame_batches[handle.slot].cached_commit = cached_commit;
  state.frame_batches[handle.slot].commit = if cached { 0 } else { surface.commit_seq + 1 };
  surface.pending_frame_cbs.clear();
  surface.last_batch = handle;
  surface.batch_count += 1;
  state.frame_queue.push(handle);

  state.live_frame_batches += 1;

  if state.live_frame_batches > state.max_frame_batches {
    state.max_frame_batches = state.live_frame_batches;
  }

  return true;
}

// Rebinds cached frame batches tagged with `from_commit` onto `to_commit` during commit merging.
fn rebind_cached_callbacks(state: State&, surface_h: Handle, from_commit: Handle, to_commit: Handle) {
  let surface = live_slot(state.surfaces, surface_h);
  guard surface;

  var handle = surface.first_batch;
  while is_set(handle) {
    let entry = live_slot(state.frame_batches, handle);
    guard entry else { break; }
    if same_handle(entry.cached_commit, from_commit) {
      entry.cached_commit = to_commit;
    }
    handle = entry.next;
  }
}

// Promotes cached frame batches belonging to `commit_h` on `surface_h` to `commit_seq` in FIFO order.
fn promote_cached_callbacks(state: State&, surface_h: Handle, commit_seq: u64, commit_h: Handle) {
  let surface = live_slot(state.surfaces, surface_h);
  guard surface;

  var handle = surface.first_batch;
  while is_set(handle) {
    let entry = live_slot(state.frame_batches, handle);
    guard entry else { break; }
    if same_handle(entry.cached_commit, commit_h) {
      entry.cached_commit = Handle {};
      entry.commit = commit_seq;
    }
    handle = entry.next;
  }
}

// Retires cached frame batches belonging to `commit_h` on `surface_h`, preserving other batches.
fn retire_cached_callbacks(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  surface_h: Handle,
  commit_h: Handle,
  notify_client: bool,
) {
  let surface = live_slot(state.surfaces, surface_h);
  guard surface;

  let client_slot = surface.client_slot;
  var retired_any = false;
  var handle = surface.first_batch;
  while is_set(handle) {
    let entry = live_slot(state.frame_batches, handle);
    guard entry else { break; }
    let next = entry.next;
    if same_handle(entry.cached_commit, commit_h) {
      if notify_client {
        retire_callback_ids(srv, tx, client_slot, entry.callbacks);
        retired_any = true;
      }
      release_frame_batch(state, handle);
    }
    handle = next;
  }

  if notify_client && retired_any {
    wire::queue_events(srv, tx, client_slot);
  }
  if state.live_frame_batches == 0 {
    state.frame_queue.clear();
  }
}
