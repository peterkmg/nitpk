// Bounded positional-read private pixel copying, error reporting, and wl_buffer.release.
namespace core;

import os;

import src.log.log;

// Outcome of copying a validated SHM wl_buffer into compositor-owned private pixel storage.
enum ShmCopyStatus {
  Ok,
  InvalidBuffer,
  OutOfRange,
  LimitExceeded,
  BackingTruncated,
  ReadError,
}

// Reads `dst.len` bytes starting at `file_offset` via `ReadAt`, retrying short reads and
// rejecting premature EOF or read errors without exposing partial data.
//
// **Parameters**
//
// - `fd` — Readable regular backing file descriptor.
// - `dst` — Tightly packed destination slice.
// - `file_offset` — Starting byte offset in `fd`.
// - `ReadAt` — Positional read function `(fd, dst_chunk, offset) -> bytes_read_or_neg1`.
//
// **Returns**
//
// `ShmCopyStatus.Ok` when every byte of `dst` was read.
// `ShmCopyStatus.BackingTruncated` if EOF (`0`) occurred before `dst` filled.
// `ShmCopyStatus.ReadError` if `ReadAt` failed or returned an out-of-range length.
checkfree fn read_exact_at<ReadAt>(fd: i32, dst: u8[:], file_offset: i64) -> ShmCopyStatus {
  var rem = dst;
  var off = file_offset;

  while rem.len > 0 {
    let n = ReadAt(fd, rem, off);
    if n > 0 {
      guard n <= rem.len else { return ShmCopyStatus.ReadError; }
      rem = rem[n..];
      off += n;
    } else if n == 0 {
      return ShmCopyStatus.BackingTruncated;
    } else {
      return ShmCopyStatus.ReadError;
    }
  }

  return ShmCopyStatus.Ok;
}

// Reads short padded rows in strips, omitting the final gap of each strip.
//
// **Parameters**
//
// - `fd` — Readable SHM backing descriptor.
// - `dst` — Tightly packed private pixels.
// - `buf` — Validated layout with a short, positive stride.
// - `row_bytes` — Visible bytes in one row.
// - `ReadAt` — Positional reader for each strip and short-read retry.
//
// **Returns**
//
// `Ok` after copying every visible byte, `BackingTruncated` on EOF, or `ReadError`
// for a failed read or invalid strip bounds.
fn read_shm_strips<ReadAt>(fd: i32, dst: u8[:], buf: ShmBuffer, row_bytes: i64) -> ShmCopyStatus {
  var strip: u8[8192] = [0; 8192];
  let stride = buf.stride as i64;
  guard stride > 0 && stride <= strip.len && row_bytes > 0 else { return ShmCopyStatus.ReadError; }

  let capacity = strip.len / stride;
  var remaining = buf.height as i64;
  var src_off = buf.offset as i64;
  var packed = dst;

  while remaining > 0 {
    let rows = if remaining < capacity { remaining } else { capacity };
    let span = (rows - 1) * stride + row_bytes;
    guard span > 0 && span <= strip.len else { return ShmCopyStatus.ReadError; }

    let status = read_exact_at(fd, strip[..span], src_off, ReadAt);
    guard status == ShmCopyStatus.Ok else { return status; }

    var source = strip[..];

    for _ in rows {
      guard packed.len >= row_bytes && source.len >= stride && stride >= row_bytes else {
        return ShmCopyStatus.ReadError;
      }

      packed[..row_bytes].move_from(source[..row_bytes]);
      source = source[stride..];
      packed = packed[row_bytes..];
    }

    remaining -= rows;
    src_off += rows * stride;
  }

  return ShmCopyStatus.Ok;
}

// Reads all pixel rows described by `buf` from `fd` into tightly packed destination `dst`.
// Reads packed pixels directly, grouping short padded rows with at most 2× read amplification.
//
// **Parameters**
//
// - `fd` — Readable regular backing file descriptor.
// - `dst` — Tightly packed destination slice (`width * 4 * height` bytes).
// - `buf` — Validated buffer layout metadata.
// - `row_bytes` — Active pixel bytes per row (`width * 4`).
// - `ReadAt` — Positional reader invoked for each chunk.
//
// **Returns**
//
// `ShmCopyStatus.Ok`, `BackingTruncated`, or `ReadError`.
checkfree fn copy_shm_pixels_with<ReadAt>(fd: i32, dst: u8[:], buf: ShmBuffer, row_bytes: i64) -> ShmCopyStatus {
  if buf.stride == row_bytes {
    return read_exact_at(fd, dst, buf.offset, ReadAt);
  }

  guard row_bytes > 0 else { return ShmCopyStatus.ReadError; }

  // avoid a second copy for wide rows and skip gaps larger than the visible row
  if buf.stride > row_bytes && buf.stride <= 256 && buf.stride <= 2 * row_bytes && buf.height > 1 {
    return read_shm_strips(fd, dst, buf, row_bytes, ReadAt);
  }

  var rem = dst;
  var src_off: i64 = buf.offset;

  for _ in buf.height as i64 {
    guard rem.len >= row_bytes else { return ShmCopyStatus.ReadError; }

    let status = read_exact_at(fd, rem[..row_bytes], src_off, ReadAt);
    guard status == ShmCopyStatus.Ok else { return status; }

    rem = rem[row_bytes..];
    src_off += buf.stride;
  }

  return ShmCopyStatus.Ok;
}

// Verifies that an SHM backing FD is still a regular file large enough for `end_offset`,
// recording the `fstat` duration when frame tracing is active.
//
// **Parameters**
//
// - `fd` — Backing file descriptor.
// - `end_offset` — Required minimum byte length.
// - `shrink_sealed` — Whether kernel `F_SEAL_SHRINK` already proves size cannot shrink.
// - `tracing` — Whether to time `linux::fstat`.
// - `fstat_ns` — Receives elapsed nanoseconds when `tracing` is `true`.
//
// **Returns**
//
// `ShmCopyStatus.Ok`, `ReadError`, or `BackingTruncated`.
fn verify_shm_backing_size(
  fd: i32,
  end_offset: i64,
  shrink_sealed: bool,
  tracing: bool,
  fstat_ns: i64&,
) -> ShmCopyStatus {
  if shrink_sealed { return ShmCopyStatus.Ok; }

  let start = if tracing { clock_ns() } else { 0 };
  var status = linux::FileStatus {};
  guard linux::fstat(fd, status) == 0 && (status.mode & linux::FILE_TYPE) == linux::REGULAR_FILE else {
    return ShmCopyStatus.ReadError;
  }
  guard status.size >= end_offset else { return ShmCopyStatus.BackingTruncated; }
  if tracing { fstat_ns = clock_ns() - start; }
  return ShmCopyStatus.Ok;
}

// Copies `buffer_handle` into a tightly packed compositor-owned `ShmImage` using `ReadAt`.
// Rolls back the temporary pixel slice on any failure so a partial image is never exposed.
//
// **Parameters**
//
// - `state` — Core state owning SHM buffers, backings, images, and accounting.
// - `buffer_handle` — Generation-checked `ShmBuffer` handle to copy from.
// - `client_gen` — Live generation counter of the owning client (`0` if unattributed).
// - `ReadAt` — Positional reader invoked for each contiguous, strip or per-row read.
//
// **Returns**
//
// `(image_handle, ShmCopyStatus.Ok)` on a complete private copy.
// `(Handle {}, error_status)` if the buffer is stale, truncated, over limit, or unreadable.
fn copy_shm_buffer_with<ReadAt>(
  state: State&,
  buffer_handle: Handle,
  client_gen: u32,
) -> Handle, ShmCopyStatus {
  let buf_entry = live_slot(state.shm_buffers, buffer_handle);
  guard buf_entry else { return Handle {}, ShmCopyStatus.InvalidBuffer; }

  let buf = buf_entry;
  let backing = live_slot(state.shm_backings, buf.backing);
  guard backing else { return Handle {}, ShmCopyStatus.InvalidBuffer; }

  guard backing.fd >= 0 else { return Handle {}, ShmCopyStatus.InvalidBuffer; }

  let backing_fd = backing.fd;
  let backing_size = backing.size;
  let end_offset, layout_ok = validate_shm_layout(buf.offset, buf.width, buf.height, buf.stride, backing_size);
  guard layout_ok else { return Handle {}, ShmCopyStatus.OutOfRange; }

  let row_bytes: i64 = buf.width * SHM_BYTES_PER_PIXEL;
  let copy_bytes = row_bytes * buf.height;
  let owner = if buf.client_slot >= 0 && client_gen != 0 {
    make_handle(buf.client_slot, client_gen)
  } else {
    Handle {}
  };

  guard can_reserve_copy(state, owner, copy_bytes) else { return Handle {}, ShmCopyStatus.LimitExceeded; }

  // detect backing shrink before allocating pixel storage unless kernel shrink sealing proves size
  let tracing = log::frame_trace_enabled();
  var fstat_ns: i64 = 0;
  let stat_status = verify_shm_backing_size(backing_fd, end_offset, backing.shrink_sealed, tracing, fstat_ns);
  guard stat_status == ShmCopyStatus.Ok else { return Handle {}, stat_status; }

  let pixels = state.pixels;
  guard pixels else { return Handle {}, ShmCopyStatus.LimitExceeded; }

  let alloc_start = if tracing { clock_ns() } else { 0 };
  let dst = pixels.alloc_slice(copy_bytes);
  let alloc_end = if tracing { clock_ns() } else { 0 };
  let pixel_off = pixels.items.range_index(dst);
  var committed = false;
  defer if !committed {
    pixels.free_slice(pixels.items[pixel_off..pixel_off + copy_bytes]);
    if state.live_shm_images == 0 {
      let _ = pixels.trim();
    }
  }

  let pread_start = if tracing { clock_ns() } else { 0 };
  let read_status = copy_shm_pixels_with(
    backing_fd,
    pixels.items[pixel_off..pixel_off + copy_bytes],
    buf,
    row_bytes,
    ReadAt,
  );
  let pread_end = if tracing { clock_ns() } else { 0 };

  // defer frees the provisional pixel slice whenever reading fails before commit
  guard read_status == ShmCopyStatus.Ok else { return Handle {}, read_status; }

  if tracing {
    state.shm.last_fstat_ns = fstat_ns;
    state.shm.last_alloc_ns = alloc_end - alloc_start;
    state.shm.last_pread_ns = pread_end - pread_start;
  }

  let img_handle = commit_shm_image(state, owner, buf, row_bytes, pixel_off, copy_bytes);
  committed = true;
  return img_handle, ShmCopyStatus.Ok;
}

// Copies `buffer_handle` into compositor-owned private pixel storage using `linux::pread_once`.
//
// **Parameters**
//
// - `state` — Core state owning SHM buffers, backings, images, and accounting.
// - `buffer_handle` — Generation-checked `ShmBuffer` handle to copy from.
// - `client_gen` — Live generation counter of the owning client (`0` if unattributed).
//
// **Returns**
//
// `(image_handle, ShmCopyStatus.Ok)` on success, or `(Handle {}, error_status)` on failure.
fn copy_shm_buffer(
  state: State&,
  buffer_handle: Handle,
  client_gen: u32,
) -> Handle, ShmCopyStatus {
  let img_handle, status = copy_shm_buffer_with(state, buffer_handle, client_gen) {
    fd,
    dst,
    offset => linux::pread_once(fd, dst, offset)
  };
  return img_handle, status;
}

// Posts the `wl_shm` v1 protocol error corresponding to a failed buffer copy onto the offending client.
//
// **Parameters**
//
// - `srv` — Wire server owning client slots and fatal error delivery.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning SHM buffer metadata.
// - `buffer_handle` — Buffer whose copy failed.
// - `status` — Non-`Ok` copy status to report.
fn post_shm_copy_error(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  buffer_handle: Handle,
  status: ShmCopyStatus,
) {
  guard status != ShmCopyStatus.Ok;

  let buf = live_slot(state.shm_buffers, buffer_handle);
  guard buf;

  let client_slot = buf.client_slot;
  let object_id = buf.object_id;
  guard client_slot >= 0 && client_slot < srv.clients.len && srv.clients[client_slot].active;

  let target_id = if wire::lookup_object(srv, client_slot, object_id) {
    object_id
  } else {
    wire::DISPLAY_ID
  };

  match status {
    BackingTruncated => wire::post_error(
      srv,
      tx,
      client_slot,
      target_id,
      wl::SHM_ERROR_INVALID_FD,
      "shm backing file truncated during read",
    ),

    ReadError => wire::post_error(
      srv,
      tx,
      client_slot,
      target_id,
      wl::SHM_ERROR_INVALID_FD,
      "shm backing read failed",
    ),

    LimitExceeded => wire::post_error(
      srv,
      tx,
      client_slot,
      wire::DISPLAY_ID,
      wl::DISPLAY_ERROR_NO_MEMORY,
      "shm copy memory limit exceeded",
    ),

    OutOfRange => wire::post_error(
      srv,
      tx,
      client_slot,
      target_id,
      wl::SHM_ERROR_INVALID_STRIDE,
      "shm buffer layout out of range",
    ),

    Ok,
    InvalidBuffer => {},
  }
}

// Sends `wl_buffer.release` to a live client if `buffer_handle` is still bound on the wire.
//
// **Parameters**
//
// - `srv` — Wire server owning client slots and object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning SHM buffers.
// - `buffer_handle` — Generation-checked `ShmBuffer` handle to release on the wire.
//
// **Returns**
//
// `true` if `wl_buffer.release` was queued on the live client.
// `false` if the buffer or client is no longer live.
fn send_shm_buffer_release(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  buffer_handle: Handle,
) -> bool {
  let buf = live_slot(state.shm_buffers, buffer_handle);
  guard buf else { return false; }

  let client_slot = buf.client_slot;
  let object_id = buf.object_id;
  guard client_slot >= 0 && client_slot < srv.clients.len else { return false; }
  guard srv.clients[client_slot].active && !srv.clients[client_slot].closing else { return false; }
  guard wire::lookup_object(srv, client_slot, object_id) else { return false; }

  wl::send_buffer_release(srv.out_buf, object_id);
  wire::queue_events(srv, tx, client_slot);

  return true;
}
