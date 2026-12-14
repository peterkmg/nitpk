// Compositor-owned ShmImage lifetimes, reference counting, pixel views, and copy accounting.
namespace core;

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

// Returns a read-only `PixelView` borrowing the tightly packed bytes of a live `ShmImage`.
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
  guard is_live(state.shm_images, handle) else { return PixelView {}; }

  let pixels = state.pixels;
  guard pixels else { return PixelView {}; }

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
// - `handle` — Generation-checked `ShmImage` handle.
//
// **Returns**
//
// `true` if a live reference was released, `false` if `handle` was stale.
fn release_shm_image(state: State&, handle: Handle) -> bool {
  guard is_live(state.shm_images, handle) else { return false; }

  let pixels = state.pixels;
  guard pixels else { return false; }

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
