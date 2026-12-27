// Compositor-owned Content lifetimes, reference counting, pixel views, and copy accounting.
namespace wayland;

import ffi;

import src.geom.geom;

// Parameters describing a newly copied direct-staging `Content`.
struct DirectImageDesc {
  owner: ds::Handle = ds::Handle {},
  buf: ClientBuffer = ClientBuffer {},
  row_bytes: i64 = 0,
  copy_bytes: i64 = 0,
  slot_idx: i32 = -1,
  addr: u64 = 0,
  opaque: bool = false,
  repaired_bytes: i64 = 0,
  damage_area: geom::Rect = geom::Rect {},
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
fn can_reserve_copy(state: State&, client: ds::Handle, copy_bytes: i64) -> bool {
  let lim = state.shm.limits;

  guard copy_bytes > 0 else { return false; }
  guard state.contents.live + state.shm_workers.inflight < lim.max_images else { return false; }
  guard copy_bytes <= lim.max_server_copy_bytes - state.shm.total_copy_bytes else { return false; }

  if client.is_set() && client.slot < server::MAX_CLIENTS {
    state.sync_shm_client(client.slot, client.gen);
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
fn reserve_shm_copy_quota(state: State&, owner: ds::Handle, copy_bytes: i64) {
  state.shm.total_copy_bytes += copy_bytes;
  if owner.is_set() && owner.slot < server::MAX_CLIENTS && state.shm.client_gen[owner.slot] == owner.gen {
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
fn release_shm_copy_quota(state: State&, owner: ds::Handle, copy_bytes: i64) {
  state.shm.total_copy_bytes -= copy_bytes;
  if owner.is_set() && owner.slot < server::MAX_CLIENTS && state.shm.client_gen[owner.slot] == owner.gen {
    state.shm.client_copy_bytes[owner.slot] -= copy_bytes;
  }
}

// Reserves copy-byte quota for `owner` and increments global copied-byte accounting.
inline fn charge_shm_copy(state: State&, owner: ds::Handle, copy_bytes: i64) {
  state.reserve_shm_copy_quota(owner, copy_bytes);
  state.shm.total_copied_bytes += copy_bytes as u64;
}

// Decrements the live reference count on a renderer-owned direct staging slot.
inline fn release_direct_slot_ref(state: State&, slot: i32) {
  if slot >= 0 && slot < DIRECT_SLOT_COUNT && state.direct_slots.slots[slot].live_refs > 0 {
    state.direct_slots.slots[slot].live_refs -= 1;
  }
}

// Commits a completed synchronous `Content` slot backed by `state.pixels` and updates accounting.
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
// Generation-checked `Handle` to the newly committed `Content`.
fn commit_shm_image(
  state: State&,
  owner: ds::Handle,
  buf: ClientBuffer,
  row_bytes: i64,
  pixel_off: i64,
  copy_bytes: i64,
) -> ds::Handle {
  let img_handle = state.insert_content(Content {
    client: owner,
    format: buf.format,
    width: buf.width,
    height: buf.height,
    stride: row_bytes as i32,
    pixel_off: pixel_off,
    byte_len: copy_bytes,
    ..
  });

  state.charge_shm_copy(owner, copy_bytes);

  return img_handle;
}

// Commits a worker-copied `Content` backed by an owned anonymous `mmap` whose quota was already reserved.
//
// **Parameters**
//
// - `state` — Core state owning SHM images.
// - `job` — Completed in-flight job metadata.
// - `mmap_addr` — Owned anonymous mapping address holding `job.byte_len` packed bytes.
//
// **Returns**
//
// Generation-checked `Handle` to the newly committed `Content`.
fn commit_mapped_shm_image(state: State&, job: const ShmInflightJob&, mmap_addr: u64) -> ds::Handle {
  return state.insert_content(Content {
    client: job.owner,
    format: job.format,
    width: job.width,
    height: job.height,
    stride: job.row_bytes as i32,
    mmap_addr: mmap_addr,
    byte_len: job.byte_len,
    ..
  });
}

// Commits an in-thread `Content` backed by a renderer-owned direct staging slot.
//
// **Parameters**
//
// - `state` — Core state owning SHM images and accounting.
// - `desc` — Validated buffer metadata, direct slot index, and optional repair geometry.
//
// **Returns**
//
// Generation-checked `Handle` to the newly committed `Content`.
fn commit_direct_shm_image(state: State&, desc: const DirectImageDesc&) -> ds::Handle {
  let img_handle = state.insert_content(Content {
    client: desc.owner,
    format: desc.buf.format,
    width: desc.buf.width,
    height: desc.buf.height,
    stride: desc.row_bytes as i32,
    mmap_addr: desc.addr,
    byte_len: desc.copy_bytes,
    direct_slot: desc.slot_idx,
    direct_opaque: desc.opaque,
    repaired_bytes: desc.repaired_bytes,
    damage_area: desc.damage_area,
    ..
  });

  state.charge_shm_copy(desc.owner, desc.copy_bytes);

  if desc.slot_idx >= 0 && desc.slot_idx < DIRECT_SLOT_COUNT {
    state.direct_slots.slots[desc.slot_idx].live_refs += 1;
  }

  return img_handle;
}

// Appends all tightly packed bytes of a live `Content` into `out` without extra intermediate copies.
//
// **Parameters**
//
// - `state` — Core state owning SHM images and pixel pool.
// - `handle` — Generation-checked `Content` handle.
// - `out` — Destination byte builder receiving packed pixels.
//
// **Returns**
//
// `true` if the image was live and its bytes were appended, `false` otherwise.
fn append_shm_image_bytes(state: State&, handle: ds::Handle, out: u8[>..]&) -> bool {
  let img = state.contents.live_slot(handle);
  guard img && !img.imported.is_set() else { return false; }

  if img.mmap_addr != 0 {
    return ffi::bytes(img.mmap_addr, img.byte_len, out);
  }

  let pixels = state.pixels;
  guard pixels else { return false; }

  out.append(pixels.items[img.pixel_off..img.pixel_off + img.byte_len]);

  return true;
}

// Returns a read-only `PixelView` borrowing the tightly packed bytes of a live `Content`.
// Materializes an `mmap`-backed image into `state.pixels` on demand if a borrowed slice view is requested.
//
// **Parameters**
//
// - `state` — Core state owning SHM images.
// - `handle` — Generation-checked `Content` handle.
//
// **Returns**
//
// Valid `PixelView` with dimensions, format, stride, and bytes, or an empty invalid `PixelView` if stale.
fn view_shm_image(state: State&, handle: ds::Handle) -> PixelView {
  let img = state.contents.live_slot(handle);
  guard img && !img.imported.is_set() else { return PixelView {}; }

  let pixels = state.pixels;
  guard pixels else { return PixelView {}; }

  if img.mmap_addr != 0 {
    let dst = pixels.alloc_slice(img.byte_len);
    let pixel_off = pixels.items.range_index(dst);

    platform::read_mapped(img.mmap_addr, 0, pixels.items[pixel_off], img.byte_len as u64);

    let prev_slot = img.direct_slot;
    if prev_slot < 0 {
      let _ = platform::munmap_anon(img.mmap_addr, img.byte_len as u64);
    } else {
      state.release_direct_slot_ref(prev_slot);
    }

    img.mmap_addr = 0;
    img.direct_slot = -1;
    img.direct_opaque = false;
    img.repaired_bytes = 0;
    img.damage_area = geom::Rect {};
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

// Materializes any surviving live `Content` referencing a renderer-owned direct staging slot
// before the renderer unmaps those staging buffers.
//
// **Parameters**
//
// - `state` — Core state owning live SHM images and direct slot descriptors.
fn detach_direct_shm_images(state: State&) {
  for i in state.contents.items.len {
    if !state.contents.items[i].active || state.contents.items[i].direct_slot < 0 { continue; }

    let handle = ds::Handle { slot: i as i32, gen: state.contents.items[i].gen };

    if state.pixels {
      let _ = state.view_shm_image(handle);
    } else {
      state.contents.items[i].mmap_addr = 0;
      state.contents.items[i].direct_slot = -1;
      state.contents.items[i].direct_opaque = false;
      state.contents.items[i].damage_area = geom::Rect {};
    }
  }
}
