// Repaint eligibility, batch detachment, and authority-checked frame callback delivery.
namespace wayland;

// Optional output restriction for mapped surfaces. Role-free probes remain independent.
struct Repaint {
  restricted: bool = false,
}

// Checks visibility and output capacity for an already-resolved live surface.
inline fn surface_can_repaint(
  state: State&,
  handle: ds::Handle,
  surf: const Surface&,
  commit: u64,
  repaint: Repaint,
) -> bool {
  if !state.is_surface_visible(handle, surf) { return false; }

  return !repaint.restricted
    || surf.role == SurfaceRole.None
    || surf.role == SurfaceRole.Cursor
    || surf.role == SurfaceRole.DragIcon
    || (commit > 0 && commit <= surf.painted);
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
fn latest_frame_batch(state: State&, surface: ds::Handle) -> ds::Handle, bool {
  let target = state.surfaces.live_slot(surface);
  guard target else { return ds::Handle {}, false; }

  var handle = target.batches.last;
  loop {
    let batch = state.frame_batches.live_slot(handle);
    if !batch { break; }

    if !batch.detached && !batch.ready && !batch.cached_commit.is_set() { return handle, true; }

    handle = batch.link.prev;
  }

  return ds::Handle {}, false;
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
fn detach_frame_batch(state: State&, batch: ds::Handle) -> bool {
  let entry = state.frame_batches.live_slot(batch);
  guard entry else { return false; }

  guard !entry.detached && !entry.ready && !entry.cached_commit.is_set() else { return false; }

  // keep its place in commit order while the scheduler owns the submission
  entry.detached = true;
  return true;
}

// Both scheduled completions and repaint delivery must still own a live callback target.
fn owns_frame_batch(srv: server::Server&, entry: const CommittedFrameBatch&, surface: const Surface&) -> bool {
  let client = srv.live_client(entry.client.slot, entry.client.gen);
  return client
    && !client.closing
    && !client.peer_hup
    && surface.client_slot == entry.client.slot
    && entry.callbacks.len > 0;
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
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  batch: ds::Handle,
  time_ms: u32,
) -> FrameDelivery {
  let entry = state.frame_batches.live_slot(batch);
  guard entry else { return FrameDelivery.AlreadyRetired; }
  return srv.complete_live_batch(tx, state, batch, entry, time_ms);
}

// Check ownership and ordering after resolving the generation once for this delivery.
fn complete_live_batch(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  batch: ds::Handle,
  entry: CommittedFrameBatch&,
  time_ms: u32,
) -> FrameDelivery {

  let surface_handle = entry.surface;
  let surface = state.surfaces.live_slot(surface_handle);
  guard surface && srv.owns_frame_batch(entry, surface) else {
    state.release_live_batch(batch, entry);
    return FrameDelivery.Stale;
  }

  if entry.cached_commit.is_set() || entry.link.prev.is_set() || !state.is_surface_visible(surface_handle, surface) {
    entry.detached = false;
    entry.ready = true;

    log::trace("wayland", "held frame batch") {
      it.int("client", entry.client.slot)
        .int("surface", surface_handle.slot);
    };

    return FrameDelivery.Held;
  }

  return srv.emit_frame_batch(tx, state, batch, entry, time_ms);
}

// Emit and retire an eligible batch. Queueing may close the client, so recheck after release.
fn emit_frame_batch(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  batch: ds::Handle,
  entry: CommittedFrameBatch&,
  time_ms: u32,
) -> FrameDelivery {
  let client_handle = entry.client;
  let surface_handle = entry.surface;
  let slot = client_handle.slot;

  for cb_id in entry.callbacks {
    wl::send_callback_done(srv.out_buf, cb_id, time_ms);
    srv.retire_callback_id(tx, slot, cb_id);
  }

  srv.queue_events(tx, slot);
  state.release_live_batch(batch, entry);

  let after_client = srv.live_client(slot, client_handle.gen);
  if !after_client || after_client.closing { return FrameDelivery.Stale; }

  log::trace("wayland", "delivered frame batch") {
    it.int("client", slot)
      .int("surface", surface_handle.slot)
      .uint("time_ms", time_ms);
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
fn has_client_batches(state: State&, client: ds::Handle) -> bool {
  if state.frame_batches.live == 0 { return false; }

  for handle in state.frame_queue {
    let batch = state.frame_batches.live_slot(handle);
    if !batch { continue; }

    if batch.client.same_handle(client) && batch.callbacks.len > 0 { return true; }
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
fn has_repaint_batches(srv: server::Server&, state: State&, repaint: Repaint = Repaint {}) -> bool {
  // short-circuit in O(1) when no committed frame batches exist
  if state.frame_batches.live == 0 { return false; }

  for i in state.frame_queue.len {
    let handle = state.frame_queue[i];
    let batch = state.frame_batches.live_slot(handle);
    if !batch || batch.detached || batch.cached_commit.is_set() || batch.link.prev.is_set() { continue; }

    let client_handle = batch.client;
    let surface_handle = batch.surface;
    let client = srv.live_client(client_handle.slot, client_handle.gen);
    if !client || client.closing || client.peer_hup { continue; }

    let surface = state.surfaces.live_slot(surface_handle);
    if !surface || surface.client_slot != client_handle.slot { continue; }

    if state.surface_can_repaint(surface_handle, surface, batch.commit, repaint) { return true; }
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
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  time_ms: u32,
  repaint: Repaint = Repaint {},
) -> i64 {
  var delivered: i64 = 0;
  var write_idx: i64 = 0;

  for i in state.frame_queue.len {
    let handle = state.frame_queue[i];
    let batch = state.frame_batches.live_slot(handle);
    if !batch { continue; }

    if !batch.detached && !batch.cached_commit.is_set() && !batch.link.prev.is_set() {
      let surface = state.surfaces.live_slot(batch.surface);
      if surface && state.surface_can_repaint(batch.surface, surface, batch.commit, repaint) {
        if !srv.owns_frame_batch(batch, surface) {
          state.release_live_batch(handle, batch);
        } else if srv.emit_frame_batch(tx, state, handle, batch, time_ms) == FrameDelivery.Delivered {
          delivered += 1;
        }
        continue;
      }
    }

    if write_idx != i {
      state.frame_queue[write_idx] = handle;
    }

    write_idx += 1;
  }

  state.frame_queue.resize(write_idx, ds::Handle {});

  return delivered;
}
