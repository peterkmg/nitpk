// Validate the protocol layout before asking the renderer to import an owned descriptor.
namespace wayland;

import native.linux;
import src.platform.os;
import src.proto.dmabuf;

fn add_dma_plane(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call, req: dma::BufferParamsV1Add) {
  let params = state.dma_params.live_slot(call.handle);
  guard params && !params.used else {
    platform::close_fd(req.fd);
    post_error(srv, tx, call, dma::BUFFER_PARAMS_V1_ERROR_ALREADY_USED, "params already used");
    return;
  }

  if req.plane_idx != 0 {
    post_error(srv, tx, call, dma::BUFFER_PARAMS_V1_ERROR_PLANE_IDX, "only plane zero is supported");
  } else if params.plane.fd >= 0 {
    post_error(srv, tx, call, dma::BUFFER_PARAMS_V1_ERROR_PLANE_SET, "duplicate plane");
  } else if state.dma_pending_fds >= MAX_DMA_IMPORTS {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "too many pending planes");
  } else {
    params.plane = req;
    state.dma_pending_fds += 1;
    return;
  }
  platform::close_fd(req.fd);
}

fn fail_dma_import(srv: server::Server&, tx: slice_pool<u8>&, call: Call, immediate: bool) {
  if immediate {
    post_error(srv, tx, call, dma::BUFFER_PARAMS_V1_ERROR_INVALID_WL_BUFFER, "DMA-BUF import failed");
    return;
  }
  dma::send_buffer_params_v1_failed(srv.out_buf, call.obj_id);
  srv.queue_events(tx, call.client_slot);
}

// Resume the buffered creation request after the renderer has reported the import outcome.
fn finish_dma_import(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  params: DmaParams&,
  id: u32
) {
  let handle = params.pending;
  let storage = state.dma_storage.live_slot(handle);
  guard storage;
  params.pending = ds::Handle {};

  let immediate = call.opcode == dma::BUFFER_PARAMS_V1_REQ_CREATE_IMMED;
  guard storage.imported else {
    state.queue_idle(handle);
    srv.fail_dma_import(tx, call, immediate);
    return;
  }

  let slot = call.client_slot;
  let buffer = state.buffers.next_handle();
  let obj = server::Object.Buffer { slot: buffer.slot, gen: buffer.gen };
  var object_id = id;
  if immediate {
    if !srv.bind_object(tx, slot, object_id, obj, wl::BUFFER_VERSION) {
      state.queue_idle(handle);
      return;
    }
  } else {
    object_id = srv.bind_server_object(tx, slot, obj, wl::BUFFER_VERSION);
    if object_id == 0 {
      state.queue_idle(handle);
      return;
    }
    dma::send_buffer_params_v1_created(srv.out_buf, call.obj_id, object_id);
    srv.queue_events(tx, slot);
  }

  storage.buffer = buffer;
  state.buffers.commit_slot(ClientBuffer {
    imported: handle,
    active: true,
    gen: buffer.gen,
    client_slot: slot,
    object_id: object_id,
    width: storage.width,
    height: storage.height,
    stride: storage.stride,
    format: ShmFormat.Argb8888,
    ..
  });
}

fn reserve_dma(
  state: State&,
  client: ds::Handle,
  req: dma::BufferParamsV1Create,
  plane: dma::BufferParamsV1Add,
  bytes: i64,
) -> ds::Handle {
  let handle = state.dma_storage.next_handle();
  state.dma_storage.commit_slot(DmaStorage {
    active: true,
    gen: handle.gen,
    fd: plane.fd,
    width: req.width,
    height: req.height,
    stride: plane.stride as i32,
    bytes: bytes,
    owner: client,
    ..
  });
  state.dma_bytes += bytes;
  state.dma_peak = max(state.dma_peak, state.dma_bytes);
  return handle;
}

fn create_dma_buffer(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: dma::BufferParamsV1Create,
  id: u32,
) {
  let params = state.dma_params.live_slot(call.handle);
  guard params;
  if params.pending.is_set() {
    srv.finish_dma_import(tx, state, call, params, id);
    return;
  }
  guard !params.used else {
    post_error(srv, tx, call, dma::BUFFER_PARAMS_V1_ERROR_ALREADY_USED, "params already used");
    return;
  }
  params.used = true;
  let plane = params.plane;
  guard plane.fd >= 0 else {
    post_error(srv, tx, call, dma::BUFFER_PARAMS_V1_ERROR_INCOMPLETE, "missing plane");
    return;
  }
  params.plane.fd = -1;
  state.dma_pending_fds -= 1;
  var fd = plane.fd;
  defer platform::close_fd(fd);

  guard req.width > 0 && req.height > 0 else {
    post_error(srv, tx, call, dma::BUFFER_PARAMS_V1_ERROR_INVALID_DIMENSIONS, "invalid dimensions");
    return;
  }
  let immediate = call.opcode == dma::BUFFER_PARAMS_V1_REQ_CREATE_IMMED;
  if req.format != DRM_ARGB8888 || plane.modifier_hi != 0 || plane.modifier_lo != 0 {
    if call.version >= 4 {
      post_error(srv, tx, call, dma::BUFFER_PARAMS_V1_ERROR_INVALID_FORMAT, "unadvertised format or modifier");
    } else {
      srv.fail_dma_import(tx, call, immediate);
    }
    return;
  }

  let row = (req.width as i64) * 4;
  let end = (req.height - 1) * (plane.stride as i64);
  guard row <= plane.stride && end <= 0xFFFFFFFF - row - plane.offset else {
    post_error(srv, tx, call, dma::BUFFER_PARAMS_V1_ERROR_OUT_OF_BOUNDS, "invalid plane layout");
    return;
  }

  let client = ds::Handle { slot: call.client_slot, gen: srv.clients[call.client_slot].gen };
  var st = platform::FileStatus {};
  let fence = linux::dma_buf_read_fence(fd);
  defer platform::close_fd(fence);
  guard fence >= 0 && platform::stat_fd(fd, st) && st.size > 0 else {
    srv.fail_dma_import(tx, call, immediate);
    return;
  }
  guard end + row + plane.offset <= st.size else {
    post_error(srv, tx, call, dma::BUFFER_PARAMS_V1_ERROR_OUT_OF_BOUNDS, "plane exceeds allocation");
    return;
  }
  guard req.flags == 0
    && plane.offset == 0
    && plane.stride <= MAX_DMA_CLIENT_BYTES
    && state.can_import(client, st.size) else {
      srv.fail_dma_import(tx, call, immediate);
      return;
  }

  let handle = state.reserve_dma(client, req, plane, st.size);
  fd = -1;
  params.pending = handle;
  state.dma_jobs.push(handle);
  srv.clients[call.client_slot].paused = true;
}

fn dispatch_dma_params(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    dma::BUFFER_PARAMS_V1_REQ_DESTROY => {
      guard dma::decode_buffer_params_v1_destroy(reader) else { return DispatchResult.BadArgs; }
      state.drop_dma_params(call.handle);
      srv.destroy_object(tx, call.client_slot, call.obj_id, true);
    },
    dma::BUFFER_PARAMS_V1_REQ_ADD => {
      let req, status = dma::decode_buffer_params_v1_add(reader, srv.clients[call.client_slot].recv_fds);
      match status {
        NeedFds => { return DispatchResult.NeedFds; },
        BadPayload => { return DispatchResult.BadArgs; },
        Ok => { srv.add_dma_plane(tx, state, call, req); },
      }
    },
    dma::BUFFER_PARAMS_V1_REQ_CREATE => {
      let req, ok = dma::decode_buffer_params_v1_create(reader);
      guard ok else { return DispatchResult.BadArgs; }
      srv.create_dma_buffer(tx, state, call, req, 0);
    },
    dma::BUFFER_PARAMS_V1_REQ_CREATE_IMMED => {
      let req, ok = dma::decode_buffer_params_v1_create_immed(reader);
      guard ok else { return DispatchResult.BadArgs; }
      let layout = dma::BufferParamsV1Create {
        width: req.width,
        height: req.height,
        format: req.format,
        flags: req.flags
      };
      srv.create_dma_buffer(tx, state, call, layout, req.buffer_id);
    },
    _ => { return DispatchResult.BadOpcode; },
  }
  return DispatchResult.Ok;
}
