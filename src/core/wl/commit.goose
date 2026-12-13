// Surface commit and cleanup across protocol and role state.
namespace core;

// Releases all native storage owned by one set of surface regions.
//
// **Parameters**
//
// - `regions` — Pending or current region values to release.
fn clear_surface_regions(regions: SurfaceRegions&) {
  clear_region(regions.input);
  clear_region(regions.opaque);
  clear_region(regions.damage);
}

// Releases pending and committed values before a surface slot can be reused.
//
// **Parameters**
//
// - `srv` — Wire object table and event queue.
// - `tx` — Shared transmit byte pool.
// - `state` — Owner of the surface and callback pools.
// - `handle` — Surface being destroyed or disconnected.
// - `client_slot` — Owning client slot.
// - `notify_client` — Send callback ID retirements on explicit destruction.
fn release_surface(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  handle: Handle,
  client_slot: i32,
  notify_client: bool,
) {
  guard has_slot(state.surfaces, handle);
  retire_surface_batches(srv, tx, state, handle, client_slot, notify_client);

  let surface .= state.surfaces[handle.slot];
  clear_surface_regions(surface.pending);
  clear_surface_regions(surface.current);

  release_handle_slot(state.surfaces, state.free_surfaces, state.live_surfaces, handle);
}

// Transfers changed regions and the current commit's damage without allocating.
//
// **Parameters**
//
// - `surface` — Surface whose commit has passed validation.
fn apply_surface_regions(surface: Surface&) {
  if surface.input_changed {
    move_region(surface.current.input, surface.pending.input);
    surface.current.default_input = surface.pending.default_input;
    surface.input_changed = false;
  }

  if surface.opaque_changed {
    move_region(surface.current.opaque, surface.pending.opaque);
    surface.opaque_changed = false;
  }

  // damage is a delta for this revision, even when it is empty
  move_region(surface.current.damage, surface.pending.damage);
}

// Publishes a single revision after validating size limits and admitting callbacks.
//
// **Parameters**
//
// - `srv` — Wire server owning the event queue and client table.
// - `tx` — Shared transmit byte pool.
// - `state` — Owner of surfaces and role objects.
// - `call` — Commit request targeting the surface.
fn commit_surface(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call) {
  guard has_slot(state.surfaces, call.handle);

  let slot = call.handle.slot;
  let xdg_handle = state.surfaces[slot].xdg_surface;
  let has_xdg_surface = has_slot(state.xdg_surfaces, xdg_handle);

  var toplevel_handle = Handle {};

  if has_xdg_surface {
    toplevel_handle = state.xdg_surfaces[xdg_handle.slot].toplevel;
  }

  // check the final pair together so clients can change both bounds in either order
  let has_toplevel = has_slot(state.toplevels, toplevel_handle);
  if has_toplevel {
    let toplevel .= state.toplevels[toplevel_handle.slot];
    let limits = toplevel.pending_limits;
    if (limits.maximum.width > 0 && limits.minimum.width > limits.maximum.width)
      || (limits.maximum.height > 0 && limits.minimum.height > limits.maximum.height)
    {
      wire::post_error(
        srv,
        tx,
        call.client_slot,
        toplevel.object_id,
        xdg::TOPLEVEL_ERROR_INVALID_SIZE,
        "minimum size exceeds maximum size",
      );

      return;
    }
  }

  if state.surfaces[slot].pending_frame_cbs.len > 0 {
    let _, ok = commit_frame_callbacks(srv, tx, state, call);
    guard ok;
  }

  // nothing below can fail before the complete revision is published
  if has_toplevel {
    let toplevel .= state.toplevels[toplevel_handle.slot];
    toplevel.current_limits = toplevel.pending_limits;
  }

  if has_xdg_surface {
    let xdg_surface .= state.xdg_surfaces[xdg_handle.slot];
    xdg_surface.current_geometry = xdg_surface.pending_geometry;
    xdg_surface.current_configure = xdg_surface.acked_configure;
  }

  apply_surface_regions(state.surfaces[slot]);
  state.surfaces[slot].commit_seq += 1;

  // roleless commits must not suppress the first configure after role construction
  if has_xdg_surface && !state.xdg_surfaces[xdg_handle.slot].initial_commit_done {
    if emit_role_configure(srv, tx, state, call.client_slot, xdg_handle) {
      state.xdg_surfaces[xdg_handle.slot].initial_commit_done = true;
    }
  }
}
