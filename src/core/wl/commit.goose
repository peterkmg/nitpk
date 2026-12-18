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

  if same_handle(state.seat.cursor, handle) { state.seat.cursor = Handle {}; }
  let had_image = is_set(initial.image);
  let sub_handle = initial.subsurface;
  if log::enabled(log::Level.Debug) && had_image {
    log::debug("surface", "release") {
      it.int("slot", handle.slot).uint("gen", handle.gen);
    };
  }

  if is_set(sub_handle) { detach_subsurface_surface(srv, tx, state, sub_handle, notify_client); }
  orphan_child_subsurfaces(srv, tx, state, handle, notify_client);
  if had_image { forget_window(srv, tx, state, handle, notify_client); }
  clear_surface_content(state, handle);
  retire_surface_callbacks(srv, tx, state, handle, client_slot, notify_client);

  let surface = live_slot(state.surfaces, handle);
  guard surface;

  geom::clear_region(surface.buffer_damage);
  clear_surface_regions(surface.pending);
  clear_surface_regions(surface.current);

  release_slot(state.surfaces, state.free_surfaces, state.live_surfaces, handle);
}

// Apply the relative displacement once, keeping the origin on state-only commits.
// Subsurfaces ignore wl_surface.attach offsets and position solely via wl_subsurface.set_position.
fn apply_mapping(surface: Surface&, kind: AttachmentKind) {
  let attachment = surface.attachment;
  surface.attachment = Attachment {};
  if surface.role == SurfaceRole.Subsurface {
    surface.offset_x = 0;
    surface.offset_y = 0;
  } else if kind == AttachmentKind.Replace {
    surface.offset_x = geom::clamp_i32((surface.offset_x as i64) + attachment.x);
    surface.offset_y = geom::clamp_i32((surface.offset_y as i64) + attachment.y);
  } else if kind == AttachmentKind.Detach {
    surface.offset_x = 0;
    surface.offset_y = 0;
  }

  surface.mapping = surface.pending_mapping;
  geom::clear_region(surface.buffer_damage);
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
      dismiss_popups(srv, tx, state, toplevel_handle);
      forget_window(srv, tx, state, call.handle, true);
      unmap_toplevel(state, toplevel_handle);
      return;
    }

    top.current_limits = top.pending_limits;
    if is_set(surface.image) {
      // anchor a left or top resize once, using the size the client actually committed
      if shell.current_configure.serial != shell.acked_configure.serial {
        let edges = shell.acked_configure.edges;
        if (edges & xdg::TOPLEVEL_RESIZE_EDGE_LEFT) != 0 {
          surface.window.anchor_x += (surface.window.geometry.width as i64) - geometry.width;
        }
        if (edges & xdg::TOPLEVEL_RESIZE_EDGE_TOP) != 0 {
          surface.window.anchor_y += (surface.window.geometry.height as i64) - geometry.height;
        }
      }
      // keep the root surface anchored when implicit default bounds expand into subsurfaces
      if shell.pending_geometry.width == 0 && is_set(surface.window.toplevel) {
        surface.window.anchor_x += (geometry.x as i64) - surface.window.geometry.x;
        surface.window.anchor_y += (geometry.y as i64) - surface.window.geometry.y;
      }
      publish_window(state, call.handle, toplevel_handle, geometry);
      follow_popups(srv, tx, state, call.handle);
      if state.output.width > 0 { update_membership(srv, tx, state, call.handle, surface.window); }
    }
  }

  if is_set(shell.popup) {
    if unmap {
      dismiss_through(srv, tx, state, shell.popup, false);
      return;
    }
    if is_set(surface.image) {
      publish_popup(srv, tx, state, shell.popup, geometry);
    }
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

// Validated commit payload handed to `publish_desync_commit`.
struct CommitApply {
  kind: AttachmentKind = AttachmentKind.Unchanged,
  prev: Handle = Handle {},
  image: Handle = Handle {},
  pixels: geom::Size = geom::Size {},
  geometry: geom::Rect = geom::Rect {},
}

// Publishes a desynchronized surface commit and reconciles its subsurface tree, geometry, and focus.
fn publish_desync_commit(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  apply: CommitApply,
  damage: geom::Region&,
) {
  let surface = live_slot(state.surfaces, call.handle);
  guard surface;

  let was_mapped = is_set(surface.window.toplevel);
  let role = surface.role;
  apply_mapping(surface, apply.kind);
  if apply.pixels.width > 0 { geom::move_region(surface.pending.damage, damage); }
  surface.image = apply.image;
  apply_surface_regions(surface);
  surface.commit_seq += 1;

  if apply.kind != AttachmentKind.Unchanged { release_shm_image(state, apply.prev); }
  commit_role(srv, tx, state, call, apply.geometry, apply.kind == AttachmentKind.Detach && is_set(apply.prev));
  apply_parent_subsurfaces(srv, tx, state, call.handle);

  if role == SurfaceRole.Subsurface {
    let root_h = subsurface_root(state, call.handle);
    let root = live_slot(state.surfaces, root_h);
    if root && is_set(root.window.toplevel) {
      sync_tree_geometry(srv, tx, state, root_h, 0);
      sync_root_default_geometry(state, root_h);
      let after = live_slot(state.surfaces, call.handle);
      let now_mapped = after != null && is_set(after.window.toplevel);
      if was_mapped || now_mapped {
        state.desktop.revision += 1;
        sync_focus(srv, tx, state);
      }
    }
    return;
  }

  let updated = live_slot(state.surfaces, call.handle);
  if updated && is_set(updated.window.toplevel) {
    sync_tree_geometry(srv, tx, state, call.handle, 0);
    sync_root_default_geometry(state, call.handle);
    sync_focus(srv, tx, state);
  } else {
    let _ = unmap_subtree_children(srv, tx, state, call.handle, true, 0);
  }
}

// Stages a synchronized subsurface commit and its frame callbacks without mutating current state.
fn stage_sync_commit(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  apply: CommitApply,
  damage: geom::Region&,
) -> bool {
  let cur = live_slot(state.surfaces, call.handle);
  guard cur else { return false; }
  if cur.pending_frame_cbs.len > 0 &&
    (cur.batch_count >= MAX_SURFACE_FRAME_BATCHES || state.live_frame_batches >= MAX_FRAME_BATCHES) {
      if apply.kind == AttachmentKind.Replace { release_shm_image(state, apply.image); }
      post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "too many committed frame callbacks");
      return false;
  }
  let commit_h = stage_cached_commit(srv, tx, state, call.handle, apply, damage);
  let _ = commit_frame_callbacks(srv, tx, state, call, commit_h);
  return true;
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

  if initial.role == SurfaceRole.XdgPopup && discard_dismissed(srv, tx, state, call) { return; }
  let attachment = initial.attachment;
  let prev = initial.image;
  let lost = attachment.kind == AttachmentKind.Replace && !is_live(state.shm_buffers, attachment.buffer);
  let kind = if lost { AttachmentKind.Unchanged } else { attachment.kind };

  let pixels = commit_pixels(state, initial, kind);
  let size = geom::logical_size(initial.pending_mapping, pixels);
  guard pixels.width == 0 || size.width > 0 else {
    post_error(srv, tx, call, wl::SURFACE_ERROR_INVALID_SIZE, "buffer dimensions must be multiples of scale");
    return;
  }

  let geometry, valid = validate_commit(srv, tx, state, call, size);
  guard valid;

  var damage = geom::Region {};
  defer geom::clear_region(damage);
  guard collect_damage(initial, pixels, size, damage) else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "cannot merge surface damage");
    return;
  }

  let tracing = log::frame_trace_enabled();
  var arrival_ns = if tracing { srv.clients[call.client_slot].last_read_ns } else { 0 };
  if tracing && arrival_ns == 0 { arrival_ns = clock_ns(); }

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

  let apply = CommitApply {
    kind,
    prev,
    image,
    pixels,
    geometry
  };
  if is_effectively_sync(state, call.handle) {
    if stage_sync_commit(srv, tx, state, call, apply, damage) && replace {
      send_shm_buffer_release(srv, tx, state, attachment.buffer);
    }
    return;
  }

  guard commit_frame_callbacks(srv, tx, state, call, Handle {}) else {
    if replace { release_shm_image(state, image); }
    return;
  }

  publish_desync_commit(srv, tx, state, call, apply, damage);
  if replace {
    finish_commit_release(srv, tx, state, call, attachment.buffer, arrival_ns);
  } else if tracing && is_set(image) {
    record_commit_trace(state, call.handle, arrival_ns, clock_ns(), 0);
  }
}
