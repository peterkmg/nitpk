// Bounded positional-read private pixel copy and compositor-owned ShmImage lifetimes.
namespace core;

// Outcome of copying a validated SHM wl_buffer into compositor-owned private pixel storage.
enum ShmCopyStatus {
  Ok,
  InvalidBuffer,
  OutOfRange,
  LimitExceeded,
  BackingTruncated,
  ReadError,
}

// Compositor-owned private pixel copy stored in an external slice_pool<u8>, independent of client FDs.
struct ShmImage {
  active: bool = false,
  gen: u32 = 0,
  client: Handle = Handle {},
  format: ShmFormat = ShmFormat.Xrgb8888,
  width: i32 = 0,
  height: i32 = 0,
  stride: i32 = 0,
  pixel_off: i64 = 0,
  byte_len: i64 = 0,
  ref_count: i32 = 0,
}

// Borrowed read-only view of a compositor-owned private pixel copy.
struct PixelView {
  valid: bool = false,
  format: ShmFormat = ShmFormat.Xrgb8888,
  width: i32 = 0,
  height: i32 = 0,
  stride: i32 = 0,
  bytes: const u8[:] = ""[..0],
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
fn read_exact_at<ReadAt>(fd: i32, dst: u8[:], file_offset: i64) -> ShmCopyStatus {
  var done: i64 = 0;

  while done < dst.len {
    let n = ReadAt(fd, dst[done..], file_offset + done);
    if n > 0 {
      guard n <= dst.len - done else { return ShmCopyStatus.ReadError; }
      done += n;
    } else if n == 0 {
      return ShmCopyStatus.BackingTruncated;
    } else {
      return ShmCopyStatus.ReadError;
    }
  }

  return ShmCopyStatus.Ok;
}

// Checks whether a private pixel copy of `copy_bytes` fits within per-client and server copy limits.
//
// **Parameters**
//
// - `state` — Core state owning SHM limits and live copy byte counters.
// - `client` — Creating client handle (`slot`, `gen`).
// - `copy_bytes` — Tightly packed private pixel byte count to reserve.
//
// **Returns**
//
// `true` if image count and per-client and server copy byte limits permit the allocation.
// `false` otherwise.
fn can_reserve_copy(state: State&, client: Handle, copy_bytes: i64) -> bool {
  let lim = state.shm.limits;

  guard copy_bytes > 0 else { return false; }
  guard state.live_shm_images < lim.max_images else { return false; }
  guard copy_bytes <= lim.max_server_copy_bytes - state.shm.total_copy_bytes else { return false; }

  if is_set(client) && client.slot < wire::MAX_CLIENTS {
    sync_shm_client(state, client.slot, client.gen);
    guard copy_bytes <= lim.max_client_copy_bytes - state.shm.client_copy_bytes[client.slot] else {
      return false;
    }
  }

  return true;
}

// Reads all pixel rows described by `buf` from `fd` into tightly packed destination `dst`.
// Uses a single contiguous read when `buf.stride == row_bytes` and row-by-row reads when padded.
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
fn copy_shm_pixels_with<ReadAt>(fd: i32, dst: u8[:], buf: ShmBuffer, row_bytes: i64) -> ShmCopyStatus {
  if buf.stride == row_bytes {
    return read_exact_at(fd, dst, buf.offset, ReadAt);
  }

  for y in buf.height as i64 {
    let dst_off = y * row_bytes;
    let src_off = buf.offset + y * buf.stride;
    let status = read_exact_at(fd, dst[dst_off..dst_off + row_bytes], src_off, ReadAt);
    guard status == ShmCopyStatus.Ok else { return status; }
  }

  return ShmCopyStatus.Ok;
}

// Commits a completed `ShmImage` slot and updates per-client and server copy byte accounting.
//
// **Parameters**
//
// - `state` — Core state owning SHM images and accounting.
// - `owner` — Creating client handle (`slot`, `gen`), or unset if unattributed.
// - `buf` — Source buffer metadata providing format and dimensions.
// - `row_bytes` — Tightly packed row stride in bytes (`width * 4`).
// - `pixel_off` — Starting offset in the external `slice_pool<u8>`.
// - `copy_bytes` — Total tightly packed byte length of the copied image.
//
// **Returns**
//
// Generation-checked `Handle` to the newly committed `ShmImage`.
fn commit_shm_image(
  state: State&,
  owner: Handle,
  buf: ShmBuffer,
  row_bytes: i64,
  pixel_off: i64,
  copy_bytes: i64,
) -> Handle {
  let img_handle = next_handle(state.shm_images, state.free_shm_images);
  commit_slot(
    state.shm_images,
    state.free_shm_images,
    state.live_shm_images,
    ShmImage {
      active: true,
      gen: img_handle.gen,
      client: owner,
      format: buf.format,
      width: buf.width,
      height: buf.height,
      stride: row_bytes as i32,
      pixel_off: pixel_off,
      byte_len: copy_bytes,
      ref_count: 1,
    },
  );

  state.shm.total_copy_bytes += copy_bytes;
  state.shm.total_copied_bytes += copy_bytes as u64;
  if is_set(owner) && owner.slot < wire::MAX_CLIENTS {
    state.shm.client_copy_bytes[owner.slot] += copy_bytes;
  }

  return img_handle;
}

// Copies `buffer_handle` into a tightly packed compositor-owned `ShmImage` using `ReadAt`.
// Rolls back the temporary pixel slice on any failure so a partial image is never exposed.
//
// **Parameters**
//
// - `state` — Core state owning SHM buffers, backings, images, and accounting.
// - `pixels` — Shared byte slice pool storing owned private pixel data.
// - `buffer_handle` — Generation-checked `ShmBuffer` handle to copy from.
// - `client_gen` — Live generation counter of the owning client (`0` if unattributed).
// - `ReadAt` — Positional reader invoked for each contiguous or per-row read.
//
// **Returns**
//
// `(image_handle, ShmCopyStatus.Ok)` on a complete private copy.
// `(Handle {}, error_status)` if the buffer is stale, truncated, over limit, or unreadable.
fn copy_shm_buffer_with<ReadAt>(
  state: State&,
  pixels: slice_pool<u8>&,
  buffer_handle: Handle,
  client_gen: u32,
) -> Handle, ShmCopyStatus {
  guard is_live(state.shm_buffers, buffer_handle) else { return Handle {}, ShmCopyStatus.InvalidBuffer; }

  let buf = state.shm_buffers[buffer_handle.slot];
  guard is_live(state.shm_backings, buf.backing) else { return Handle {}, ShmCopyStatus.InvalidBuffer; }

  let backing = state.shm_backings[buf.backing.slot];
  guard backing.fd >= 0 else { return Handle {}, ShmCopyStatus.InvalidBuffer; }

  let end_offset, layout_ok = validate_shm_layout(buf.offset, buf.width, buf.height, buf.stride, backing.size);
  guard layout_ok else { return Handle {}, ShmCopyStatus.OutOfRange; }

  let row_bytes: i64 = buf.width * SHM_BYTES_PER_PIXEL;
  let copy_bytes = row_bytes * buf.height;
  let owner = if buf.client_slot >= 0 && client_gen != 0 {
    make_handle(buf.client_slot, client_gen)
  } else {
    Handle {}
  };

  guard can_reserve_copy(state, owner, copy_bytes) else { return Handle {}, ShmCopyStatus.LimitExceeded; }

  // detect backing shrink before allocating pixel storage
  var status = linux::FileStatus {};
  guard linux::fstat(backing.fd, status) == 0 && (status.mode & linux::FILE_TYPE) == linux::REGULAR_FILE else {
    return Handle {}, ShmCopyStatus.ReadError;
  }
  guard status.size >= end_offset else { return Handle {}, ShmCopyStatus.BackingTruncated; }

  let dst = pixels.alloc_slice(copy_bytes);
  let pixel_off = pixels.items.range_index(dst);
  var committed = false;
  defer if !committed {
    pixels.free_slice(pixels.items[pixel_off..pixel_off + copy_bytes]);
    if state.live_shm_images == 0 {
      let _ = pixels.trim();
    }
  }

  let read_status = copy_shm_pixels_with(
    backing.fd,
    pixels.items[pixel_off..pixel_off + copy_bytes],
    buf,
    row_bytes,
    ReadAt,
  );
  guard read_status == ShmCopyStatus.Ok else { return Handle {}, read_status; }

  let img_handle = commit_shm_image(state, owner, buf, row_bytes, pixel_off, copy_bytes);
  committed = true;
  return img_handle, ShmCopyStatus.Ok;
}

// Copies `buffer_handle` into compositor-owned private pixel storage using `linux::pread_once`.
//
// **Parameters**
//
// - `state` — Core state owning SHM buffers, backings, images, and accounting.
// - `pixels` — Shared byte slice pool storing owned private pixel data.
// - `buffer_handle` — Generation-checked `ShmBuffer` handle to copy from.
// - `client_gen` — Live generation counter of the owning client (`0` if unattributed).
//
// **Returns**
//
// `(image_handle, ShmCopyStatus.Ok)` on success, or `(Handle {}, error_status)` on failure.
fn copy_shm_buffer(
  state: State&,
  pixels: slice_pool<u8>&,
  buffer_handle: Handle,
  client_gen: u32,
) -> Handle, ShmCopyStatus {
  let img_handle, status = copy_shm_buffer_with(state, pixels, buffer_handle, client_gen) {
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
  guard status != ShmCopyStatus.Ok && is_live(state.shm_buffers, buffer_handle);

  let buf = state.shm_buffers[buffer_handle.slot];
  guard buf.client_slot >= 0 && buf.client_slot < srv.clients.len && srv.clients[buf.client_slot].active;

  let target_id = if wire::lookup_object(srv, buf.client_slot, buf.object_id) {
    buf.object_id
  } else {
    wire::DISPLAY_ID
  };

  match status {
    BackingTruncated => wire::post_error(
      srv,
      tx,
      buf.client_slot,
      target_id,
      wl::SHM_ERROR_INVALID_FD,
      "shm backing file truncated during read",
    ),
    ReadError => wire::post_error(
      srv,
      tx,
      buf.client_slot,
      target_id,
      wl::SHM_ERROR_INVALID_FD,
      "shm backing read failed",
    ),
    LimitExceeded => wire::post_error(
      srv,
      tx,
      buf.client_slot,
      wire::DISPLAY_ID,
      wl::DISPLAY_ERROR_NO_MEMORY,
      "shm copy memory limit exceeded",
    ),
    OutOfRange => wire::post_error(
      srv,
      tx,
      buf.client_slot,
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
  guard is_live(state.shm_buffers, buffer_handle) else { return false; }

  let buf = state.shm_buffers[buffer_handle.slot];
  guard buf.client_slot >= 0 && buf.client_slot < srv.clients.len else { return false; }
  guard srv.clients[buf.client_slot].active && !srv.clients[buf.client_slot].closing else { return false; }
  guard wire::lookup_object(srv, buf.client_slot, buf.object_id) else { return false; }

  wl::send_buffer_release(srv.out_buf, buf.object_id);
  wire::queue_events(srv, tx, buf.client_slot);

  return true;
}

// Returns a read-only `PixelView` borrowing the tightly packed bytes of a live `ShmImage`.
//
// **Parameters**
//
// - `state` — Core state owning SHM images.
// - `pixels` — Shared byte slice pool backing private pixel copies.
// - `handle` — Generation-checked `ShmImage` handle.
//
// **Returns**
//
// Valid `PixelView` with dimensions, format, stride, and bytes, or an empty invalid `PixelView` if stale.
fn view_shm_image(state: State&, pixels: slice_pool<u8>&, handle: Handle) -> PixelView {
  guard is_live(state.shm_images, handle) else { return PixelView {}; }

  let img = state.shm_images[handle.slot];
  return PixelView {
    valid: true,
    format: img.format,
    width: img.width,
    height: img.height,
    stride: img.stride,
    bytes: pixels.items[img.pixel_off..img.pixel_off + img.byte_len],
  };
}

// Increments the reference count of a live compositor-owned `ShmImage`.
//
// **Parameters**
//
// - `state` — Core state owning SHM images.
// - `handle` — Generation-checked `ShmImage` handle.
//
// **Returns**
//
// `true` if retained, `false` if `handle` is stale.
fn retain_shm_image(state: State&, handle: Handle) -> bool {
  guard is_live(state.shm_images, handle) else { return false; }

  state.shm_images[handle.slot].ref_count += 1;
  return true;
}

// Decrements the reference count of a `ShmImage`, freeing its pixel storage and accounting on last use.
//
// **Parameters**
//
// - `state` — Core state owning SHM images and accounting.
// - `pixels` — Shared byte slice pool backing private pixel copies.
// - `handle` — Generation-checked `ShmImage` handle.
//
// **Returns**
//
// `true` if a live reference was released, `false` if `handle` was stale.
fn release_shm_image(state: State&, pixels: slice_pool<u8>&, handle: Handle) -> bool {
  guard is_live(state.shm_images, handle) else { return false; }

  let img .= state.shm_images[handle.slot];
  if img.ref_count > 1 {
    img.ref_count -= 1;
    return true;
  }

  let pixel_off = img.pixel_off;
  let byte_len = img.byte_len;
  let owner = img.client;
  img.pixel_off = 0;
  img.byte_len = 0;
  img.ref_count = 0;

  if byte_len > 0 {
    pixels.free_slice(pixels.items[pixel_off..pixel_off + byte_len]);
  }

  state.shm.total_copy_bytes -= byte_len;
  if is_set(owner) && owner.slot < wire::MAX_CLIENTS && state.shm.client_gen[owner.slot] == owner.gen {
    state.shm.client_copy_bytes[owner.slot] -= byte_len;
  }

  release_slot(state.shm_images, state.free_shm_images, state.live_shm_images, handle);
  if state.live_shm_images == 0 {
    let _ = pixels.trim();
  }

  return true;
}
