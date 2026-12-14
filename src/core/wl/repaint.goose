// Repaint eligibility, batch detachment, and authority-checked frame callback delivery.
namespace core;

// Optional output restriction for mapped surfaces. Role-free probes remain independent.
struct Repaint {
  restricted: bool = false,
  surface: Handle = Handle {},
  commit: u64 = 0,
}

// Checks visibility and output capacity for this surface revision.
//
// **Parameters**
//
// - `state` — Surface and image pools.
// - `surface` — Batch owner.
// - `repaint` — Latest revision accepted by the selected output.
//
// **Returns**
//
// `true` for an eligible surface.
// `false` for stale, hidden or pending content.
fn can_repaint(state: State&, surface: Handle, repaint: Repaint) -> bool {
  guard is_surface_visible(state, surface) else { return false; }

  let current .= state.surfaces[surface.slot];
  return !repaint.restricted || current.role == SurfaceRole.None
    || (same_handle(surface, repaint.surface) && current.commit_seq == repaint.commit);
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
fn latest_frame_batch(state: State&, surface: Handle) -> Handle, bool {
  guard is_live(state.surfaces, surface) else { return Handle {}, false; }

  var handle = state.surfaces[surface.slot].last_batch;
  while is_live(state.frame_batches, handle) {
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
  guard is_live(state.frame_batches, batch) else { return false; }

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
  guard is_live(state.frame_batches, batch) else { return FrameDelivery.AlreadyRetired; }

  let client = state.frame_batches[batch.slot].client;
  let surface = state.frame_batches[batch.slot].surface;
  let slot = client.slot;
  let authorized = is_live(srv.clients, client)
    && !srv.clients[slot].closing
    && !srv.clients[slot].peer_hup
    && is_live(state.surfaces, surface)
    && state.surfaces[surface.slot].client_slot == slot
    && state.frame_batches[batch.slot].callbacks.len > 0;

  if !authorized {
    release_frame_batch(state, batch);
    return FrameDelivery.Stale;
  }

  if !is_surface_visible(state, surface) || is_set(state.frame_batches[batch.slot].prev) {
    state.frame_batches[batch.slot].detached = false;
    state.frame_batches[batch.slot].ready = true;
    log::trace("core", "held frame batch") {
      it.int("client", slot).int("surface", surface.slot);
    };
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
  release_frame_batch(state, batch);

  if srv.clients[slot].closing { return FrameDelivery.Stale; }

  log::trace("core", "delivered frame batch") {
    it.int("client", slot).int("surface", surface.slot).uint("time_ms", time_ms);
  };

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
fn has_client_batches(state: State&, client: Handle) -> bool {
  guard state.live_frame_batches > 0 else { return false; }

  for handle in state.frame_queue {
    if !is_live(state.frame_batches, handle) { continue; }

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
// - `repaint` — Optional output restriction.
//
// **Returns**
//
// `true` if at least one committed batch is eligible for the next repaint opportunity, `false` otherwise.
fn has_repaint_batches(srv: wire::Server&, state: State&, repaint: Repaint = Repaint {}) -> bool {
  // short-circuit in O(1) when no committed frame batches exist
  guard state.live_frame_batches > 0 else { return false; }

  for i in state.frame_queue.len {
    let handle = state.frame_queue[i];
    if !is_live(state.frame_batches, handle) || state.frame_batches[handle.slot].detached {
      continue;
    }

    let client = state.frame_batches[handle.slot].client;
    let surface = state.frame_batches[handle.slot].surface;

    if is_set(state.frame_batches[handle.slot].prev) || !is_live(srv.clients, client)
      || srv.clients[client.slot].closing || srv.clients[client.slot].peer_hup {
        continue;
    }

    if can_repaint(state, surface, repaint) && state.surfaces[surface.slot].client_slot == client.slot {
      return true;
    }
  }

  return false;
}

// Delivers all eligible committed frame batches in FIFO order for one repaint opportunity while
// keeping hidden or restricted surfaces' batches queued in order and compacting retired entries in place.
//
// **Parameters**
//
// - `srv` — Wire server owning client slots and wire objects.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning surfaces and the committed frame queue.
// - `time_ms` — Monotonic millisecond timestamp for this repaint opportunity.
// - `repaint` — Optional output restriction.
//
// **Returns**
//
// Number of committed frame batches delivered during this repaint opportunity.
fn deliver_repaint_batches(
  srv: wire::Server&, tx: slice_pool<u8>&, state: State&, time_ms: u32, repaint: Repaint = Repaint {},
) -> i64 {
  var delivered: i64 = 0;
  var write_idx: i64 = 0;

  for i in state.frame_queue.len {
    let handle = state.frame_queue[i];
    if !is_live(state.frame_batches, handle) { continue; }

    // a detached or earlier unretired batch blocks this surface only
    let surface = state.frame_batches[handle.slot].surface;
    if !state.frame_batches[handle.slot].detached && !is_set(state.frame_batches[handle.slot].prev)
      && can_repaint(state, surface, repaint) {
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
