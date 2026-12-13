// Owned committed wl_surface.frame callback batches, visibility holding, and authority-checked delivery.
namespace core;

// Updates repaint visibility for a live surface so invisible surfaces hold committed frame batches.
//
// **Parameters**
//
// - `state` — Core state owning the surface pool.
// - `surface` — Generation-checked surface handle.
// - `visible` — `true` when the surface is eligible for repaint opportunities, `false` when hidden.
//
// **Returns**
//
// `true` if the surface handle was live and updated, `false` otherwise.
fn set_surface_visible(state: State&, surface: Handle, visible: bool) -> bool {
  // if surface handle is stale, report failure
  guard has_slot(state.surfaces, surface) else { return false; }

  state.surfaces[surface.slot].visible = visible;
  return true;
}

// Reports whether a live surface is currently eligible to receive repaint frame callbacks.
//
// **Parameters**
//
// - `state` — Core state owning the surface pool.
// - `surface` — Generation-checked surface handle.
//
// **Returns**
//
// `true` if the surface is live and visible, `false` otherwise.
fn is_surface_visible(state: State&, surface: Handle) -> bool {
  has_slot(state.surfaces, surface) && state.surfaces[surface.slot].visible
}

// Unlinks one live batch from its surface in constant time, including out-of-order cancellation.
//
// **Parameters**
//
// - `state` — Core state owning the surface and its batch list.
// - `batch` — Live batch linked into a live surface.
fn unlink_surface_batch(state: State&, batch: Handle) {
  let surface = state.frame_batches[batch.slot].surface;
  let prev = state.frame_batches[batch.slot].prev;
  let next = state.frame_batches[batch.slot].next;

  if is_valid(prev) {
    state.frame_batches[prev.slot].next = next;
  } else {
    state.surfaces[surface.slot].first_batch = next;
  }

  if is_valid(next) {
    state.frame_batches[next.slot].prev = prev;
  } else {
    state.surfaces[surface.slot].last_batch = prev;
  }

  state.surfaces[surface.slot].batch_count -= 1;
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
    if has_slot(state.frame_batches, handle) {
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
fn release_frame_batch_slot(state: State&, batch: Handle) {
  // if batch handle is stale, ignore release
  guard has_slot(state.frame_batches, batch);

  if state.frame_batches[batch.slot].callbacks.len > 0
    && has_slot(state.surfaces, state.frame_batches[batch.slot].surface) {
      unlink_surface_batch(state, batch);
  }

  state.frame_batches[batch.slot].callbacks.clear();
  release_handle_slot(state.frame_batches, state.free_frame_batches, state.live_frame_batches, batch);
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

// Retires uncommitted and non-detached committed frame callbacks owned by a surface.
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
fn retire_surface_batches(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  surface: Handle,
  client_slot: i32,
  notify_client: bool,
) {
  // if surface handle is stale, nothing to retire
  guard has_slot(state.surfaces, surface);

  // detached submissions retain their own slots, but lose all callback authority
  var handle = state.surfaces[surface.slot].first_batch;
  while has_slot(state.frame_batches, handle) {
    if notify_client {
      retire_callback_ids(srv, tx, client_slot, state.frame_batches[handle.slot].callbacks);
    }

    if state.frame_batches[handle.slot].detached {
      unlink_surface_batch(state, handle);
      state.frame_batches[handle.slot].callbacks.clear();
    } else {
      release_frame_batch_slot(state, handle);
    }

    handle = state.frame_batches[handle.slot].next;
  }

  if notify_client {
    retire_callback_ids(srv, tx, client_slot, state.surfaces[surface.slot].pending_frame_cbs);
    wire::queue_events(srv, tx, client_slot);
  }

  state.surfaces[surface.slot].pending_frame_cbs.clear();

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
fn reset_frame_batch_slot(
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
// Handle of the newly committed batch and `true` if callbacks were committed.
// `(Handle {}, false)` if there were no pending callbacks or a limit error was posted.
fn commit_frame_callbacks(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call) -> Handle, bool {
  // if surface handle is stale or no pending callbacks exist, nothing to commit
  guard has_slot(state.surfaces, call.handle) && state.surfaces[call.handle.slot].pending_frame_cbs.len > 0 else {
    return Handle {}, false;
  }

  // enforce bounded per-surface and global committed batch limits
  guard state.surfaces[call.handle.slot].batch_count < MAX_SURFACE_FRAME_BATCHES
    && state.live_frame_batches < MAX_FRAME_BATCHES else {
      post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "too many committed frame callbacks");
      return Handle {}, false;
  }

  if state.frame_queue.len >= MAX_FRAME_BATCHES || state.frame_queue.len > 2 * state.live_frame_batches {
    compact_frame_queue(state);
  }

  let handle = peek_next_handle(state.frame_batches, state.free_frame_batches);
  if state.free_frame_batches.len > 0 {
    let _ = state.free_frame_batches.pop();
  } else {
    state.frame_batches.push(CommittedFrameBatch {});
  }

  let client = make_handle(call.client_slot, srv.clients[call.client_slot].gen);
  let surface .= state.surfaces[call.handle.slot];

  if is_valid(surface.last_batch) {
    state.frame_batches[surface.last_batch.slot].next = handle;
  } else {
    surface.first_batch = handle;
  }

  reset_frame_batch_slot(
    state.frame_batches[handle.slot],
    handle.gen,
    client,
    call.handle,
    surface.last_batch,
    surface.pending_frame_cbs,
  );

  surface.pending_frame_cbs.clear();
  surface.last_batch = handle;
  surface.batch_count += 1;
  state.frame_queue.push(handle);

  state.live_frame_batches += 1;

  if state.live_frame_batches > state.max_frame_batches {
    state.max_frame_batches = state.live_frame_batches;
  }

  return handle, true;
}

// Returns the most recently committed non-detached frame batch handle for a live surface.
//
// **Parameters**
//
// - `state` — Core state owning surfaces.
// - `surface` — Generation-checked surface handle.
//
// **Returns**
//
// Latest committed batch handle and `true`, or `(Handle {}, false)` if none is queued.
fn latest_committed_batch(state: State&, surface: Handle) -> Handle, bool {
  guard has_slot(state.surfaces, surface) else { return Handle {}, false; }

  var handle = state.surfaces[surface.slot].last_batch;
  while has_slot(state.frame_batches, handle) {
    let batch .= state.frame_batches[handle.slot];
    if !batch.detached && !batch.ready { return handle, true; }
    handle = batch.prev;
  }

  return Handle {}, false;
}

// Transfers ownership of a committed batch from the surface repaint queue to an independent completion.
//
// **Parameters**
//
// - `state` — Core state owning surfaces and committed frame batches.
// - `batch` — Committed batch handle to detach.
//
// **Returns**
//
// `true` if the batch was detached.
// `false` if stale, already detached or awaiting ordered delivery.
fn detach_frame_batch(state: State&, batch: Handle) -> bool {
  guard has_slot(state.frame_batches, batch) else { return false; }

  let entry .= state.frame_batches[batch.slot];
  guard !entry.detached && !entry.ready else { return false; }

  // keep its place in commit order while the scheduler owns the submission
  entry.detached = true;
  return true;
}

// Delivers `wl_callback.done` and `wl_display.delete_id` once for an owned committed batch
// if its connection and surface are still authorized, staging the entire batch in one flush,
// and holds early completions until prior callbacks have fired and the surface is visible.
//
// **Parameters**
//
// - `srv` — Server owning client slots and wire objects.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning surfaces and committed frame batches.
// - `batch` — Generation-checked handle of the committed batch to complete.
// - `time_ms` — Monotonic millisecond timestamp written to `wl_callback.done`.
//
// **Returns**
//
// `FrameDelivery.Delivered` when callbacks were emitted to the live target.
// `FrameDelivery.Held` if visibility or an earlier commit prevents delivery.
// `FrameDelivery.Stale` if authority was lost or the transmit queue overflowed.
// `FrameDelivery.AlreadyRetired` when the batch handle was already retired.
fn complete_frame_batch(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  batch: Handle,
  time_ms: u32,
) -> FrameDelivery {
  // if batch was already retired, do nothing
  guard has_slot(state.frame_batches, batch) else { return FrameDelivery.AlreadyRetired; }

  let client = state.frame_batches[batch.slot].client;
  let surface = state.frame_batches[batch.slot].surface;
  let slot = client.slot;
  let authorized = has_slot(srv.clients, client)
    && !srv.clients[slot].closing
    && !srv.clients[slot].peer_hup
    && has_slot(state.surfaces, surface)
    && state.surfaces[surface.slot].client_slot == slot
    && state.frame_batches[batch.slot].callbacks.len > 0;

  if !authorized {
    release_frame_batch_slot(state, batch);
    return FrameDelivery.Stale;
  }

  if !state.surfaces[surface.slot].visible || is_valid(state.frame_batches[batch.slot].prev) {
    state.frame_batches[batch.slot].detached = false;
    state.frame_batches[batch.slot].ready = true;
    return FrameDelivery.Held;
  }

  for cb_id in state.frame_batches[batch.slot].callbacks {
    wl::send_callback_done(srv.out_buf, cb_id, time_ms);
    wire::destroy_object(srv, tx, slot, cb_id, false);
    if cb_id <= wire::MAX_CLIENT_ID {
      wl::send_display_delete_id(srv.out_buf, wire::DISPLAY_ID, cb_id);
    }
  }

  wire::queue_events(srv, tx, slot);
  release_frame_batch_slot(state, batch);

  if srv.clients[slot].closing { return FrameDelivery.Stale; }

  return FrameDelivery.Delivered;
}

// Checks whether a half-closed client still has committed callbacks awaiting delivery.
//
// **Parameters**
//
// - `state` — Core state owning outstanding frame batches.
// - `client` — Generation-checked connection whose write side remains open.
//
// **Returns**
//
// `true` while a live surface on the connection still owns committed callbacks.
fn has_client_frame_work(state: State&, client: Handle) -> bool {
  guard state.live_frame_batches > 0 else { return false; }

  for handle in state.frame_queue {
    if !has_slot(state.frame_batches, handle) { continue; }

    let batch .= state.frame_batches[handle.slot];
    if same_handle(batch.client, client) && batch.callbacks.len > 0 { return true; }
  }

  return false;
}

// Reports whether any non-detached committed frame batch belongs to a live, visible, non-closing surface.
//
// **Parameters**
//
// - `srv` — Wire server owning client slots.
// - `state` — Core state owning surfaces and the committed frame queue.
//
// **Returns**
//
// `true` if at least one committed batch is eligible for the next repaint opportunity, `false` otherwise.
fn has_eligible_frame_work(srv: wire::Server&, state: State&) -> bool {
  // short-circuit in O(1) when no committed frame batches exist
  guard state.live_frame_batches > 0 else { return false; }

  for i in state.frame_queue.len {
    let handle = state.frame_queue[i];
    if !has_slot(state.frame_batches, handle) || state.frame_batches[handle.slot].detached {
      continue;
    }

    let client = state.frame_batches[handle.slot].client;
    let surface = state.frame_batches[handle.slot].surface;

    if is_valid(state.frame_batches[handle.slot].prev) || !has_slot(srv.clients, client)
      || srv.clients[client.slot].closing || srv.clients[client.slot].peer_hup {
        continue;
    }

    if has_slot(state.surfaces, surface) && state.surfaces[surface.slot].visible
      && state.surfaces[surface.slot].client_slot == client.slot {
        return true;
    }
  }

  return false;
}

// Delivers all eligible committed frame batches in FIFO order for one repaint opportunity while
// keeping hidden surfaces' batches queued in order and compacting retired entries in place.
//
// **Parameters**
//
// - `srv` — Wire server owning client slots and wire objects.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning surfaces and the committed frame queue.
// - `time_ms` — Monotonic millisecond timestamp for this repaint opportunity.
//
// **Returns**
//
// Number of committed frame batches delivered during this repaint opportunity.
fn deliver_visible_frame_batches(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, time_ms: u32) -> i64 {
  var delivered: i64 = 0;
  var write_idx: i64 = 0;

  for i in state.frame_queue.len {
    let handle = state.frame_queue[i];
    if !has_slot(state.frame_batches, handle) { continue; }

    // a detached or earlier unretired batch blocks this surface only
    let surface = state.frame_batches[handle.slot].surface;
    if !state.frame_batches[handle.slot].detached && !is_valid(state.frame_batches[handle.slot].prev)
      && is_surface_visible(state, surface) {
        match complete_frame_batch(srv, tx, state, handle, time_ms) {
          Delivered => {
            delivered += 1;
            continue;
          },
          Held => {},
          Stale,
          AlreadyRetired => { continue; },
        }
    }

    if write_idx != i {
      state.frame_queue[write_idx] = handle;
    }

    write_idx += 1;
  }

  state.frame_queue.resize(write_idx, Handle {});

  return delivered;
}
