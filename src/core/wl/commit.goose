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
  let initial = live_slot(state.surfaces, handle);
  guard initial;

  let had_image = is_set(initial.image);
  if log::enabled(log::Level.Debug) && had_image {
    log::debug("surface", "release") {
      it.int("slot", handle.slot).uint("gen", handle.gen);
    };
  }

  clear_surface_content(state, handle);
  retire_surface_callbacks(srv, tx, state, handle, client_slot, notify_client);

  let surface = live_slot(state.surfaces, handle);
  guard surface;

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
  let surface = live_slot(state.surfaces, handle);
  guard surface;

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
  // stale or roleless surfaces have no xdg limits or geometry to violate
  let surface = live_slot(state.surfaces, call.handle);
  guard surface else { return geom::Rect {}, true; }

  let shell = live_slot(state.xdg_surfaces, surface.xdg_surface);
  if !shell { return geom::Rect {}, true; }

  let top = live_slot(state.toplevels, shell.toplevel);
  if top {
    let limits = top.pending_limits;
    let valid_limits = (limits.maximum.width == 0 || limits.minimum.width <= limits.maximum.width)
      && (limits.maximum.height == 0 || limits.minimum.height <= limits.maximum.height);

    guard valid_limits else {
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
    let buffer = live_slot(state.shm_buffers, surface.attachment.buffer);
    guard buffer else { return shell.pending_geometry, true; }

    size.width = buffer.width;
    size.height = buffer.height;
  } else if kind == AttachmentKind.Unchanged {
    // initial empty commits have no committed image yet, so skip geometry clipping
    let image = live_slot(state.shm_images, surface.image);
    if !image { return shell.pending_geometry, true; }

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
  let surface = live_slot(state.surfaces, call.handle);
  guard surface;

  let xdg_handle = surface.xdg_surface;
  let shell = live_slot(state.xdg_surfaces, xdg_handle);
  guard shell;

  let toplevel_handle = shell.toplevel;
  let top = live_slot(state.toplevels, toplevel_handle);
  if top {
    if unmap {
      unmap_toplevel(state, toplevel_handle);
      return;
    }

    top.current_limits = top.pending_limits;
  }

  shell.current_geometry = geometry;
  shell.geometry_changed = false;
  shell.current_configure = shell.acked_configure;

  let needs_initial = !shell.initial_commit_done;
  if needs_initial && emit_role_configure(srv, tx, state, call.client_slot, xdg_handle) {
    let updated = live_slot(state.xdg_surfaces, xdg_handle);
    if updated { updated.initial_commit_done = true; }
  }
}

// Stores per-commit arrival, copy, and release stage timings on a live surface when tracing is active.
//
// **Parameters**
//
// - `state` — Core state owning surfaces and last SHM copy stage durations.
// - `handle` — Committed surface handle.
// - `arrival_ns` — Monotonic socket-arrival timestamp.
// - `release_ns` — Monotonic timestamp after buffer release enqueue.
// - `copied_bytes` — Copied pixel byte count (`0` for non-replacement commits).
fn record_commit_trace(state: State&, handle: Handle, arrival_ns: i64, release_ns: i64, copied_bytes: i64) {
  let traced = live_slot(state.surfaces, handle);
  guard traced;

  traced.trace = CommitTrace {
    arrival_ns: arrival_ns,
    fstat_ns: if copied_bytes > 0 { state.shm.last_fstat_ns } else { 0 },
    alloc_ns: if copied_bytes > 0 { state.shm.last_alloc_ns } else { 0 },
    pread_ns: if copied_bytes > 0 { state.shm.last_pread_ns } else { 0 },
    release_ns: release_ns,
    copied_bytes: copied_bytes,
  };
  traced.unlatched_commits += 1;
}

// Releases the committed source buffer, records optional commit trace timings, and logs debug info.
//
// **Parameters**
//
// - `srv` — Wire server owning client slots and event queue.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning surfaces and SHM images.
// - `call` — Commit request targeting the surface.
// - `buffer` — Replaced `ShmBuffer` handle to release on the wire.
// - `arrival_ns` — Monotonic socket-arrival timestamp (`0` when tracing is off).
fn finish_commit_release(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  buffer: Handle,
  arrival_ns: i64,
) {
  let tracing = log::frame_trace_enabled();
  send_shm_buffer_release(srv, tx, state, buffer);
  let release_ns = if tracing { clock_ns() } else { 0 };

  let surface = live_slot(state.surfaces, call.handle);
  guard surface;

  let copied_img = live_slot(state.shm_images, surface.image);
  guard copied_img;

  if tracing {
    record_commit_trace(state, call.handle, arrival_ns, release_ns, copied_img.byte_len);
    let repaired = copied_img.repaired_bytes;
    surface.trace.read_bytes = if repaired > 0 { repaired } else { copied_img.byte_len };
  }
  log::debug("surface", "commit") {
    it.int("slot", call.handle.slot)
    .uint("gen", call.handle.gen)
    .uint("commit", surface.commit_seq)
    .int("at_ns", if release_ns != 0 { release_ns } else { clock_ns() })
    .int("copied", copied_img.byte_len);
  };
}

// Acquires a private pixel image for a replacement commit, either from a completed worker copy,
// by offloading to a bounded worker (pausing the client), or synchronously for small shmem copies.
//
// **Parameters**
//
// - `srv` — Wire server owning client slots and pause state.
// - `state` — Core state owning SHM buffers, images, and workers.
// - `call` — Commit request metadata.
// - `buffer` — Staged `ShmBuffer` handle.
// - `arrival_ns` — Socket-arrival timestamp updated to the original arrival on async resume.
//
// **Returns**
//
// `(image_handle, status)` when ready synchronously or on resume; `(Handle {}, Ok)` with
// `srv.clients[call.client_slot].paused == true` when deferred to a worker or waiter queue.
fn acquire_commit_image(
  srv: wire::Server&,
  state: State&,
  call: Call,
  buffer: Handle,
  arrival_ns: i64&,
) -> Handle, ShmCopyStatus {
  let slot = call.client_slot;
  let gen = srv.clients[slot].gen;
  let ready = state.shm_workers.ready[slot];

  if ready.done && ready.gen == gen {
    state.shm_workers.ready[slot] = ShmReadyCopy {};
    if log::frame_trace_enabled() {
      if ready.arrival_ns != 0 { arrival_ns = ready.arrival_ns; }
      state.shm.last_fstat_ns = ready.fstat_ns;
      state.shm.last_alloc_ns = ready.alloc_ns;
      state.shm.last_pread_ns = ready.read_ns;
    }

    if ready.status == ShmCopyStatus.Ok {
      let img = live_slot(state.shm_images, ready.image);
      if img { state.shm.total_copied_bytes += img.byte_len as u64; }
      return ready.image, ShmCopyStatus.Ok;
    }

    if is_set(ready.image) { let _ = release_shm_image(state, ready.image); }
    return Handle {}, ready.status;
  }

  let owner = make_handle(slot, gen);
  let direct_outcome, direct_img, direct_status = try_direct_shm_copy(state, buffer, owner, call.handle);
  match direct_outcome {
    Direct => { return direct_img, ShmCopyStatus.Ok; },
    Failed => { return Handle {}, direct_status; },
    Fallback => {},
  }

  let offload, status = try_offload_shm_copy(srv, state, buffer, owner, arrival_ns);
  match offload {
    Deferred => { return Handle {}, ShmCopyStatus.Ok; },
    Failed => { return Handle {}, status; },
    Sync => { return copy_shm_buffer(state, buffer, gen); },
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
  let initial = live_slot(state.surfaces, call.handle);
  guard initial;

  let attachment = initial.attachment;
  let prev = initial.image;
  var kind = attachment.kind;
  if kind == AttachmentKind.Replace && !is_live(state.shm_buffers, attachment.buffer) {
    kind = AttachmentKind.Unchanged;
  }

  // validate_commit already posted a fatal size error when valid is false
  let geometry, valid = validate_commit(srv, tx, state, call, kind);
  guard valid;

  let tracing = log::frame_trace_enabled();
  var arrival_ns = if !tracing {
    0
  } else if srv.clients[call.client_slot].last_read_ns != 0 {
    srv.clients[call.client_slot].last_read_ns
  } else {
    clock_ns()
  };

  let replace = kind == AttachmentKind.Replace;
  var image = if kind == AttachmentKind.Detach { Handle {} } else { prev };
  if replace {
    let next_image, status = acquire_commit_image(srv, state, call, attachment.buffer, arrival_ns);
    if srv.clients[call.client_slot].paused { return; }

    guard status == ShmCopyStatus.Ok else {
      post_shm_copy_error(srv, tx, state, attachment.buffer, status);
      return;
    }
    image = next_image;
  }

  // release the newly copied private image if frame batch limits reject this commit
  guard commit_frame_callbacks(srv, tx, state, call) else {
    if replace { release_shm_image(state, image); }
    return;
  }

  // no fallible operation remains before publication
  let surface = live_slot(state.surfaces, call.handle);
  guard surface;

  surface.attachment = Attachment {};
  surface.offset_x = if replace { attachment.x } else { 0 };
  surface.offset_y = if replace { attachment.y } else { 0 };
  surface.image = image;
  apply_surface_regions(surface);
  surface.commit_seq += 1;
  let commit_seq = surface.commit_seq;

  if kind != AttachmentKind.Unchanged { release_shm_image(state, prev); }
  commit_role(srv, tx, state, call, geometry, kind == AttachmentKind.Detach && is_set(prev));

  if replace {
    finish_commit_release(srv, tx, state, call, attachment.buffer, arrival_ns);
  } else if tracing && is_set(image) {
    record_commit_trace(state, call.handle, arrival_ns, clock_ns(), 0);
  }
}
