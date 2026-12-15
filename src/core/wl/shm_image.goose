// Compositor-owned ShmImage lifetimes, reference counting, pixel views, and copy accounting.
namespace core;

import ffi;

// Compositor-owned private pixel copy stored either in `state.pixels` or an owned anonymous mmap.
struct ShmImage {
  active: bool = false,
  gen: u32 = 0,
  client: Handle = Handle {},
  format: ShmFormat = ShmFormat.Xrgb8888,
  width: i32 = 0,
  height: i32 = 0,
  stride: i32 = 0,
  pixel_off: i64 = 0,
  mmap_addr: u64 = 0,
  byte_len: i64 = 0,
  ref_count: i32 = 0,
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
  guard state.live_shm_images + state.shm_workers.inflight < lim.max_images else { return false; }
  guard copy_bytes <= lim.max_server_copy_bytes - state.shm.total_copy_bytes else { return false; }

  if is_set(client) && client.slot < wire::MAX_CLIENTS {
    sync_shm_client(state, client.slot, client.gen);
    guard copy_bytes <= lim.max_client_copy_bytes - state.shm.client_copy_bytes[client.slot] else {
      return false;
    }
  }

  return true;
}

// Charges `copy_bytes` against server and per-client live copy byte caps for an in-flight worker copy.
//
// **Parameters**
//
// - `state` — Core state owning SHM accounting.
// - `owner` — Owning client handle (`slot`, `gen`).
// - `copy_bytes` — Positive byte length reserved for the in-flight copy.
fn reserve_shm_copy_quota(state: State&, owner: Handle, copy_bytes: i64) {
  state.shm.total_copy_bytes += copy_bytes;
  if is_set(owner) && owner.slot < wire::MAX_CLIENTS && state.shm.client_gen[owner.slot] == owner.gen {
    state.shm.client_copy_bytes[owner.slot] += copy_bytes;
  }
}

// Releases a previously reserved in-flight byte quota when a worker copy fails or is discarded.
//
// **Parameters**
//
// - `state` — Core state owning SHM accounting.
// - `owner` — Original client handle (`slot`, `gen`) whose reservation is being released.
// - `copy_bytes` — Reserved byte length to release.
fn release_shm_copy_quota(state: State&, owner: Handle, copy_bytes: i64) {
  state.shm.total_copy_bytes -= copy_bytes;
  if is_set(owner) && owner.slot < wire::MAX_CLIENTS && state.shm.client_gen[owner.slot] == owner.gen {
    state.shm.client_copy_bytes[owner.slot] -= copy_bytes;
  }
}

// Commits a completed synchronous `ShmImage` slot backed by `state.pixels` and updates accounting.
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
      mmap_addr: 0,
      byte_len: copy_bytes,
      ref_count: 1,
    },
  );

  reserve_shm_copy_quota(state, owner, copy_bytes);
  state.shm.total_copied_bytes += copy_bytes as u64;

  return img_handle;
}

// Commits a worker-copied `ShmImage` backed by an owned anonymous `mmap` whose quota was already reserved.
//
// **Parameters**
//
// - `state` — Core state owning SHM images.
// - `job` — Completed in-flight job metadata.
// - `mmap_addr` — Owned anonymous mapping address holding `job.byte_len` packed bytes.
//
// **Returns**
//
// Generation-checked `Handle` to the newly committed `ShmImage`.
fn commit_mapped_shm_image(state: State&, job: const ShmInflightJob&, mmap_addr: u64) -> Handle {
  let img_handle = next_handle(state.shm_images, state.free_shm_images);

  commit_slot(
    state.shm_images,
    state.free_shm_images,
    state.live_shm_images,
    ShmImage {
      active: true,
      gen: img_handle.gen,
      client: job.owner,
      format: job.format,
      width: job.width,
      height: job.height,
      stride: job.row_bytes as i32,
      pixel_off: 0,
      mmap_addr: mmap_addr,
      byte_len: job.byte_len,
      ref_count: 1,
    },
  );

  return img_handle;
}

// Appends all tightly packed bytes of a live `ShmImage` into `out` without extra intermediate copies.
//
// **Parameters**
//
// - `state` — Core state owning SHM images and pixel pool.
// - `handle` — Generation-checked `ShmImage` handle.
// - `out` — Destination byte builder receiving packed pixels.
//
// **Returns**
//
// `true` if the image was live and its bytes were appended, `false` otherwise.
fn append_shm_image_bytes(state: State&, handle: Handle, out: u8[>..]&) -> bool {
  let img = live_slot(state.shm_images, handle);
  guard img else { return false; }

  if img.mmap_addr != 0 {
    return ffi::bytes(img.mmap_addr, img.byte_len, out);
  }

  let pixels = state.pixels;
  guard pixels else { return false; }

  out.append(pixels.items[img.pixel_off..img.pixel_off + img.byte_len]);
  return true;
}

// Returns a read-only `PixelView` borrowing the tightly packed bytes of a live `ShmImage`.
// Materializes an `mmap`-backed image into `state.pixels` on demand if a borrowed slice view is requested.
//
// **Parameters**
//
// - `state` — Core state owning SHM images.
// - `handle` — Generation-checked `ShmImage` handle.
//
// **Returns**
//
// Valid `PixelView` with dimensions, format, stride, and bytes, or an empty invalid `PixelView` if stale.
fn view_shm_image(state: State&, handle: Handle) -> PixelView {
  let img = live_slot(state.shm_images, handle);
  guard img else { return PixelView {}; }

  let pixels = state.pixels;
  guard pixels else { return PixelView {}; }

  if img.mmap_addr != 0 {
    let dst = pixels.alloc_slice(img.byte_len);
    let pixel_off = pixels.items.range_index(dst);
    linux::read_mapped(img.mmap_addr, 0, pixels.items[pixel_off], img.byte_len as u64);
    let _ = linux::munmap_anon(img.mmap_addr, img.byte_len as u64);
    img.mmap_addr = 0;
    img.pixel_off = pixel_off;
  }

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
  let img = live_slot(state.shm_images, handle);
  guard img else { return false; }

  img.ref_count += 1;
  return true;
}

// Decrements the reference count of a `ShmImage`, freeing its pixel storage and accounting on last use.
//
// **Parameters**
//
// - `state` — Core state owning SHM images and accounting.
// - `handle` — Generation-checked `ShmImage` handle.
//
// **Returns**
//
// `true` if a live reference was released, `false` if `handle` was stale.
fn release_shm_image(state: State&, handle: Handle) -> bool {
  let img = live_slot(state.shm_images, handle);
  guard img else { return false; }

  let pixels = state.pixels;
  guard pixels else { return false; }

  if img.ref_count > 1 {
    img.ref_count -= 1;
    return true;
  }

  let pixel_off = img.pixel_off;
  let mmap_addr = img.mmap_addr;
  let byte_len = img.byte_len;
  let owner = img.client;
  img.pixel_off = 0;
  img.mmap_addr = 0;
  img.byte_len = 0;
  img.ref_count = 0;

  if mmap_addr != 0 {
    let _ = linux::munmap_anon(mmap_addr, byte_len as u64);
  } else if byte_len > 0 {
    pixels.free_slice(pixels.items[pixel_off..pixel_off + byte_len]);
  }

  release_shm_copy_quota(state, owner, byte_len);

  release_slot(state.shm_images, state.free_shm_images, state.live_shm_images, handle);
  if state.live_shm_images == 0 {
    let _ = pixels.trim();
  }

  return true;
}
