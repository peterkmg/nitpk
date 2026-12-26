// Zero-handoff in-thread SHM ingestion into renderer-owned WC staging slots for resident shmem.
namespace wayland;

import os;

import .copy;
import src.geom.geom;
import src.log.log;
import src.platform.os;

// Direct copy scheduling policy owned by Goose (passed into zero-policy native copy shims).
const DIRECT_PARALLEL_MIN_BYTES: i64 = 512 * 1024;
const DIRECT_PARALLEL_STRIP_ROWS: i64 = 30;
const DIRECT_PIPE_STRIP_ROWS: i64 = 15;
const DIRECT_MAX_DIM: i32 = 16384;
const DIRECT_MAX_STRIDED_PREAD_ROWS: i32 = 4096;
// Skip in-place partial repair once damage reaches 1/4 (25%) of the frame.
const DIRECT_REPAIR_MAX_DIVISOR: i64 = 4;

// Outcome of attempting direct in-thread ingestion into a renderer-owned staging slot.
enum DirectCopyOutcome {
  Direct,
  Fallback,
  Failed,
}

// Validated source, staging slot, and geometry metadata for a direct copy or partial repair.
struct DirectCopyJob {
  map_addr: u64 = 0,
  map_len: i64 = 0,
  slot_idx: i32 = -1,
  dst_addr: u64 = 0,
  repair: geom::Rect = geom::Rect {},
  opaque: bool = false,
}

// Reports whether `surface` has zero committed and pending attach offsets.
inline fn has_aligned_origin(surface: const Surface&) -> bool {
  return surface.offset_x == 0
    && surface.offset_y == 0
    && surface.attachment.x == 0
    && surface.attachment.y == 0;
}

// Computes the clipped bounding box of `pending.damage` when eligible for 1-revision in-place repair.
fn compute_direct_repair_bbox(
  state: State&,
  slot: const DirectSlot&,
  surface_handle: ds::Handle,
  surface: const Surface&?,
  prev: const ShmImage?,
  plan: const ShmCopyPlan&,
) -> geom::Rect {
  let buf = plan.buf;
  let slot_matches = slot.surface.same_handle(surface_handle)
    && slot.width == buf.width
    && slot.height == buf.height
    && slot.format == buf.format;

  guard slot_matches && surface && surface.commit_seq == slot.revision else { return geom::Rect {}; }

  let pixels = geom::Size { width: buf.width, height: buf.height };
  let identity_mapping = surface.pending_mapping.identity_sampling(pixels)
    && surface.mapping.identity_sampling(pixels);

  let has_surface_damage = surface.buffer_damage.rect_count == 0 && surface.pending.damage.rect_count > 0;
  guard surface.has_aligned_origin() && identity_mapping && has_surface_damage else { return geom::Rect {}; }

  guard prev && prev.width == buf.width && prev.height == buf.height && prev.format == buf.format else {
    return geom::Rect {};
  }

  let area = surface.pending.damage.region_bounds(geom::Rect { width: buf.width, height: buf.height });
  if area.width <= 0 { return geom::Rect {}; }

  let area_bytes = (area.width as i64) * area.height * SHM_BYTES_PER_PIXEL;
  if area_bytes * DIRECT_REPAIR_MAX_DIVISOR >= plan.copy_bytes { return geom::Rect {}; }

  return area;
}

// Selects an idle direct slot, preferring one that already holds the surface's previous revision
// with exclusive ownership for 1-revision partial repair, otherwise preferring an unreferenced idle slot.
fn select_direct_slot(
  state: State&,
  surface_handle: ds::Handle,
  target_rev: u64,
  prev_exclusive: bool,
  copy_bytes: i64,
) -> i32 {
  var empty_slot: i32 = -1;
  var same_surface_slot: i32 = -1;
  for i in DIRECT_SLOT_COUNT {
    let slot .= state.direct_slots.slots[i];
    if slot.addr == 0 || slot.in_flight || slot.capacity < copy_bytes { continue; }

    let reusable_same = prev_exclusive
      && slot.live_refs <= 1
      && slot.surface.same_handle(surface_handle);

    if reusable_same && slot.revision == target_rev {
      return i as i32;
    }

    if slot.live_refs == 0 && empty_slot < 0 {
      empty_slot = i as i32;
    } else if reusable_same && same_surface_slot < 0 {
      same_surface_slot = i as i32;
    }
  }

  if empty_slot >= 0 { return empty_slot; }
  return same_surface_slot;
}

// Chooses work-stealing strip height when copy volume warrants parallel helpers.
fn parallel_strip_rows(rows: i64, row_bytes: i64) -> i64 {
  if rows * row_bytes >= DIRECT_PARALLEL_MIN_BYTES && rows >= DIRECT_PARALLEL_STRIP_ROWS * 2 {
    return DIRECT_PARALLEL_STRIP_ROWS;
  }
  return 0;
}

// Runs the guarded mapped or positional pixel copy into `job.dst_addr`.
fn run_direct_copy(job: const DirectCopyJob&, plan: const ShmCopyPlan&) -> i32, i64 {
  let buf = plan.buf;
  let is_repair = job.repair.width > 0 && job.repair.height > 0;
  let area = if is_repair {
    job.repair
  } else {
    geom::Rect { width: buf.width, height: buf.height }
  };

  let copy_row_bytes: i64 = area.width * SHM_BYTES_PER_PIXEL;
  let src_off = buf.offset + (area.y as i64) * buf.stride + area.x * SHM_BYTES_PER_PIXEL;
  let dst_addr = job.dst_addr + (area.y * plan.row_bytes + area.x * SHM_BYTES_PER_PIXEL) as u64;
  let layout = platform::ShmRectLayout {
    row_bytes: copy_row_bytes,
    src_stride: buf.stride,
    rows: area.height,
    dst_stride: plan.row_bytes,
    opaque: if job.opaque { 1 } else { 0 },
    strip_rows: parallel_strip_rows(area.height, copy_row_bytes),
  };

  let rc = if job.map_addr != 0 && job.map_len >= plan.end_offset {
    platform::copy_shm_rect(job.map_addr, job.map_len, src_off, dst_addr, layout)
  } else {
    platform::pread_shm_rect(plan.backing_fd, src_off, dst_addr, layout)
  };

  return rc, if is_repair { copy_row_bytes * area.height } else { 0 };
}

// Lazily establishes a read-only `MAP_SHARED` mapping on the 2nd commit of a reused shmem pool.
fn ensure_lazy_shm_map(backing: ShmBacking&) -> u64, i64 {
  backing.commits += 1;
  if backing.commits >= 2 && backing.map_addr == 0 {
    let mapped = platform::map_shm_source(backing.fd, backing.size as u64);
    if mapped != 0 {
      backing.map_addr = mapped;
      backing.map_len = backing.size;
    }
  }

  return backing.map_addr, backing.map_len;
}

// Updates slot metadata, counters, and commits the SHM image after a successful direct copy.
fn finalize_direct_copy(
  state: State&,
  surface_handle: ds::Handle,
  surface: const Surface&?,
  plan: const ShmCopyPlan&,
  job: const DirectCopyJob&,
  repaired_bytes: i64,
) -> ds::Handle {
  let buf = plan.buf;
  let slot .= state.direct_slots.slots[job.slot_idx];

  if surface && surface.has_aligned_origin() {
    slot.surface = surface_handle;
    slot.revision = surface.commit_seq + 1;
    slot.width = buf.width;
    slot.height = buf.height;
    slot.format = buf.format;
    slot.opaque = job.opaque;
  }

  state.direct_slots.direct_copies += 1;
  if repaired_bytes > 0 {
    state.direct_slots.direct_repairs += 1;
    state.direct_slots.repair_bytes += repaired_bytes as u64;
  }

  let desc = DirectImageDesc {
    owner: plan.owner,
    buf: buf,
    row_bytes: plan.row_bytes,
    copy_bytes: plan.copy_bytes,
    slot_idx: job.slot_idx,
    addr: slot.addr,
    opaque: job.opaque,
    repaired_bytes: repaired_bytes,
    damage_area: if repaired_bytes > 0 { job.repair } else { geom::Rect {} },
  };

  return state.commit_direct_shm_image(desc);
}

// Result of attempting a single-wake pipelined band copy into a direct staging slot.
struct PipeCopyResult {
  ran: bool = false,
  rc: i32 = 0,
  submitted: i32 = 0,
  failed: bool = false,
}

// Drains any in-flight pre-submitted bands and marks the pipeline aborted for the renderer.
// Preserves pending slot ownership and records `drain_failed` if the queue idle wait fails.
fn drain_aborted_pipe(pipe: PipeUpload&, submitted: i32) -> bool {
  pipe.enabled = false;
  pipe.aborted = true;

  if submitted > 0 {
    let rc = platform::invoke_pipe_wait(pipe.wait_fn, pipe.queue_token);
    if rc != 0 {
      pipe.drain_failed = true;
      return false;
    }
  }

  pipe.active = false;
  pipe.submitted = 0;
  pipe.slot_idx = -1;
  pipe.surface = ds::Handle {};
  return true;
}

// Chooses a work-stealing strip height dividing `band_rows` cleanly for pipelined band uploads.
fn pipe_strip_rows(band_rows: i64) -> i64 {
  if band_rows >= DIRECT_PIPE_STRIP_ROWS && (band_rows % DIRECT_PIPE_STRIP_ROWS) == 0 {
    return DIRECT_PIPE_STRIP_ROWS;
  }

  return 0;
}

// Runs a single-wake parallel SHM copy submitting completed upload bands from the main thread.
fn run_pipelined_direct_copy(
  pipe: const PipeUpload&,
  plan: const ShmCopyPlan&,
  job: const DirectCopyJob&,
  surface_handle: ds::Handle,
) -> PipeCopyResult {
  let buf = plan.buf;
  let band_rows: i64 = if pipe.bands > 0 { buf.height / pipe.bands } else { 0 };
  let strip_rows = pipe_strip_rows(band_rows);
  let eligible = pipe.enabled
    && !pipe.active
    && !pipe.aborted
    && !pipe.drain_failed
    && pipe.surface.same_handle(surface_handle)
    && job.repair.width == 0
    && job.map_addr != 0
    && job.map_len >= plan.end_offset
    && buf.width == pipe.width
    && buf.height == pipe.height
    && buf.format == pipe.format
    && pipe.bands >= 2
    && pipe.bands <= PIPE_MAX_BANDS
    && strip_rows > 0
    && (buf.height % pipe.bands) == 0
    && plan.copy_bytes >= DIRECT_PARALLEL_MIN_BYTES;

  if !eligible { return PipeCopyResult {}; }

  let range = platform::ShmCopyRange {
    base: job.map_addr,
    size: job.map_len,
    src_off: buf.offset,
    dest: job.dst_addr,
  };
  let layout = platform::ShmRectLayout {
    row_bytes: plan.row_bytes,
    src_stride: buf.stride,
    rows: buf.height,
    dst_stride: plan.row_bytes,
    opaque: if job.opaque { 1 } else { 0 },
    strip_rows: strip_rows,
  };
  var pdesc = platform::ShmPipeDesc {
    submit_bands: pipe.bands - 1,
    strips_per_band: (band_rows / strip_rows) as i32,
    submit_fn: pipe.submit_fn,
    queue: pipe.queue_token,
    ..
  };

  for b in (pipe.bands - 1) as i64 {
    pdesc.cmds[b] = pipe.cmds[job.slot_idx * PIPE_MAX_BANDS + b];
  }

  let rc = platform::copy_shm_rect_pipe(range, layout, pdesc);
  return PipeCopyResult { ran: true, rc: rc, submitted: pdesc.submitted, failed: pdesc.failed != 0 };
}

// Drains pre-submitted bands on copy/validation failure and disables direct slots if drain fails.
fn abort_pipe_copy(state: State&, slot_idx: i32, submitted: i32) {
  let pipe .= state.direct_slots.pipe;
  if !pipe.drain_aborted_pipe(submitted) {
    pipe.active = submitted > 0;
    pipe.slot_idx = slot_idx;
    pipe.submitted = submitted;
    state.direct_slots.enabled = false;
  }
}

// Commits or drains pipelined upload state after both SHM fstat guards succeed.
fn finish_pipe_copy_state(state: State&, slot_idx: i32, pipe_res: const PipeCopyResult&) {
  let pipe .= state.direct_slots.pipe;
  let partial = pipe_res.submitted > 0 && pipe_res.submitted != pipe.bands - 1;
  if pipe_res.failed || partial {
    state.abort_pipe_copy(slot_idx, pipe_res.submitted);
  } else if pipe_res.submitted > 0 {
    pipe.active = true;
    pipe.slot_idx = slot_idx;
    pipe.submitted = pipe_res.submitted;
    pipe.enabled = false;
  }
}

// Reports whether `plan` and `backing` meet the preconditions for direct dispatch-thread ingestion.
fn can_try_direct_copy(
  state: const State&,
  plan: const ShmCopyPlan&,
  backing: const ShmBacking&,
  surface: const Surface&?,
) -> bool {
  let buf .= plan.buf;
  if !state.direct_slots.enabled
    || !backing.is_shmem
    || plan.copy_bytes > DIRECT_MAX_BYTES
    || buf.width > DIRECT_MAX_DIM
    || buf.height > DIRECT_MAX_DIM {
      return false;
  }

  // avoid unbounded per-row positional reads on the dispatch thread
  if backing.map_addr == 0 && buf.stride != plan.row_bytes && buf.height > DIRECT_MAX_STRIDED_PREAD_ROWS {
    return false;
  }

  // avoid mutating a direct staging slot if frame-callback batch limits will reject this commit
  if surface && !state.can_commit_frame_callbacks(surface) {
    return false;
  }

  return true;
}

// Copies validated resident shmem directly into an idle renderer-owned WC staging slot on the
// dispatch thread, using lazy read-only mmap on reused pools and 1-revision in-place partial repair.
//
// **Parameters**
//
// - `state` — Core state owning SHM backings, buffers, direct slots, and accounting.
// - `plan` — Buffer layout and byte quota checked for this attempt.
// - `backing` — Live backing used to prepare the plan.
// - `surface_handle` — Committed surface handle.
//
// **Returns**
//
// `(Direct, image_handle, Ok)` on direct copy, `(Fallback, Handle {}, Ok)` to use bounded workers,
// or `(Failed, Handle {}, status)` on protocol error.
fn try_direct_shm_copy(
  state: State&,
  plan: const ShmCopyPlan&,
  backing: ShmBacking&,
  surface_handle: ds::Handle,
) -> DirectCopyOutcome, ds::Handle, ShmCopyStatus {
  let surface = state.surfaces.live_slot(surface_handle);
  if !state.can_try_direct_copy(plan, backing, surface) {
    return DirectCopyOutcome.Fallback, ds::Handle {}, ShmCopyStatus.Ok;
  }

  // refuse direct slot reuse if a prior drain failed or if draining active bands fails
  if state.direct_slots.pipe.drain_failed
    || (state.direct_slots.pipe.active
      && !state.direct_slots.pipe.drain_aborted_pipe(state.direct_slots.pipe.submitted)) {
        state.direct_slots.enabled = false;
        return DirectCopyOutcome.Fallback, ds::Handle {}, ShmCopyStatus.Ok;
  }

  let prev: ShmImage? = if surface { state.shm_images.live_slot(surface.image) } else { null };
  let revision = if surface { surface.commit_seq } else { 0 };
  let slot_idx = state.select_direct_slot(surface_handle, revision, prev && prev.ref_count == 1, plan.copy_bytes);
  if slot_idx < 0 { return DirectCopyOutcome.Fallback, ds::Handle {}, ShmCopyStatus.Ok; }

  var job = DirectCopyJob { slot_idx: slot_idx, opaque: plan.buf.format == ShmFormat.Xrgb8888, .. };
  let tracing = log::frame_trace_enabled();
  var fstat_ns: i64 = 0;
  let stat0 = verify_shm_backing_size(plan.backing_fd, plan.end_offset, plan.shrink_sealed, tracing, fstat_ns);
  guard stat0 == ShmCopyStatus.Ok else { return DirectCopyOutcome.Failed, ds::Handle {}, stat0; }

  let map_addr, map_len = backing.ensure_lazy_shm_map();
  let slot .= state.direct_slots.slots[job.slot_idx];
  job.map_addr = map_addr;
  job.map_len = map_len;
  job.dst_addr = slot.addr;
  job.repair = state.compute_direct_repair_bbox(slot, surface_handle, surface, prev, plan);
  slot.surface = ds::Handle {};
  slot.revision = 0;

  let copy_start = if tracing { clock_ns() } else { 0 };
  let pipe_res = state.direct_slots.pipe.run_pipelined_direct_copy(plan, job, surface_handle);
  var rc = pipe_res.rc;
  var repaired_bytes: i64 = 0;
  if !pipe_res.ran {
    let normal_rc, normal_rep = job.run_direct_copy(plan);
    rc = normal_rc;
    repaired_bytes = normal_rep;
  }
  let copy_end = if tracing { clock_ns() } else { 0 };

  let copy_status = copy_rc_status(rc);
  if copy_status != ShmCopyStatus.Ok {
    if pipe_res.submitted > 0 { state.abort_pipe_copy(job.slot_idx, pipe_res.submitted); }
    return DirectCopyOutcome.Failed, ds::Handle {}, copy_status;
  }

  var fstat2_ns: i64 = 0;
  let stat1 = verify_shm_backing_size(plan.backing_fd, plan.end_offset, plan.shrink_sealed, tracing, fstat2_ns);
  if stat1 != ShmCopyStatus.Ok {
    if pipe_res.submitted > 0 { state.abort_pipe_copy(job.slot_idx, pipe_res.submitted); }
    return DirectCopyOutcome.Failed, ds::Handle {}, stat1;
  }

  state.finish_pipe_copy_state(job.slot_idx, pipe_res);

  if tracing {
    state.shm.last_fstat_ns = fstat_ns + fstat2_ns;
    state.shm.last_alloc_ns = 0;
    state.shm.last_pread_ns = copy_end - copy_start;
  }

  let img = state.finalize_direct_copy(surface_handle, surface, plan, job, repaired_bytes);

  return DirectCopyOutcome.Direct, img, ShmCopyStatus.Ok;
}
