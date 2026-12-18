// Repaint eligibility, batch detachment, and authority-checked frame callback delivery.
namespace core;

// Optional output restriction for mapped surfaces. Role-free probes remain independent.
struct Repaint {
  restricted: bool = false,
}

// Checks visibility and output capacity for this surface revision.
//
// **Parameters**
//
// - `state` — Surface and image pools.
// - `surface` — Batch owner.
// - `commit` is the sequence that queued the callbacks.
// - `repaint` determines whether output retirement is required.
//
// **Returns**
//
// `true` for an eligible surface.
// `false` for stale, hidden or pending content.
fn can_repaint(state: State&, surface: Handle, commit: u64, repaint: Repaint) -> bool {
  if !is_surface_visible(state, surface) { return false; }

  let current = live_slot(state.surfaces, surface);
  guard current else { return false; }

  return !repaint.restricted || current.role == SurfaceRole.None || current.role == SurfaceRole.Cursor
    || current.role == SurfaceRole.DragIcon || (commit > 0 && commit <= current.painted);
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
  let target = live_slot(state.surfaces, surface);
  guard target else { return Handle {}, false; }

  var handle = target.last_batch;
  loop {
    let batch = live_slot(state.frame_batches, handle);
    if !batch { break; }

    if !batch.detached && !batch.ready && !is_set(batch.cached_commit) { return handle, true; }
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
  let entry = live_slot(state.frame_batches, batch);
  guard entry else { return false; }

  guard !entry.detached && !entry.ready && !is_set(entry.cached_commit) else { return false; }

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
  let entry = live_slot(state.frame_batches, batch);
  guard entry else { return FrameDelivery.AlreadyRetired; }

  let client_handle = entry.client;
  let surface_handle = entry.surface;
  let slot = client_handle.slot;
  let client = wire::live_client(srv, slot, client_handle.gen);
  let surface = live_slot(state.surfaces, surface_handle);
  let authorized = client != null
    && !client.closing
    && !client.peer_hup
    && surface != null
    && surface.client_slot == slot
    && entry.callbacks.len > 0;

  // retire the batch slot without emitting callbacks once connection or surface authority is lost
  guard authorized else {
    release_frame_batch(state, batch);
    return FrameDelivery.Stale;
  }

  let has_prev = is_set(entry.prev);
  if is_set(entry.cached_commit) || !is_surface_visible(state, surface_handle) || has_prev {
    let held = live_slot(state.frame_batches, batch);
    if held {
      held.detached = false;
      held.ready = true;
    }

    log::trace("core", "held frame batch") {
      it.int("client", slot).int("surface", surface_handle.slot);
    };

    return FrameDelivery.Held;
  }

  for cb_id in entry.callbacks {
    wl::send_callback_done(srv.out_buf, cb_id, time_ms);
    wire::destroy_object(srv, tx, slot, cb_id, false);
    if cb_id <= wire::MAX_CLIENT_ID {
      wl::send_display_delete_id(srv.out_buf, wire::DISPLAY_ID, cb_id);
    }
  }

  wire::queue_events(srv, tx, slot);
  release_frame_batch(state, batch);

  let after_client = wire::live_client(srv, slot, client_handle.gen);
  if !after_client || after_client.closing { return FrameDelivery.Stale; }

  log::trace("core", "delivered frame batch") {
    it.int("client", slot).int("surface", surface_handle.slot).uint("time_ms", time_ms);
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
  if state.live_frame_batches == 0 { return false; }

  for handle in state.frame_queue {
    let batch = live_slot(state.frame_batches, handle);
    if !batch { continue; }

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
  if state.live_frame_batches == 0 { return false; }

  for i in state.frame_queue.len {
    let handle = state.frame_queue[i];
    let batch = live_slot(state.frame_batches, handle);
    if !batch || batch.detached || is_set(batch.cached_commit) || is_set(batch.prev) { continue; }

    let client_handle = batch.client;
    let surface_handle = batch.surface;
    let client = wire::live_client(srv, client_handle.slot, client_handle.gen);
    if !client || client.closing || client.peer_hup { continue; }

    let surface = live_slot(state.surfaces, surface_handle);
    if !surface || surface.client_slot != client_handle.slot { continue; }
    if can_repaint(state, surface_handle, batch.commit, repaint) {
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
    let batch = live_slot(state.frame_batches, handle);
    if !batch { continue; }

    // a detached or earlier unretired batch blocks this surface only
    let surface = batch.surface;
    let eligible = !batch.detached && !is_set(batch.cached_commit) && !is_set(batch.prev);

    if eligible && can_repaint(state, surface, batch.commit, repaint) {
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
