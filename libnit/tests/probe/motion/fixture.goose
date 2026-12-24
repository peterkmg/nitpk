// Fixed-size XRGB8888 square workload with two independent SHM ranges.
namespace motion;

import std;

namespace client = probe_client;

const WIDTH: i32 = 1280;
const HEIGHT: i32 = 720;
const SIDE: i32 = 64;
const TOP: i32 = (HEIGHT - SIDE) / 2;
const STEP: i32 = 8;
const STRIDE: i32 = WIDTH * 4;
const SIZE: i32 = STRIDE * HEIGHT;
const BACKGROUND: u8 = 0x22;
const SQUARE: u8 = 0xee;

// One range remains busy until its own wl_buffer.release.
struct Buffer {
  id: u32 = 0,
  busy: bool = false,
}

// The scratch band always describes the last surface commit, independent of buffer age.
root struct Fixture {
  buffers: Buffer[2] = default<Buffer[2]>(),
  band: u8[>..] = [],
  x: i32 = -1,
  step: i32 = STEP,
  next_slot: i64 = 0,
}

// Initializes both buffers before sharing a duplicate descriptor with the compositor.
//
// **Parameters**
//
// - `c` — Connected client.
// - `fixture` — Fresh motion fixture.
// - `shm` — Bound wl_shm v1 object.
// - `fd` — Borrowed writable memfd.
//
// **Returns**
//
// True when both buffers are staged, false on storage or request failure.
fn create_buffers(c: client::Client&, fixture: Fixture&, shm: u32, fd: i32) -> bool {
  guard linux::ftruncate(fd, 2 * SIZE) == 0 else { return false; }
  fixture.band.resize(STRIDE * SIDE, BACKGROUND);
  var offset: i64 = 0;
  while offset < 2 * SIZE {
    let count = min(fixture.band.len, 2 * SIZE - offset);
    guard platform::pwrite_all(fd, fixture.band[..count], offset) else { return false; }
    offset += count;
  }

  let pool = c.allocate_id();
  let copy = linux::dup_fd_cloexec(fd, 0);
  guard wl_req::req_shm_create_pool(c.tx, c.tx_fds, shm, pool, copy, 2 * SIZE) else { return false; }

  for &buffer, slot in fixture.buffers {
    buffer.id = c.allocate_id();
    guard wl_req::req_shm_pool_create_buffer(
      c.tx,
      pool,
      buffer.id,
      (slot * SIZE) as i32,
      WIDTH,
      HEIGHT,
      STRIDE,
      wl::SHM_FORMAT_XRGB8888,
    ) else { return false; }
  }
  return wl_req::req_shm_pool_destroy(c.tx, pool);
}

// Alternates storage when possible and skips buffers still in use.
//
// **Parameters**
//
// - `fixture` — Current buffer ownership.
//
// **Returns**
//
// Writable slot, or -1 when both releases are pending.
fn free_slot(fixture: Fixture&) -> i64 {
  let slot = fixture.next_slot;
  if !fixture.buffers[slot].busy { return slot; }
  if !fixture.buffers[1 - slot].busy { return 1 - slot; }
  return -1;
}

// Draws a complete band into released storage and damages the change from the last commit.
//
// **Parameters**
//
// - `c` — Client with one configured surface.
// - `fixture` — Motion state and scratch storage.
// - `fd` — Backing file for both ranges.
//
// **Returns**
//
// True after staging the attach and damage, false on backpressure or a failed write.
fn draw(c: client::Client&, fixture: Fixture&, fd: i32) -> bool {
  let slot = fixture.free_slot();
  guard slot >= 0 else { return false; }

  let prev = fixture.x;
  if prev == WIDTH - SIDE || (prev == 0 && fixture.step < 0) {
    fixture.step = -fixture.step;
  }
  let x = if prev < 0 { 0 } else { prev + fixture.step };
  for row in SIDE {
    let base = row * STRIDE;
    if prev >= 0 {
      let start = base + prev * 4;
      fill(fixture.band[start..start + SIDE * 4], BACKGROUND);
    }
    let start = base + x * 4;
    fill(fixture.band[start..start + SIDE * 4], SQUARE);
  }
  guard platform::pwrite_all(fd, fixture.band, slot * SIZE + TOP * STRIDE) else { return false; }

  let surface = c.surfaces[0].wl_id;
  wl_req::req_surface_attach(c.tx, surface, fixture.buffers[slot].id, 0, 0);
  if prev < 0 {
    wl_req::req_surface_damage(c.tx, surface, 0, 0, WIDTH, HEIGHT);
  } else {
    wl_req::req_surface_damage(c.tx, surface, prev, TOP, SIDE, SIDE);
    wl_req::req_surface_damage(c.tx, surface, x, TOP, SIDE, SIDE);
  }
  fixture.buffers[slot].busy = true;
  fixture.next_slot = 1 - slot;
  fixture.x = x;
  return true;
}
