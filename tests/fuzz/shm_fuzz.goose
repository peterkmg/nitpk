// Fuzz targets for wl_shm layout math, pool/copy accounting limits, and padded/truncated pixel copies.
namespace shm_fuzz;

import binary;
import slice_pool;

import goosetest;
import native.linux;
import src.core.dispatch;
import src.core.state;
import src.io.fd_queue;
import src.proto.wayland;
import src.wire.objects;
import src.wire.server;

const MAX_COPY_BYTES: i64 = 16384;
const MAX_LIMIT_OPS: i64 = 24;

// Reads a little-endian `i32` from `r`, returning `0` when truncated.
//
// **Parameters**
//
// - `r` — Binary reader positioned at 4 bytes of fuzzed input.
//
// **Returns**
//
// Decoded `i32` value, or `0` if fewer than 4 bytes remain.
fn read_i32_or_zero(r: binary::Reader&) -> i32 {
  let val, ok = binary::read_i32le(r);
  if !ok { return 0; }
  return val;
}

// Reads a little-endian `i64` from `r`, returning `0` when truncated.
//
// **Parameters**
//
// - `r` — Binary reader positioned at 8 bytes of fuzzed input.
//
// **Returns**
//
// Decoded `i64` value, or `0` if fewer than 8 bytes remain.
fn read_i64_or_zero(r: binary::Reader&) -> i64 {
  let lo, ok_lo = binary::read_u32le(r);
  let hi, ok_hi = binary::read_u32le(r);
  if !ok_lo || !ok_hi { return 0; }
  return (((hi as u64) << 32) | lo) as! i64;
}

// Verifies `core::parse_shm_format` and `core::validate_shm_layout` against an `i64` oracle.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `r` — Binary reader supplying format, layout fields, and pool size.
fn verify_shm_layout<C>(t: C&, r: binary::Reader&) {
  let raw_fmt, fmt_read = binary::read_u32le(r);
  guard fmt_read else { return; }

  let _, fmt_ok = core::parse_shm_format(raw_fmt);
  let expected_fmt = raw_fmt == wl::SHM_FORMAT_ARGB8888 || raw_fmt == wl::SHM_FORMAT_XRGB8888;
  t.assert_eq(expected_fmt, fmt_ok);

  let offset = read_i32_or_zero(r);
  let width = read_i32_or_zero(r);
  let height = read_i32_or_zero(r);
  let stride = read_i32_or_zero(r);
  let pool_size = read_i64_or_zero(r);

  let end_offset, layout_ok = core::validate_shm_layout(offset, width, height, stride, pool_size);

  if layout_ok {
    t.assert_true(offset >= 0 && width > 0 && height > 0);
    let row_bytes: i64 = width * core::SHM_BYTES_PER_PIXEL;
    t.assert_true(stride >= row_bytes);
    t.assert_true(row_bytes <= 2147483647);

    let expected_end = offset + (stride as i64) * height;
    t.assert_eq(expected_end, end_offset);
    t.assert_true(end_offset > 0 && end_offset <= pool_size);
    return;
  }

  t.assert_eq(0, end_offset);
  if offset >= 0 && width > 0 && height > 0 {
    let row_bytes: i64 = width * core::SHM_BYTES_PER_PIXEL;
    if stride >= row_bytes {
      let span = (stride as i64) * height;
      t.assert_true(offset + span > pool_size);
    }
  }
}

// Attempts to reserve and commit one synthetic `ShmImage` under `owner` and checks copy caps.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `state` — Core state owning SHM limits and image slots.
// - `pixels` — Backing pixel slice pool attached to `state`.
// - `live_images` — Live committed image handles awaiting release.
// - `owner` — Client handle owning the image.
// - `units` — Encoded dimension selector.
fn try_commit_image<C>(
  t: C&,
  state: core::State&,
  pixels: slice_pool<u8>&,
  live_images: core::Handle[>..]&,
  owner: core::Handle,
  units: i32,
) {
  let w = (units & 7) + 1;
  let h = ((units >> 3) & 3) + 1;
  let row_bytes: i64 = w * core::SHM_BYTES_PER_PIXEL;
  let copy_bytes = row_bytes * h;

  guard core::can_reserve_copy(state, owner, copy_bytes);

  let dst = pixels.alloc_slice(copy_bytes);
  let pixel_off = pixels.items.range_index(dst);
  let buf = core::ShmBuffer {
    active: true,
    width: w,
    height: h,
    stride: row_bytes as i32,
    format: core::ShmFormat.Argb8888,
    ..
  };
  let img = core::commit_shm_image(state, owner, buf, row_bytes, pixel_off, copy_bytes);
  let view = core::view_shm_image(state, img);
  t.assert_true(view.valid);
  t.assert_eq(copy_bytes, view.bytes.len);
  live_images.push(img);

  t.assert_true(state.live_shm_images <= state.shm.limits.max_images);
  t.assert_true(state.shm.total_copy_bytes <= state.shm.limits.max_server_copy_bytes);
  t.assert_true(state.shm.client_copy_bytes[owner.slot] <= state.shm.limits.max_client_copy_bytes);
}

// Executes one SHM limit/image-accounting step from `(op, slot, gen, units)`.
//
// **Parameters**
//
// - `t` — Test context for accounting assertions.
// - `state` — Core state owning tight SHM limits and image slots.
// - `pixels` — Backing pixel slice pool attached to `state`.
// - `live_images` — Live committed image handles awaiting release.
// - `cmd` — Three-byte command `(op, slot_gen, units)`.
fn step_shm_accounting<C>(
  t: C&,
  state: core::State&,
  pixels: slice_pool<u8>&,
  live_images: core::Handle[>..]&,
  cmd: const u8[:],
) {
  let op = cmd[0];
  let slot = (cmd[1] & 3) as i32;
  let gen = ((cmd[1] >> 2) & 3) as u32 + 1;
  let units = ((cmd[2] & 31) as i32) + 1;

  core::sync_shm_client(state, slot, gen);
  let owner = core::make_handle(slot, gen);

  match op & 3 {
    0 => {
      let delta: i64 = (units as i64) * 256;
      let add_backing: i32 = if (op & 4) != 0 { 1 } else { 0 };
      if core::can_reserve_backing(state, slot, delta, add_backing) {
        t.assert_true(state.shm.client_backings[slot] + add_backing <= state.shm.limits.max_client_backings);
        t.assert_true(state.live_shm_backings + add_backing <= state.shm.limits.max_server_backings);
        t.assert_true(state.shm.client_backing_bytes[slot] + delta <= state.shm.limits.max_client_backing_bytes);
        t.assert_true(state.shm.total_backing_bytes + delta <= state.shm.limits.max_server_backing_bytes);
      }
    },
    1 => try_commit_image(t, state, pixels, live_images, owner, units),
    2 => {
      if live_images.len > 0 {
        let idx = (op as i64) % live_images.len;
        t.assert_true(core::retain_shm_image(state, live_images[idx]));
        t.assert_true(core::release_shm_image(state, live_images[idx]));
      }
    },
    _ => {
      if (op & 4) != 0 && live_images.len > 0 {
        let last = live_images[live_images.len - 1];
        live_images.pop();
        t.assert_true(core::release_shm_image(state, last));
        t.assert_false(core::view_shm_image(state, last).valid);
      } else {
        core::disconnect_shm_client(state, slot);
        t.assert_eq(0, state.shm.client_copy_bytes[slot]);
      }
    },
  }
}

// Exercises `parse_shm_format`, `validate_shm_layout`, and SHM backing/copy accounting limits.
//
// **Parameters**
//
// - `t` — Test context for arithmetic and accounting assertions.
// - `data` — Raw fuzzed bytes encoding format, layout fields, pool size, and limit operations.
fn fuzz_shm_layout_and_limits(t: goosetest::Test&, data: const u8[:]) {
  guard data.len >= 28 else { return; }

  var r = binary::reader(data);
  verify_shm_layout(t, r);

  var pixels = slice_pool<u8> {};
  var state = core::State {};
  state.pixels .= pixels;
  state.shm.limits.max_pool_bytes = 2048;
  state.shm.limits.max_client_backing_bytes = 4096;
  state.shm.limits.max_server_backing_bytes = 8192;
  state.shm.limits.max_client_copy_bytes = 1024;
  state.shm.limits.max_server_copy_bytes = 2048;
  state.shm.limits.max_client_backings = 4;
  state.shm.limits.max_server_backings = 6;
  state.shm.limits.max_images = 8;

  var live_images: core::Handle[>..] = [];
  var op_count: i64 = 0;

  while r.pos + 3 <= data.len && op_count < MAX_LIMIT_OPS {
    step_shm_accounting(t, state, pixels, live_images, data[r.pos..r.pos + 3]);
    r.pos += 3;
    op_count += 1;
  }

  for img in live_images {
    t.assert_true(core::release_shm_image(state, img));
  }

  t.assert_eq(0, state.live_shm_images);
  t.assert_eq(0, state.shm.total_copy_bytes);
}

// Asserts that tightly packed `dst` pixels match the strided rows in `backing`.
//
// **Parameters**
//
// - `t` — Test context for byte-exact pixel assertions.
// - `backing` — Source synthetic backing bytes.
// - `dst` — Tightly packed destination pixel copy.
// - `buf` — Buffer layout metadata (`offset`, `height`, `stride`).
// - `row_bytes` — Active bytes per row (`width * 4`).
fn assert_pixels_match<C>(
  t: C&,
  backing: const u8[:],
  dst: const u8[:],
  buf: core::ShmBuffer,
  row_bytes: i64,
) {
  for y in buf.height as i64 {
    let src_row = buf.offset + y * buf.stride;
    let dst_row = y * row_bytes;
    for x in row_bytes {
      t.assert_eq(backing[src_row + x], dst[dst_row + x]);
    }
  }
}

// Fault-injection parameters for synthetic `copy_shm_pixels_with` reads.
struct CopyFaults {
  max_chunk: i64 = 16,
  fault_kind: u8 = 0,
  fault_offset: i64 = 0,
  trunc_len: i64 = 0,
}

// Performs one fault-injected synthetic positional read from `backing` into `chunk`.
//
// **Parameters**
//
// - `backing` — Synthetic backing bytes.
// - `chunk` — Destination slice for this read call.
// - `file_off` — Requested byte offset into `backing`.
// - `faults` — Short-read, truncation, and error injection controls.
//
// **Returns**
//
// Positive byte count copied, `0` on simulated EOF, `-1` on read error, or bogus `> chunk.len`.
fn read_synthetic_backing(backing: const u8[:], chunk: u8[:], file_off: i64, faults: CopyFaults) -> i64 {
  if faults.fault_kind == 1 && file_off >= faults.fault_offset { return -1; }
  if faults.fault_kind == 2 && file_off >= faults.fault_offset { return chunk.len + 1; }
  if file_off < 0 || file_off >= faults.trunc_len || file_off >= backing.len { return 0; }

  var copied: i64 = 0;
  var pos = file_off;
  for i in chunk.len {
    if copied >= faults.max_chunk || pos < 0 || pos >= faults.trunc_len || pos >= backing.len {
      break;
    }
    chunk[i] = backing[pos];
    copied += 1;
    pos += 1;
  }
  return copied;
}

// Exercises `copy_shm_pixels_with` and `read_exact_at` across padded, truncated, short-read,
// read-error, and oversized SHM buffer layouts against a byte-exact oracle.
//
// **Parameters**
//
// - `t` — Test context for pixel-oracle and error-status assertions.
// - `data` — Raw fuzzed bytes encoding layout, fault injection, and synthetic backing bytes.
fn fuzz_shm_copy_pixels(t: goosetest::Test&, data: const u8[:]) {
  guard data.len >= 12 else { return; }

  let mode = data[0];
  let offset = (data[1] as i32) & 63;
  let width = ((data[2] as i32) & 31) + 1;
  let height = ((data[3] as i32) & 31) + 1;
  let row_bytes: i64 = width * core::SHM_BYTES_PER_PIXEL;
  let stride: i32 = match mode & 3 {
    0 => row_bytes as i32,
    1 => (row_bytes + ((data[4] as i64) & 31)) as i32,
    2 => (row_bytes + (((data[4] as i64) & 63) + 1) * 4) as i32,
    _ => (row_bytes - 1) as i32,
  };

  let backing = data[12..];
  let declared_pool: i64 = if (mode & 4) != 0 { backing.len + ((data[5] as i64) & 63) } else { backing.len };
  let _, layout_ok = core::validate_shm_layout(offset, width, height, stride, declared_pool);
  guard layout_ok else { return; }

  let copy_bytes = row_bytes * height;
  guard copy_bytes > 0 && copy_bytes <= MAX_COPY_BYTES else { return; }

  let faults = CopyFaults {
    max_chunk: ((data[6] as i64) & 15) + 1,
    fault_kind: (data[7] >> 5) & 3,
    fault_offset: (data[8] | ((data[9] as i64) << 8)) & 1023,
    trunc_len: if (mode & 8) != 0 && backing.len > 0 {
      (data[10] | ((data[11] as i64) << 8)) % (backing.len + 1)
    } else {
      backing.len
    },
  };
  let buf = core::ShmBuffer {
    active: true,
    offset: offset,
    width: width,
    height: height,
    stride: stride,
    format: core::ShmFormat.Argb8888,
    ..
  };

  var dst: u8[>..] = [];
  for _ in copy_bytes { dst.push(0xA5); }

  let status = core::copy_shm_pixels_with(0, dst, buf, row_bytes) {
    _,
    chunk,
    file_off => read_synthetic_backing(backing, chunk, file_off, faults)
  };

  let last_read_end = offset + ((height as i64) - 1) * stride + row_bytes;
  if faults.fault_kind == 0 {
    if faults.trunc_len >= last_read_end {
      t.assert_eq(core::ShmCopyStatus.Ok, status);
      assert_pixels_match(t, backing, dst, buf, row_bytes);
    } else {
      t.assert_eq(core::ShmCopyStatus.BackingTruncated, status);
    }
  } else if status == core::ShmCopyStatus.Ok {
    t.assert_true(faults.trunc_len >= last_read_end);
    assert_pixels_match(t, backing, dst, buf, row_bytes);
  }
}
