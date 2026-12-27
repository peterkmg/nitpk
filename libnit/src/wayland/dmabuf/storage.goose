// The protocol owns the original descriptor. Only the renderer sees the imported image.
namespace wayland;

import native.linux;
import src.ds.handle;
import src.platform.os;
import src.server.lifecycle;

const DRM_ARGB8888: u32 = 0x34325241;
const MAX_DMA_IMPORTS: i64 = 128;
const MAX_DMA_BYTES: i64 = 512 * 1024 * 1024;
const MAX_DMA_PER_CLIENT: i64 = 32;
const MAX_DMA_CLIENT_BYTES: i64 = 128 * 1024 * 1024;
const DMA_WAIT_BASE: u64 = 2048;

struct DmaParams {
  active: bool = false,
  gen: u32 = 0,
  next_free: i32 = -1,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  used: bool = false,
  plane: dma::BufferParamsV1Add = dma::BufferParamsV1Add { fd: -1, .. },
  pending: ds::Handle = ds::Handle {},
}

struct DmaStorage {
  active: bool = false,
  gen: u32 = 0,
  next_free: i32 = -1,
  fd: i32 = -1,
  width: i32 = 0,
  height: i32 = 0,
  stride: i32 = 0,
  bytes: i64 = 0,
  owner: ds::Handle = ds::Handle {},
  buffer: ds::Handle = ds::Handle {},
  imported: bool = false,
  uses: i32 = 0,
  queued: bool = false,
}

struct DmaWait {
  fd: i32 = -1,
  generation: u32 = 0,
}

fn can_import(state: const State&, owner: ds::Handle, bytes: i64) -> bool {
  guard state.dma_storage.live < MAX_DMA_IMPORTS && bytes <= MAX_DMA_BYTES - state.dma_bytes else { return false; }
  var count: i64 = 0;
  var used: i64 = 0;
  for item in state.dma_storage.items {
    if item.active && item.owner.same_handle(owner) {
      count += 1;
      used += item.bytes;
    }
  }
  return count < MAX_DMA_PER_CLIENT && bytes <= MAX_DMA_CLIENT_BYTES - used;
}

// The last current, cached or submitted content reference schedules a single release.
fn queue_idle(state: State&, handle: ds::Handle) {
  let item = state.dma_storage.live_slot(handle);
  guard item && item.uses == 0 && !item.queued;
  item.queued = true;
  state.dma_finished.push(handle);
}

fn end_use(state: State&, handle: ds::Handle) {
  let item = state.dma_storage.live_slot(handle);
  guard item && item.uses > 0;
  item.uses -= 1;
  if item.uses == 0 { state.queue_idle(handle); }
}

fn drop_dma_params(state: State&, handle: ds::Handle) {
  let params = state.dma_params.live_slot(handle);
  guard params;
  if params.plane.fd >= 0 {
    platform::close_fd(params.plane.fd);
    state.dma_pending_fds -= 1;
  }
  if params.pending.is_set() { state.queue_idle(params.pending); }
  state.dma_params.release_slot(handle);
}

fn cancel_dma_wait(state: State&, slot: i32) {
  let wait .= state.dma_waits[slot];
  if wait.generation == 0 { return; }
  platform::close_fd(wait.fd);
  wait.generation = 0;
  wait.fd = -1;
}

fn wake_dma_client(srv: server::Server&, slot: i32) {
  srv.clients[slot].paused = false;
  srv.buffered_mask |= server::slot_bit(slot);
}

fn ready_dma_wait(srv: server::Server&, state: State&, tag: u64) {
  let low = tag & server::CLIENT_TAG_LOW_MASK;
  guard low >= DMA_WAIT_BASE && low < DMA_WAIT_BASE + (server::MAX_CLIENTS as u64);
  let slot = (low - DMA_WAIT_BASE) as i32;
  let wait .= state.dma_waits[slot];
  guard wait.generation != 0 && wait.generation == tag >> 32;
  let _ = platform::poll_del(srv.epfd, wait.fd);
  srv.wake_dma_client(slot);
}

// Wait only on the committing connection. Its original request remains buffered until readiness.
fn acquire_dma(
  srv: server::Server&,
  state: State&,
  owner: ds::Handle,
  handle: ds::Handle
) -> ds::Handle, ShmCopyStatus {
  let item = state.dma_storage.live_slot(handle);
  guard item && item.imported && item.owner.same_handle(owner) else { return ds::Handle {}, ShmCopyStatus.ReadError; }

  let slot = owner.slot;
  let wait .= state.dma_waits[slot];
  let fence = if wait.generation == owner.gen { wait.fd } else { linux::dma_buf_read_fence(item.fd) };
  guard fence >= 0 else { return ds::Handle {}, ShmCopyStatus.ReadError; }

  let status = linux::sync_file_status(fence);
  let tag = ((owner.gen as u64) << 32) | (DMA_WAIT_BASE + slot as u64);
  if status == 0 && platform::poll_add(srv.epfd, fence, platform::POLL_IN, tag) {
    wait.fd = fence;
    wait.generation = owner.gen;
    srv.clients[slot].paused = true;
    return ds::Handle {}, ShmCopyStatus.Ok;
  }

  platform::close_fd(fence);
  wait.generation = 0;
  wait.fd = -1;
  guard status > 0 && state.contents.live < state.shm.limits.max_images else {
    return ds::Handle {}, ShmCopyStatus.ReadError;
  }

  item.uses += 1;
  let image = state.insert_content(Content {
    imported: handle,
    client: owner,
    format: ShmFormat.Argb8888,
    width: item.width,
    height: item.height,
    stride: item.stride,
    ..
  });
  return image, ShmCopyStatus.Ok;
}

fn release_dma_buffer(srv: server::Server&, tx: slice_pool<u8>&, state: State&, handle: ds::Handle) {
  let buffer = state.buffers.live_slot(handle);
  guard buffer && buffer.imported.is_set();
  let slot = buffer.client_slot;
  guard srv.clients[slot].active && !srv.clients[slot].closing;
  wl::send_buffer_release(srv.out_buf, buffer.object_id);
  srv.queue_events(tx, slot);
}
