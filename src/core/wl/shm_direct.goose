// Zero-handoff in-thread SHM ingestion into renderer-owned WC staging slots for resident shmem.
namespace core;

import os;

import .shm_copy;
import native.linux;
import src.geom.geom;
import src.log.log;

// Direct copy scheduling policy owned by Goose (passed into zero-policy native copy shims).
const DIRECT_PARALLEL_MIN_BYTES: i64 = 512 * 1024;
const DIRECT_PARALLEL_STRIP_ROWS: i64 = 30;
const DIRECT_MAX_DIM: i32 = 16384;
const DIRECT_MAX_STRIDED_PREAD_ROWS: i32 = 4096;

// Outcome of attempting direct in-thread ingestion into a renderer-owned staging slot.
enum DirectCopyOutcome {
  Direct,
  Fallback,
  Failed,
}

// Grouped source and destination geometry for a direct copy or partial repair.
struct DirectCopyJob {
  fd: i32 = -1,
  map_addr: u64 = 0,
  map_len: i64 = 0,
  end_offset: i64 = 0,
  buf: ShmBuffer = ShmBuffer {},
  row_bytes: i64 = 0,
  dst_addr: u64 = 0,
  repair: geom::Rect = geom::Rect {},
  opaque_flag: i64 = 0,
}

// Computes the clipped bounding box of `pending.damage` when eligible for 1-revision in-place repair.
fn compute_direct_repair_bbox(
  state: State&,
  slot: const DirectSlot&,
  surface_handle: Handle,
  buf: ShmBuffer,
  copy_bytes: i64,
) -> geom::Rect {
  guard is_set(slot.surface) && same_handle(slot.surface, surface_handle) &&
    slot.width == buf.width && slot.height == buf.height && slot.format == buf.format else {
      return geom::Rect {};
  }

  let surface = live_slot(state.surfaces, surface_handle);
  guard surface && surface.commit_seq == slot.revision &&
    surface.offset_x == 0 && surface.offset_y == 0 &&
    surface.attachment.x == 0 && surface.attachment.y == 0 &&
    surface.pending_mapping.transform == 0 && surface.pending_mapping.scale == 1 &&
    surface.mapping.transform == 0 && surface.mapping.scale == 1 &&
    surface.buffer_damage.rect_count == 0 && surface.pending.damage.rect_count > 0 else {
      return geom::Rect {};
  }

  let prev = live_slot(state.shm_images, surface.image);
  guard prev && prev.width == buf.width && prev.height == buf.height && prev.format == buf.format else {
    return geom::Rect {};
  }

  let bounds = geom::rect(0, 0, buf.width, buf.height);
  var left = bounds.width;
  var top = bounds.height;
  var right: i32 = 0;
  var bottom: i32 = 0;

  for i in surface.pending.damage.rect_count {
    let area = geom::intersect(geom::region_rect(surface.pending.damage, i), bounds);
    if area.width <= 0 || area.height <= 0 { continue; }
    left = min(left, area.x);
    top = min(top, area.y);
    right = max(right, area.x + area.width);
    bottom = max(bottom, area.y + area.height);
  }

  if left >= right || top >= bottom { return geom::Rect {}; }

  let w = right - left;
  let h = bottom - top;
  let area_bytes = (w as i64) * h * SHM_BYTES_PER_PIXEL;
  if area_bytes * 4 >= copy_bytes { return geom::Rect {}; }

  return geom::rect(left, top, w, h);
}

// Selects an idle direct slot, preferring one that already holds the surface's previous revision
// with exclusive ownership for 1-revision partial repair, otherwise preferring an unreferenced idle slot.
fn select_direct_slot(state: State&, surface_handle: Handle, copy_bytes: i64) -> i32 {
  let surface = live_slot(state.surfaces, surface_handle);
  let target_rev = if surface { surface.commit_seq } else { 0 };
  let prev_exclusive = if surface {
    let prev = live_slot(state.shm_images, surface.image);
    prev && prev.ref_count == 1
  } else {
    false
  };

  var empty_slot: i32 = -1;
  var same_surface_slot: i32 = -1;
  for i in DIRECT_SLOT_COUNT {
    let slot .= state.direct_slots.slots[i];
    if slot.addr == 0 || slot.in_flight || slot.capacity < copy_bytes { continue; }
    if prev_exclusive && slot.live_refs <= 1 &&
      is_set(slot.surface) && same_handle(slot.surface, surface_handle) && slot.revision == target_rev {
        return i as i32;
    }
    if slot.live_refs == 0 && empty_slot < 0 {
      empty_slot = i as i32;
    } else if prev_exclusive && slot.live_refs <= 1 &&
      is_set(slot.surface) && same_handle(slot.surface, surface_handle) && same_surface_slot < 0 {
        same_surface_slot = i as i32;
    }
  }

  if empty_slot >= 0 { return empty_slot; }
  return same_surface_slot;
}

// Converts C shim copy return code (`0` ok, `1` truncated, `< 0` error) into `ShmCopyStatus`.
fn copy_rc_status(rc: i32) -> ShmCopyStatus {
  if rc == 0 { return ShmCopyStatus.Ok; }
  if rc == 1 { return ShmCopyStatus.BackingTruncated; }
  return ShmCopyStatus.ReadError;
}

// Chooses work-stealing strip height when copy volume warrants parallel helpers.
fn parallel_strip_rows(rows: i64, row_bytes: i64) -> i64 {
  if rows * row_bytes >= DIRECT_PARALLEL_MIN_BYTES && rows >= DIRECT_PARALLEL_STRIP_ROWS * 2 {
    return DIRECT_PARALLEL_STRIP_ROWS;
  }
  return 0;
}

// Runs the guarded mapped or positional pixel copy into `job.dst_addr`.
fn run_direct_copy(job: const DirectCopyJob&) -> i32, i64 {
  let repair = job.repair;
  let buf = job.buf;
  if repair.width > 0 && repair.height > 0 {
    let repair_row_bytes: i64 = repair.width * SHM_BYTES_PER_PIXEL;
    let src_off = buf.offset + (repair.y as i64) * buf.stride + repair.x * SHM_BYTES_PER_PIXEL;
    let dst_off = repair.y * job.row_bytes + repair.x * SHM_BYTES_PER_PIXEL;
    let layout = linux::ShmRectLayout {
      row_bytes: repair_row_bytes,
      src_stride: buf.stride,
      rows: repair.height,
      dst_stride: job.row_bytes,
      opaque: job.opaque_flag,
      strip_rows: parallel_strip_rows(repair.height, repair_row_bytes),
    };
    let rc = if job.map_addr != 0 && job.map_len >= job.end_offset {
      linux::copy_shm_rect(job.map_addr, job.map_len, src_off, job.dst_addr + dst_off as u64, layout)
    } else {
      linux::pread_shm_rect(job.fd, src_off, job.dst_addr + dst_off as u64, layout)
    };
    return rc, repair_row_bytes * repair.height;
  }

  let layout = linux::ShmRectLayout {
    row_bytes: job.row_bytes,
    src_stride: buf.stride,
    rows: buf.height,
    dst_stride: job.row_bytes,
    opaque: job.opaque_flag,
    strip_rows: parallel_strip_rows(buf.height, job.row_bytes),
  };
  let rc = if job.map_addr != 0 && job.map_len >= job.end_offset {
    linux::copy_shm_rect(job.map_addr, job.map_len, buf.offset, job.dst_addr, layout)
  } else {
    linux::pread_shm_rect(job.fd, buf.offset, job.dst_addr, layout)
  };
  return rc, 0;
}

// Lazily establishes a read-only `MAP_SHARED` mapping on the 2nd commit of a reused shmem pool.
fn ensure_lazy_shm_map(backing: ShmBacking&) -> u64, i64 {
  backing.commits += 1;
  if backing.commits >= 2 && backing.map_addr == 0 {
    let mapped = linux::map_shm_source(backing.fd, backing.size as u64);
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
  surface_handle: Handle,
  owner: Handle,
  buf: const ShmBuffer&,
  slot_idx: i32,
  repaired_bytes: i64,
) -> Handle {
  let row_bytes: i64 = buf.width * SHM_BYTES_PER_PIXEL;
  let copy_bytes = row_bytes * buf.height;
  let opaque = buf.format == ShmFormat.Xrgb8888;
  let slot .= state.direct_slots.slots[slot_idx];
  let surface = live_slot(state.surfaces, surface_handle);
  if surface && surface.offset_x == 0 && surface.offset_y == 0 &&
    surface.attachment.x == 0 && surface.attachment.y == 0 {
      slot.surface = surface_handle;
      slot.revision = surface.commit_seq + 1;
      slot.width = buf.width;
      slot.height = buf.height;
      slot.format = buf.format;
      slot.opaque = opaque;
  }

  state.direct_slots.direct_copies += 1;
  if repaired_bytes > 0 {
    state.direct_slots.direct_repairs += 1;
    state.direct_slots.repair_bytes += repaired_bytes as u64;
  }

  let desc = DirectImageDesc {
    owner: owner,
    buf: buf,
    row_bytes: row_bytes,
    copy_bytes: copy_bytes,
    slot_idx: slot_idx,
    addr: slot.addr,
    opaque: opaque,
    repaired_bytes: repaired_bytes,
    damage_area: geom::Rect {},
  };
  return commit_direct_shm_image(state, desc);
}

// Validated direct-copy target metadata resolved from buffer, backing, and direct slot tables.
struct DirectTarget {
  buf: ShmBuffer = ShmBuffer {},
  backing_fd: i32 = -1,
  shrink_sealed: bool = false,
  end_offset: i64 = 0,
  row_bytes: i64 = 0,
  copy_bytes: i64 = 0,
  slot_idx: i32 = -1,
}

// Validates whether a commit can take the direct staging slot path and resolves its target.
fn resolve_direct_target(
  state: State&,
  buffer_handle: Handle,
  owner: Handle,
  surface_handle: Handle,
  target: DirectTarget&,
) -> DirectCopyOutcome, ShmCopyStatus {
  if !state.direct_slots.enabled { return DirectCopyOutcome.Fallback, ShmCopyStatus.Ok; }

  // synchronized subsurface commits cache pixels until parent apply and must not hold direct WC slots
  if is_effectively_sync(state, surface_handle) { return DirectCopyOutcome.Fallback, ShmCopyStatus.Ok; }

  // avoid mutating a direct staging slot if frame-callback batch limits will reject this commit
  let surf = live_slot(state.surfaces, surface_handle);
  if surf && surf.pending_frame_cbs.len > 0 &&
    (surf.batch_count >= MAX_SURFACE_FRAME_BATCHES || state.live_frame_batches >= MAX_FRAME_BATCHES) {
      return DirectCopyOutcome.Fallback, ShmCopyStatus.Ok;
  }

  let buf_entry = live_slot(state.shm_buffers, buffer_handle);
  guard buf_entry else { return DirectCopyOutcome.Failed, ShmCopyStatus.InvalidBuffer; }
  target.buf = buf_entry;

  let backing = live_slot(state.shm_backings, target.buf.backing);
  guard backing && backing.fd >= 0 else { return DirectCopyOutcome.Failed, ShmCopyStatus.InvalidBuffer; }
  if !backing.is_shmem { return DirectCopyOutcome.Fallback, ShmCopyStatus.Ok; }

  let end_offset, layout_ok = validate_shm_layout(
    target.buf.offset, target.buf.width, target.buf.height, target.buf.stride, backing.size,
  );
  guard layout_ok else { return DirectCopyOutcome.Failed, ShmCopyStatus.OutOfRange; }

  target.row_bytes = target.buf.width * SHM_BYTES_PER_PIXEL;
  target.copy_bytes = target.row_bytes * target.buf.height;
  if target.copy_bytes > DIRECT_MAX_BYTES || target.buf.width > DIRECT_MAX_DIM || target.buf.height > DIRECT_MAX_DIM {
    return DirectCopyOutcome.Fallback, ShmCopyStatus.Ok;
  }
  // avoid unbounded per-row positional reads on the dispatch thread for hostile tall strided buffers
  if backing.map_addr == 0 && target.buf.stride != target.row_bytes &&
    target.buf.height > DIRECT_MAX_STRIDED_PREAD_ROWS {
      return DirectCopyOutcome.Fallback, ShmCopyStatus.Ok;
  }

  target.slot_idx = select_direct_slot(state, surface_handle, target.copy_bytes);
  if target.slot_idx < 0 { return DirectCopyOutcome.Fallback, ShmCopyStatus.Ok; }
  guard can_reserve_copy(state, owner, target.copy_bytes) else {
    return DirectCopyOutcome.Failed, ShmCopyStatus.LimitExceeded;
  }

  target.backing_fd = backing.fd;
  target.shrink_sealed = backing.shrink_sealed;
  target.end_offset = end_offset;
  return DirectCopyOutcome.Direct, ShmCopyStatus.Ok;
}

// Copies validated resident shmem directly into an idle renderer-owned WC staging slot on the
// dispatch thread, using lazy read-only mmap on reused pools and 1-revision in-place partial repair.
//
// **Parameters**
//
// - `state` — Core state owning SHM backings, buffers, direct slots, and accounting.
// - `buffer_handle` — Validated `ShmBuffer` handle.
// - `owner` — Live client handle `(slot, gen)`.
// - `surface_handle` — Committed surface handle.
//
// **Returns**
//
// `(Direct, image_handle, Ok)` on direct copy, `(Fallback, Handle {}, Ok)` to use bounded workers,
// or `(Failed, Handle {}, status)` on protocol error.
fn try_direct_shm_copy(
  state: State&,
  buffer_handle: Handle,
  owner: Handle,
  surface_handle: Handle,
) -> DirectCopyOutcome, Handle, ShmCopyStatus {
  var target = DirectTarget {};
  let outcome, resolve_status = resolve_direct_target(state, buffer_handle, owner, surface_handle, target);
  if outcome != DirectCopyOutcome.Direct { return outcome, Handle {}, resolve_status; }

  let backing = live_slot(state.shm_backings, target.buf.backing);
  guard backing else { return DirectCopyOutcome.Failed, Handle {}, ShmCopyStatus.InvalidBuffer; }

  let tracing = log::frame_trace_enabled();
  var fstat_ns: i64 = 0;
  let stat0 = verify_shm_backing_size(target.backing_fd, target.end_offset, target.shrink_sealed, tracing, fstat_ns);
  guard stat0 == ShmCopyStatus.Ok else { return DirectCopyOutcome.Failed, Handle {}, stat0; }

  let map_addr, map_len = ensure_lazy_shm_map(backing);
  let slot .= state.direct_slots.slots[target.slot_idx];
  let repair = compute_direct_repair_bbox(state, slot, surface_handle, target.buf, target.copy_bytes);
  slot.surface = Handle {};
  slot.revision = 0;

  let job = DirectCopyJob {
    fd: target.backing_fd,
    map_addr: map_addr,
    map_len: map_len,
    end_offset: target.end_offset,
    buf: target.buf,
    row_bytes: target.row_bytes,
    dst_addr: slot.addr,
    repair: repair,
    opaque_flag: if target.buf.format == ShmFormat.Xrgb8888 { 1 } else { 0 },
  };
  let copy_start = if tracing { clock_ns() } else { 0 };
  let rc, repaired_bytes = run_direct_copy(job);
  let copy_end = if tracing { clock_ns() } else { 0 };
  let copy_status = copy_rc_status(rc);
  guard copy_status == ShmCopyStatus.Ok else { return DirectCopyOutcome.Failed, Handle {}, copy_status; }

  var fstat2_ns: i64 = 0;
  let stat1 = verify_shm_backing_size(target.backing_fd, target.end_offset, target.shrink_sealed, tracing, fstat2_ns);
  guard stat1 == ShmCopyStatus.Ok else { return DirectCopyOutcome.Failed, Handle {}, stat1; }

  if tracing {
    state.shm.last_fstat_ns = fstat_ns + fstat2_ns;
    state.shm.last_alloc_ns = 0;
    state.shm.last_pread_ns = copy_end - copy_start;
  }

  let img = finalize_direct_copy(state, surface_handle, owner, target.buf, target.slot_idx, repaired_bytes);
  if repaired_bytes > 0 {
    let committed = live_slot(state.shm_images, img);
    if committed { committed.damage_area = repair; }
  }
  return DirectCopyOutcome.Direct, img, ShmCopyStatus.Ok;
}
