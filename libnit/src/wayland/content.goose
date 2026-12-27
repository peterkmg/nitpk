// Surface content and wl_buffer resources have separate lifetimes.
namespace wayland;

import src.ds.handle;
import src.geom.geom;
import src.platform.os;

// A committed image retains either private SHM pixels or one use of imported storage.
// A surface, a cached commit and each outstanding submission can independently pin this identity.
struct Content {
  imported: ds::Handle = ds::Handle {},
  active: bool = false,
  gen: u32 = 0,
  next_free: i32 = -1,
  client: ds::Handle = ds::Handle {},
  format: ShmFormat = ShmFormat.Xrgb8888,
  width: i32 = 0,
  height: i32 = 0,
  stride: i32 = 0,
  pixel_off: i64 = 0,
  mmap_addr: u64 = 0,
  byte_len: i64 = 0,
  ref_count: i32 = 0,
  direct_slot: i32 = -1,
  direct_opaque: bool = false,
  repaired_bytes: i64 = 0,
  damage_area: geom::Rect = geom::Rect {},
}

// Allocates the next `Content` slot, initializes its live header fields, and returns its handle.
fn insert_content(state: State&, image: Content) -> ds::Handle {
  let img_handle = state.contents.next_handle();
  var entry = image;
  entry.active = true;
  entry.gen = img_handle.gen;
  entry.ref_count = 1;
  state.contents.commit_slot(entry);
  return img_handle;
}

// Increments the reference count of a live compositor-owned `Content`.
//
// **Parameters**
//
// - `state` — Core state owning committed content.
// - `handle` — Generation-checked `Content` handle.
//
// **Returns**
//
// `true` if retained, `false` if `handle` is stale.
fn retain_content(state: State&, handle: ds::Handle) -> bool {
  let img = state.contents.live_slot(handle);
  guard img else { return false; }

  img.ref_count += 1;
  return true;
}

// Decrements the reference count of a `Content`, freeing its pixel storage and accounting on last use.
//
// **Parameters**
//
// - `state` — Core state owning committed content and accounting.
// - `handle` — Generation-checked `Content` handle.
// - `unpin` clears the direct slot in-flight flag when the renderer releases its pin.
//
// **Returns**
//
// `true` if a live reference was released, `false` if `handle` was stale.
fn release_content(state: State&, handle: ds::Handle, unpin: bool = false) -> bool {
  let img = state.contents.live_slot(handle);
  guard img else { return false; }

  if unpin && img.direct_slot >= 0 {
    state.direct_slots.slots[img.direct_slot].in_flight = false;
  }

  let pixels = state.pixels;
  guard pixels else { return false; }

  if img.ref_count > 1 {
    img.ref_count -= 1;
    return true;
  }

  if img.imported.is_set() {
    state.end_use(img.imported);
    state.contents.release_slot(handle);
    return true;
  }

  let pixel_off = img.pixel_off;
  let mmap_addr = img.mmap_addr;
  let direct_slot = img.direct_slot;
  let byte_len = img.byte_len;
  let owner = img.client;

  img.pixel_off = 0;
  img.mmap_addr = 0;
  img.direct_slot = -1;
  img.direct_opaque = false;
  img.repaired_bytes = 0;
  img.damage_area = geom::Rect {};
  img.byte_len = 0;
  img.ref_count = 0;

  if direct_slot >= 0 {
    // renderer owns the underlying staging allocation
    state.release_direct_slot_ref(direct_slot);
  } else if mmap_addr != 0 {
    let _ = platform::munmap_anon(mmap_addr, byte_len as u64);
  } else if byte_len > 0 {
    pixels.free_slice(pixels.items[pixel_off..pixel_off + byte_len]);
  }

  state.release_shm_copy_quota(owner, byte_len);

  state.contents.release_slot(handle);
  if state.contents.live == 0 {
    let _ = pixels.trim();
  }

  return true;
}

// The wire resource holds an SHM backing or a generation-checked DMA-BUF storage slot.
struct ClientBuffer {
  imported: ds::Handle = ds::Handle {},
  active: bool = false,
  gen: u32 = 0,
  next_free: i32 = -1,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  backing: ds::Handle = ds::Handle {},
  offset: i32 = 0,
  width: i32 = 0,
  height: i32 = 0,
  stride: i32 = 0,
  format: ShmFormat = ShmFormat.Xrgb8888,
}

// Releases a `ClientBuffer` slot and drops the wire reference to its storage.
//
// **Parameters**
//
// - `state` — Core state owning client buffers and storage.
// - `handle` — Generation-checked `ClientBuffer` handle.
//
// **Returns**
//
// `true` if the live buffer slot was released.
// `false` if `handle` was stale.
fn release_buffer(state: State&, handle: ds::Handle) -> bool {
  let buffer = state.buffers.live_slot(handle);
  guard buffer else { return false; }

  let backing = buffer.backing;
  buffer.backing = ds::Handle {};

  let imported = buffer.imported;
  state.buffers.release_slot(handle);
  if imported.is_set() {
    let storage = state.dma_storage.live_slot(imported);
    if storage { storage.buffer = ds::Handle {}; }
    state.queue_idle(imported);
  } else {
    state.release_shm_backing(backing);
  }

  return true;
}
