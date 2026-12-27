// Surface commit validation and publication across protocol and role state.
namespace wayland;

import os;

import src.log.log;

// Validated commit payload handed to `publish_desync_commit`.
struct CommitApply {
  kind: AttachmentKind = AttachmentKind.Unchanged,
  prev: ds::Handle = ds::Handle {},
  image: ds::Handle = ds::Handle {},
  pixels: geom::Size = geom::Size {},
  geometry: geom::Rect = geom::Rect {},
}

// Consume the delta once. A destroyed pending buffer cannot move the old image.
// Subsurfaces ignore wl_surface.attach offsets and position solely via wl_subsurface.set_position.
fn apply_mapping(surface: Surface&, kind: AttachmentKind) {
  let attachment = surface.attachment;
  surface.attachment = Attachment {};

  if surface.role == SurfaceRole.Subsurface || kind == AttachmentKind.Detach {
    surface.offset_x = 0;
    surface.offset_y = 0;
  } else if kind == AttachmentKind.Replace || (attachment.kind == AttachmentKind.Unchanged && surface.image.is_set()) {
    surface.offset_x = geom::clamp_i32((surface.offset_x as i64) + attachment.x);
    surface.offset_y = geom::clamp_i32((surface.offset_y as i64) + attachment.y);
  }

  surface.mapping = surface.pending_mapping;
  surface.buffer_damage.clear_region();
}

// Transfers changed regions and the current commit's damage without allocating.
//
// **Parameters**
//
// - `surface` — Surface whose commit has passed validation.
fn apply_surface_regions(surface: Surface&) {
  if surface.input_changed {
    surface.current.input.move_region(surface.pending.input);
    surface.current.default_input = surface.pending.default_input;
    surface.input_changed = false;
  }

  if surface.opaque_changed {
    surface.current.opaque.move_region(surface.pending.opaque);
    surface.opaque_changed = false;
  }

  // damage is a delta for this revision, even when it is empty
  surface.current.damage.move_region(surface.pending.damage);
}

// Stores per-commit arrival, copy, and release stage timings on `surface` when tracing is active.
//
// **Parameters**
//
// - `state` - Core state supplying last SHM copy stage durations.
// - `surface` - Committed surface receiving the trace snapshot.
// - `arrival_ns` - Monotonic socket-arrival timestamp.
// - `release_ns` - Monotonic timestamp after buffer release enqueue.
// - `copied_bytes` - Copied pixel byte count (`0` for non-replacement commits).
// - `read_bytes` - Effective bytes read/repaired (`0` for non-replacement commits).
fn record_commit_trace(
  state: const State&,
  surface: Surface&,
  arrival_ns: i64,
  release_ns: i64,
  copied_bytes: i64,
  read_bytes: i64 = 0,
) {
  surface.trace = CommitTrace {
    arrival_ns: arrival_ns,
    fstat_ns: if copied_bytes > 0 { state.shm.last_fstat_ns } else { 0 },
    alloc_ns: if copied_bytes > 0 { state.shm.last_alloc_ns } else { 0 },
    pread_ns: if copied_bytes > 0 { state.shm.last_pread_ns } else { 0 },
    release_ns: release_ns,
    copied_bytes: copied_bytes,
    read_bytes: read_bytes,
  };

  surface.unlatched_commits += 1;
}

// Releases any replaced source buffer, records optional commit trace timings, and logs debug info.
//
// **Parameters**
//
// - `srv` - Wire server owning client slots and event queue.
// - `tx` - Shared transmit byte pool.
// - `state` - Core state owning surfaces and SHM images.
// - `call` - Commit request targeting the surface.
// - `buffer` - Replaced `ClientBuffer` handle to release on the wire, or empty for non-replacement commits.
// - `arrival_ns` - Monotonic socket-arrival timestamp (`0` when tracing is off).
fn finish_commit_release(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  buffer: ds::Handle,
  arrival_ns: i64,
) {
  let tracing = log::frame_trace_enabled();
  if !buffer.is_set() {
    let surface = state.surfaces.live_slot(call.handle);
    if tracing && surface && surface.image.is_set() {
      state.record_commit_trace(surface, arrival_ns, clock_ns(), 0);
    }

    return;
  }

  srv.send_shm_buffer_release(tx, state, buffer);
  guard tracing || log::enabled(log::Level.Debug);

  let release_ns = if tracing { clock_ns() } else { 0 };

  let surface = state.surfaces.live_slot(call.handle);
  guard surface;

  let copied_img = state.contents.live_slot(surface.image);
  guard copied_img;

  if copied_img.imported.is_set() {
    if tracing { state.record_commit_trace(surface, arrival_ns, 0, 0); }
    return;
  }
  if tracing {
    let repaired = copied_img.repaired_bytes;
    let read_bytes = if repaired > 0 { repaired } else { copied_img.byte_len };
    state.record_commit_trace(surface, arrival_ns, release_ns, copied_img.byte_len, read_bytes);
  }

  log::debug("surface", "commit") {
    it.int("slot", call.handle.slot)
      .uint("gen", call.handle.gen)
      .uint("commit", surface.commit_seq)
      .int("at_ns", if release_ns != 0 { release_ns } else { clock_ns() })
      .int("copied", copied_img.byte_len);
  };
}

// Pin an imported image after the writer signals or acquire a private SHM copy.
//
// **Parameters**
//
// - `srv` — Wire server owning client slots and pause state.
// - `state` — Core state owning SHM buffers, images, and workers.
// - `call` — Commit request metadata.
// - `buffer` — Live staged buffer for this attempt.
// - `synchronized` — Cached commits must not hold direct staging slots.
// - `arrival_ns` — Socket-arrival timestamp updated to the original arrival on async resume.
//
// **Returns**
//
// `(image_handle, status)` when ready synchronously or on resume; `(Handle {}, Ok)` with
// `srv.clients[call.client_slot].paused == true` when deferred to a worker or waiter queue.
fn acquire_commit_image(
  srv: server::Server&,
  state: State&,
  call: Call,
  buffer: const ClientBuffer&,
  synchronized: bool,
  arrival_ns: i64&,
) -> ds::Handle, ShmCopyStatus {
  let slot = call.client_slot;
  let gen = srv.clients[slot].gen;
  let owner = ds::Handle { slot: slot, gen: gen };

  if buffer.imported.is_set() { return srv.acquire_dma(state, owner, buffer.imported); }

  var ready_img = ds::Handle {};
  var ready_status = ShmCopyStatus.Ok;
  if state.take_ready_shm_copy(owner, arrival_ns, ready_img, ready_status) {
    return ready_img, ready_status;
  }

  var plan = ShmCopyPlan {};
  let plan_status = state.plan_shm_copy(buffer, owner, plan);
  guard plan_status == ShmCopyStatus.Ok else { return ds::Handle {}, plan_status; }

  // the plan validated this generation after any worker pause, with no intervening pool mutation
  let backing .= state.shm_backings.items[buffer.backing.slot];
  if !synchronized {
    let outcome, image, direct_status = state.try_direct_shm_copy(plan, backing, call.handle);
    match outcome {
      Direct => { return image, ShmCopyStatus.Ok; },
      Failed => { return ds::Handle {}, direct_status; },
      Fallback => {},
    }
  }

  let offload, status = srv.try_offload_shm_copy(state, plan, backing, arrival_ns);
  match offload {
    Deferred => { return ds::Handle {}, ShmCopyStatus.Ok; },
    Failed => { return ds::Handle {}, status; },
    Sync => { return state.copy_planned_shm_with(plan, platform::pread_once); },
  }
}

// Publishes a desynchronized surface commit and reconciles its subsurface tree, geometry, and focus.
fn publish_desync_commit<OnWindow>(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  apply: CommitApply,
  damage: geom::Region&,
) {
  let surface = state.surfaces.live_slot(call.handle);
  guard surface;

  let was_mapped = surface.window.toplevel.is_set();
  let role = surface.role;

  surface.apply_mapping(apply.kind);

  if apply.pixels.width > 0 {
    surface.pending.damage.move_region(damage);
  }

  surface.image = apply.image;
  surface.apply_surface_regions();
  surface.commit_seq += 1;

  if apply.kind != AttachmentKind.Unchanged {
    state.release_content(apply.prev);
  }

  let unmap = apply.kind == AttachmentKind.Detach && apply.prev.is_set();
  srv.commit_role(tx, state, call, apply.geometry, unmap, OnWindow);

  if state.subsurfaces.live > 0 {
    srv.apply_parent_subsurfaces(tx, state, call.handle);
  }

  if role == SurfaceRole.Subsurface {
    let root_h = state.subsurface_root(call.handle);
    let root = state.surfaces.live_slot(root_h);
    if root && root.window.toplevel.is_set() {
      srv.sync_tree_geometry(tx, state, root_h, 0);
      state.sync_root_default_geometry(root_h);

      let after = state.surfaces.live_slot(call.handle);
      let now_mapped = after != null && after.window.toplevel.is_set();
      if was_mapped || now_mapped {
        state.desktop.revision += 1;
        if state.seat.enabled {
          srv.sync_focus(tx, state);
        }
      }
    }

    return;
  }

  let updated = state.surfaces.live_slot(call.handle);
  if updated && updated.window.toplevel.is_set() {
    if state.subsurfaces.live > 0 {
      srv.sync_tree_geometry(tx, state, call.handle, 0);
      state.sync_root_default_geometry(call.handle);
    }

    if state.seat.enabled {
      srv.sync_focus(tx, state);
    }
  } else if state.subsurfaces.live > 0 {
    let _ = srv.unmap_subtree_children(tx, state, call.handle, true, 0);
  }
}

// Stages a synchronized subsurface commit and its frame callbacks without mutating current state.
fn stage_sync_commit(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  apply: CommitApply,
  damage: geom::Region&,
) -> bool {
  let cur = state.surfaces.live_slot(call.handle);
  guard cur else { return false; }

  guard state.can_commit_frame_callbacks(cur) else {
    if apply.kind == AttachmentKind.Replace {
      state.release_content(apply.image);
    }

    post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "too many committed frame callbacks");

    return false;
  }

  let commit_h = srv.stage_cached_commit(tx, state, call.handle, apply, damage);
  let _ = srv.commit_frame_callbacks(tx, state, call, commit_h);

  return true;
}

// A buffered request keeps its original socket timestamp across an asynchronous wait.
fn commit_arrival(srv: const server::Server&, slot: i32) -> i64 {
  let arrival = srv.clients[slot].last_read_ns;
  return if arrival != 0 { arrival } else { clock_ns() };
}

// Publishes a complete revision and releases the client source after the last read.
//
// **Parameters**
//
// - `srv` — Wire server owning the event queue and client table.
// - `tx` — Shared transmit byte pool.
// - `state` — Owner of surfaces and role objects.
// - `call` — Commit request targeting the surface.
fn commit_surface<OnWindow>(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call) {
  let initial = state.surfaces.live_slot(call.handle);
  guard initial;

  if initial.role == SurfaceRole.XdgPopup && srv.discard_dismissed(tx, state, call) { return; }

  var attachment = initial.attachment;
  let buffer = state.resolve_attachment(attachment);
  let kind = attachment.kind;
  let prev = initial.image;
  let pixels = state.commit_pixels(initial, kind, buffer);
  let transformed = initial.pending_mapping.transformed_size(pixels);
  guard srv.validate_mapping(tx, initial, pixels, transformed);

  let size = initial.pending_mapping.viewport_size(transformed);

  let geometry, valid = srv.validate_commit(tx, state, call, initial, size);
  guard valid;

  var damage = geom::Region {};
  defer damage.clear_region();

  guard initial.collect_damage(pixels, size, damage) else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "cannot merge surface damage");
    return;
  }

  let tracing = log::frame_trace_enabled();
  var arrival_ns = if tracing { srv.commit_arrival(call.client_slot) } else { 0 };

  let synchronized = initial.subsurface.is_set() && state.is_effectively_sync(call.handle);
  let replace = kind == AttachmentKind.Replace;
  var image = if kind == AttachmentKind.Detach { ds::Handle {} } else { prev };
  if buffer {
    let next_image, status = srv.acquire_commit_image(state, call, buffer, synchronized, arrival_ns);
    if srv.clients[call.client_slot].paused { return; }

    guard status == ShmCopyStatus.Ok else {
      if buffer.imported.is_set() {
        post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "cannot acquire DMA-BUF content");
      } else {
        srv.post_shm_copy_error(tx, state, attachment.buffer, status);
      }
      return;
    }

    image = next_image;
  }

  let apply = CommitApply { kind, prev, image, pixels, geometry };
  if synchronized {
    if srv.stage_sync_commit(tx, state, call, apply, damage) && replace {
      srv.send_shm_buffer_release(tx, state, attachment.buffer);
    }

    return;
  }

  guard srv.commit_frame_callbacks(tx, state, call, ds::Handle {}) else {
    if replace { state.release_content(image); }
    return;
  }

  srv.publish_desync_commit(tx, state, call, apply, damage, OnWindow);
  if replace || (tracing && image.is_set()) {
    let released = if replace { attachment.buffer } else { ds::Handle {} };
    srv.finish_commit_release(tx, state, call, released, arrival_ns);
  }
}
