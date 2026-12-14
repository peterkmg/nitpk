// Surface commit and cleanup across protocol and role state.
namespace core;

import os;

import src.log.log;

// Releases all native storage owned by one set of surface regions.
//
// **Parameters**
//
// - `regions` — Pending or current region values to release.
fn clear_surface_regions(regions: SurfaceRegions&) {
  geom::clear_region(regions.input);
  geom::clear_region(regions.opaque);
  geom::clear_region(regions.damage);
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
  guard is_live(state.surfaces, handle);

  if log::enabled(log::Level.Debug) && is_set(state.surfaces[handle.slot].image) {
    var line = log::begin(log::Level.Debug, "surface");
    log::text(line, "release");
    log::kv_i64(line, "slot", handle.slot);
    log::kv_u64(line, "gen", handle.gen);
    log::finish(line);
  }

  clear_surface_content(state, handle);
  retire_surface_callbacks(srv, tx, state, handle, client_slot, notify_client);

  let surface .= state.surfaces[handle.slot];
  clear_surface_regions(surface.pending);
  clear_surface_regions(surface.current);

  release_slot(state.surfaces, state.free_surfaces, state.live_surfaces, handle);
}

// Transfers changed regions and the current commit's damage without allocating.
//
// **Parameters**
//
// - `surface` — Surface whose commit has passed validation.
fn apply_surface_regions(surface: Surface&) {
  if surface.input_changed {
    geom::move_region(surface.current.input, surface.pending.input);
    surface.current.default_input = surface.pending.default_input;
    surface.input_changed = false;
  }

  if surface.opaque_changed {
    geom::move_region(surface.current.opaque, surface.pending.opaque);
    surface.opaque_changed = false;
  }

  // damage is a delta for this revision, even when it is empty
  geom::move_region(surface.current.damage, surface.pending.damage);
}

// Drops the surface's image reference and discards any uncommitted attachment.
//
// **Parameters**
//
// - `state` — Owner of the surface and private images.
// - `handle` — Surface whose content is being discarded.
fn clear_surface_content(state: State&, handle: Handle) {
  guard is_live(state.surfaces, handle);

  let surface .= state.surfaces[handle.slot];
  let image = surface.image;

  surface.image = Handle {};
  surface.attachment = Attachment {};
  surface.offset_x = 0;
  surface.offset_y = 0;

  release_shm_image(state, image);
}

// Computes the effective xdg geometry before publication, including the first content bounds.
//
// **Parameters**
//
// - `shell` — Role state with pending geometry.
// - `image` — Candidate content dimensions.
// - `first` — Whether this commit supplies the first image since role creation or unmap.
//
// **Returns**
//
// Effective geometry, with zero extent if the requested rectangle misses the surface.
fn effective_geometry(shell: XdgSurface&, image: geom::Size, first: bool) -> geom::Rect {
  let area = shell.pending_geometry;
  if area.width == 0 {
    return geom::rect(0, 0, image.width, image.height);
  }

  if !first && !shell.geometry_changed {
    return shell.current_geometry;
  }

  let left = max(0, area.x);
  let top = max(0, area.y);
  let right = min(image.width as i64, (area.x as i64) + area.width);
  let bottom = min(image.height as i64, (area.y as i64) + area.height);
  if right <= left || bottom <= top { return geom::Rect {}; }

  return geom::rect(left, top, (right - left) as i32, (bottom - top) as i32);
}

// Validates the final limits and geometry together before any callbacks or state are published.
//
// **Parameters**
//
// - `srv` — Server receiving protocol errors.
// - `tx` — Shared transmit byte pool.
// - `state` — Owner of the surface and role pools.
// - `call` — Commit request.
// - `kind` — Content change after resolving the pending buffer generation.
//
// **Returns**
//
// Effective geometry and `true` for a valid revision.
// Empty geometry and `false` after a fatal size error.
fn validate_commit(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  kind: AttachmentKind,
) -> geom::Rect, bool {
  let surface .= state.surfaces[call.handle.slot];
  guard is_live(state.xdg_surfaces, surface.xdg_surface) else { return geom::Rect {}, true; }

  let shell .= state.xdg_surfaces[surface.xdg_surface.slot];

  if is_live(state.toplevels, shell.toplevel) {
    let top .= state.toplevels[shell.toplevel.slot];
    let limits = top.pending_limits;

    if (limits.maximum.width > 0 && limits.minimum.width > limits.maximum.width)
      || (limits.maximum.height > 0 && limits.minimum.height > limits.maximum.height)
    {
      wire::post_error(
        srv,
        tx,
        call.client_slot,
        top.object_id,
        xdg::TOPLEVEL_ERROR_INVALID_SIZE,
        "minimum size exceeds maximum size",
      );

      return geom::Rect {}, false;
    }
  }

  // reject invalid geometry before allocating or reading a potentially slow backing
  var size = geom::Size {};
  if kind == AttachmentKind.Replace {
    let buffer .= state.shm_buffers[surface.attachment.buffer.slot];

    size.width = buffer.width;
    size.height = buffer.height;
  } else if kind == AttachmentKind.Unchanged && is_live(state.shm_images, surface.image) {
    let image .= state.shm_images[surface.image.slot];

    size.width = image.width;
    size.height = image.height;
  } else {
    return shell.pending_geometry, true;
  }

  let geometry = effective_geometry(shell, size, !is_set(surface.image));
  guard geometry.width > 0 && geometry.height > 0 else {
    wire::post_error(
      srv,
      tx,
      call.client_slot,
      shell.object_id,
      xdg::SURFACE_ERROR_INVALID_SIZE,
      "window geometry outside surface",
    );

    return geom::Rect {}, false;
  }

  return geometry, true;
}

// Applies the validated role state or restarts the configure handshake on unmap.
//
// **Parameters**
//
// - `srv` — Wire server owning the event queue.
// - `tx` — Shared transmit byte pool.
// - `state` — Surface and role pools.
// - `call` — Commit request.
// - `geometry` — Validated effective window geometry.
// - `unmap` — Whether this commit detached mapped content.
fn commit_role(
  srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, geometry: geom::Rect, unmap: bool,
) {
  let xdg_handle = state.surfaces[call.handle.slot].xdg_surface;
  guard is_live(state.xdg_surfaces, xdg_handle);

  let shell .= state.xdg_surfaces[xdg_handle.slot];
  if is_live(state.toplevels, shell.toplevel) {
    if unmap {
      unmap_toplevel(state, shell.toplevel);
      return;
    }

    let top .= state.toplevels[shell.toplevel.slot];
    top.current_limits = top.pending_limits;
  }

  shell.current_geometry = geometry;
  shell.geometry_changed = false;
  shell.current_configure = shell.acked_configure;

  if !shell.initial_commit_done && emit_role_configure(srv, tx, state, call.client_slot, xdg_handle) {
    shell.initial_commit_done = true;
  }
}

// Publishes a complete revision and releases the client source after the last read.
//
// **Parameters**
//
// - `srv` — Wire server owning the event queue and client table.
// - `tx` — Shared transmit byte pool.
// - `state` — Owner of surfaces and role objects.
// - `call` — Commit request targeting the surface.
fn commit_surface(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call) {
  guard is_live(state.surfaces, call.handle);
  let slot = call.handle.slot;
  let attachment = state.surfaces[slot].attachment;
  let prev = state.surfaces[slot].image;

  // a destroyed pending source is ignored, even if its wire ID and slot have been reused
  var kind = attachment.kind;
  if kind == AttachmentKind.Replace && !is_live(state.shm_buffers, attachment.buffer) {
    kind = AttachmentKind.Unchanged;
  }

  let geometry, valid = validate_commit(srv, tx, state, call, kind);
  guard valid;

  let replace = kind == AttachmentKind.Replace;
  var image = if kind == AttachmentKind.Detach { Handle {} } else { prev };
  if replace {
    let next_image, status = copy_shm_buffer(state, attachment.buffer, srv.clients[call.client_slot].gen);

    guard status == ShmCopyStatus.Ok else {
      post_shm_copy_error(srv, tx, state, attachment.buffer, status);
      return;
    }

    image = next_image;
  }

  guard commit_frame_callbacks(srv, tx, state, call) else {
    if replace {
      release_shm_image(state, image);
    }

    return;
  }

  // no fallible operation remains before publication
  let surface .= state.surfaces[slot];
  surface.attachment = Attachment {};
  surface.offset_x = if replace { attachment.x } else { 0 };
  surface.offset_y = if replace { attachment.y } else { 0 };
  surface.image = image;

  apply_surface_regions(surface);

  surface.commit_seq += 1;

  if kind != AttachmentKind.Unchanged {
    release_shm_image(state, prev);
  }

  commit_role(srv, tx, state, call, geometry, kind == AttachmentKind.Detach && is_set(prev));

  if replace {
    send_shm_buffer_release(srv, tx, state, attachment.buffer);

    if log::enabled(log::Level.Debug) {
      var line = log::begin(log::Level.Debug, "surface");
      log::text(line, "commit");
      log::kv_i64(line, "slot", slot);
      log::kv_u64(line, "gen", call.handle.gen);
      log::kv_u64(line, "commit", surface.commit_seq);
      log::kv_i64(line, "at_ns", clock_ns());
      log::kv_i64(line, "copied", state.shm_images[image.slot].byte_len);
      log::finish(line);
    }
  }
}
