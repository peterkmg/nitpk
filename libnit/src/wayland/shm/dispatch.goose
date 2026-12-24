// Request dispatchers and lifecycle handlers for wl_shm, wl_shm_pool, and wl_buffer.
namespace wayland;

// Emits the supported `wl_shm.format` events (`ARGB8888` and `XRGB8888`) on a newly bound `wl_shm`.
//
// **Parameters**
//
// - `srv` — Wire server holding the staging buffer and client slots.
// - `tx` — Shared transmit byte pool.
// - `client_slot` — Owning client slot index.
// - `shm_id` — Newly bound `wl_shm` wire object ID.
fn advertise_shm_formats(srv: server::Server&, tx: slice_pool<u8>&, client_slot: i32, shm_id: u32) {
  wl::send_shm_format(srv.out_buf, shm_id, wl::SHM_FORMAT_ARGB8888);
  wl::send_shm_format(srv.out_buf, shm_id, wl::SHM_FORMAT_XRGB8888);
  srv.queue_events(tx, client_slot);
}

// Commits a validated `ShmBacking` and `ShmPool` pair and updates per-client and server accounting.
//
// **Parameters**
//
// - `state` — Core state owning SHM pools, backings, and accounting.
// - `call` — Request metadata supplying `client_slot`.
// - `pool_id` — Bound wire object ID for the new `wl_shm_pool`.
// - `fd` — Owned backing file descriptor transferred into `ShmBacking`.
// - `size` — Validated pool capacity in bytes.
// - `client_gen` — Live client connection generation counter.
fn commit_shm_pool(state: State&, call: Call, pool_id: u32, fd: i32, size: i64, client_gen: u32) {
  let pool_handle = state.shm_pools.next_handle();
  let backing_handle = state.shm_backings.next_handle();
  let seals = platform::get_fd_seals(fd);
  let is_shmem = seals >= 0;
  let shrink_sealed = is_shmem && (seals & platform::SEAL_SHRINK) != 0;

  state.shm_backings.commit_slot(ShmBacking {
    active: true,
    gen: backing_handle.gen,
    client_slot: call.client_slot,
    client_gen: client_gen,
    fd: fd,
    size: size,
    ref_count: 1,
    is_shmem: is_shmem,
    shrink_sealed: shrink_sealed,
  },
  );

  state.shm_pools.commit_slot(ShmPool {
    active: true,
    gen: pool_handle.gen,
    client_slot: call.client_slot,
    object_id: pool_id,
    backing: backing_handle,
  },
  );

  state.shm.live_fds += 1;
  state.shm.client_backings[call.client_slot] += 1;
  state.shm.client_backing_bytes[call.client_slot] += size;
  state.shm.total_backing_bytes += size;
}

// Both pool creation and growth report exhausted backing limits on wl_display.
fn post_shm_pool_limit(srv: server::Server&, tx: slice_pool<u8>&, slot: i32) {
  srv.post_error(tx, slot, wire::DISPLAY_ID, wl::DISPLAY_ERROR_NO_MEMORY, "shm pool limit exceeded");
}

// Handles `wl_shm.create_pool`, validating size, limits, readable regular FD, and wire object binding.
// Closes `req.fd` automatically on every failure path so descriptors never leak.
//
// **Parameters**
//
// - `srv` — Wire server owning client slots and object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning SHM pools, backings, and accounting.
// - `call` — Request metadata targeting `wl_shm`.
// - `req` — Decoded `wl_shm.create_pool` arguments with transferred ownership of `req.fd`.
fn create_shm_pool(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: wl::ShmCreatePool,
) {
  var owned_fd = req.fd;
  defer platform::close_fd(owned_fd);

  let client_gen = srv.clients[call.client_slot].gen;
  let ready = state.take_ready_shm_meta(call.client_slot, client_gen);

  // reject non-positive pool size on wl_shm with invalid_stride
  guard req.size > 0 else {
    post_error(srv, tx, call, wl::SHM_ERROR_INVALID_STRIDE, "shm pool size must be positive");
    return;
  }

  let size = req.size as i64;
  state.sync_shm_client(call.client_slot, client_gen);

  // enforce pool, per-client, and server-wide backing byte and FD limits on wl_display
  guard size <= state.shm.limits.max_pool_bytes && state.can_reserve_backing(call.client_slot, size, 1) else {
    srv.post_shm_pool_limit(tx, call.client_slot);
    return;
  }

  guard owned_fd >= 0 && platform::is_fd_readable(owned_fd) else {
    post_error(srv, tx, call, wl::SHM_ERROR_INVALID_FD, "invalid shm pool file descriptor");
    return;
  }

  // verify regular file and backing length, offloading non-shmem fstat to the metadata worker
  let owner = ds::Handle { slot: call.client_slot, gen: client_gen };
  match srv.verify_shm_meta(state, owner, owned_fd, size, ready) {
    Deferred => {
      state.shm_meta.pending_fd[call.client_slot] = owned_fd;
      state.shm_meta.pending_gen[call.client_slot] = client_gen;
      owned_fd = -1;
      return;
    },
    Failed => {
      post_error(srv, tx, call, wl::SHM_ERROR_INVALID_FD, "invalid shm pool file descriptor");
      return;
    },
    Sync => {},
  }

  let pool_handle = state.shm_pools.next_handle();

  // if wire binding fails, bind_object posted the error and defer closes owned_fd
  guard srv.bind_object(tx, call.client_slot, req.id, server::Object.ShmPool {
    slot: pool_handle.slot, gen: pool_handle.gen
  }, call.version);

  let fd = owned_fd;
  owned_fd = -1;
  state.commit_shm_pool(call, req.id, fd, size, client_gen);

  log::debug("wayland", "created shm pool") {
    it.int("client", call.client_slot)
      .uint("object", req.id)
      .int("size", size);
  };
}

// Handles grow-only `wl_shm_pool.resize`, rejecting shrinks, cap overflows, and undersized backing files.
//
// **Parameters**
//
// - `srv` — Wire server for error delivery.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning SHM pools, backings, and accounting.
// - `call` — Request metadata targeting `wl_shm_pool`.
// - `new_size` — Requested new pool capacity in bytes.
fn resize_shm_pool(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call, new_size: i32) {
  let client_gen = srv.clients[call.client_slot].gen;
  let ready = state.take_ready_shm_meta(call.client_slot, client_gen);

  let pool = state.shm_pools.live_slot(call.handle);
  guard pool;

  let backing = state.shm_backings.live_slot(pool.backing);
  guard backing;

  let current_size = backing.size;
  let target_size = new_size as i64;

  // wl_shm_pool.resize is strictly grow-only; shrinking posts invalid_stride on wl_shm_pool
  guard target_size >= current_size else {
    post_error(srv, tx, call, wl::SHM_ERROR_INVALID_STRIDE, "shrinking shm pool is invalid");
    return;
  }

  if target_size == current_size { return; }

  let delta = target_size - current_size;
  let fd = backing.fd;

  guard target_size <= state.shm.limits.max_pool_bytes && state.can_reserve_backing(call.client_slot, delta, 0) else {
    srv.post_shm_pool_limit(tx, call.client_slot);
    return;
  }

  // verify backing file has grown to at least target_size before expanding logical pool capacity
  let owner = ds::Handle { slot: call.client_slot, gen: client_gen };
  match srv.verify_shm_meta(state, owner, fd, target_size, ready) {
    Deferred => { return; },
    Failed => {
      post_error(srv, tx, call, wl::SHM_ERROR_INVALID_FD, "shm backing file smaller than resized pool");
      return;
    },
    Sync => {},
  }

  backing.unmap_shm_backing();
  backing.size = target_size;
  state.shm.client_backing_bytes[call.client_slot] += delta;
  state.shm.total_backing_bytes += delta;

  log::debug("wayland", "resized shm pool") {
    it.int("client", call.client_slot)
      .uint("object", call.obj_id)
      .int("old", current_size)
      .int("new", target_size);
  };
}

// Handles `wl_shm_pool.create_buffer`, validating format and layout bounds and retaining the pool backing.
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core state owning SHM pools, backings, and buffers.
// - `call` — Request metadata targeting `wl_shm_pool`.
// - `req` — Decoded `wl_shm_pool.create_buffer` arguments.
fn create_shm_buffer(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: wl::ShmPoolCreateBuffer,
) {
  let pool = state.shm_pools.live_slot(call.handle);
  guard pool;

  let backing_handle = pool.backing;
  let backing = state.shm_backings.live_slot(backing_handle);
  guard backing;

  let format, format_ok = parse_shm_format(req.format);
  guard format_ok else {
    post_error(srv, tx, call, wl::SHM_POOL_ERROR_INVALID_FORMAT, "unsupported shm pixel format");
    return;
  }

  let pool_size = backing.size;
  let _, layout_ok = validate_shm_layout(req.offset, req.width, req.height, req.stride, pool_size);
  guard layout_ok else {
    post_error(srv, tx, call, wl::SHM_POOL_ERROR_INVALID_STRIDE, "invalid shm buffer layout");
    return;
  }

  let buf_handle = state.shm_buffers.next_handle();

  // wl_buffer is frozen at version 1 regardless of factory version
  guard srv.bind_object(tx, call.client_slot, req.id, server::Object.Buffer {
    slot: buf_handle.slot, gen: buf_handle.gen
  }, wl::BUFFER_VERSION);

  backing.ref_count += 1;

  state.shm_buffers.commit_slot(ShmBuffer {
    active: true,
    gen: buf_handle.gen,
    client_slot: call.client_slot,
    object_id: req.id,
    backing: backing_handle,
    offset: req.offset,
    width: req.width,
    height: req.height,
    stride: req.stride,
    format: format,
  });
}

// Decodes `wl_shm.create_pool` arguments without popping `recv_fds` when resuming a paused request.
fn decode_resumed_shm_create_pool(reader: binary::Reader&, fd: i32) -> wl::ShmCreatePool, bool {
  let empty = wl::ShmCreatePool {
    id: 0,
    fd: -1,
    size: 0,
  };

  let id, ok_0 = reader.read_u32le();
  guard ok_0 else { return empty, false; }

  let size, ok_1 = reader.read_i32le();
  guard ok_1 && reader.pos == reader.data.len else { return empty, false; }

  return wl::ShmCreatePool {
    id: id,
    fd: fd,
    size: size,
  }, true;
}

// Decodes and executes `wl_shm` requests.
//
// **Parameters**
//
// - `srv` — Wire server owning client receive FD queues and object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `call` — Request metadata targeting `wl_shm`.
// - `reader` — Payload reader positioned at request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `NeedFds`, `BadArgs`, or `BadOpcode`.
fn dispatch_shm(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::SHM_REQ_RELEASE => {
      guard wl::decode_shm_release(reader) else { return DispatchResult.BadArgs; }

      srv.destroy_object(tx, call.client_slot, call.obj_id, true);
      return DispatchResult.Ok;
    },
    wl::SHM_REQ_CREATE_POOL => {
      let slot = call.client_slot;
      let client_gen = srv.clients[slot].gen;
      if state.shm_meta.pending_fd[slot] >= 0 {
        let saved_fd = state.shm_meta.pending_fd[slot];
        let saved_gen = state.shm_meta.pending_gen[slot];

        state.shm_meta.pending_fd[slot] = -1;
        state.shm_meta.pending_gen[slot] = 0;

        if saved_gen == client_gen {
          let req, ok = reader.decode_resumed_shm_create_pool(saved_fd);

          guard ok else {
            platform::close_fd(saved_fd);
            return DispatchResult.BadArgs;
          }

          srv.create_shm_pool(tx, state, call, req);
          return DispatchResult.Ok;
        }

        platform::close_fd(saved_fd);
      }

      let req, status = wl::decode_shm_create_pool(reader, srv.clients[slot].recv_fds);
      return match status {
        NeedFds => { DispatchResult.NeedFds },
        BadPayload => { DispatchResult.BadArgs },
        Ok => {
          srv.create_shm_pool(tx, state, call, req);
          DispatchResult.Ok
        },
      };
    },
    _ => { return DispatchResult.BadOpcode; },
  }
}

// Decodes and executes `wl_shm_pool` v1 requests (`create_buffer`, `destroy`, `resize`).
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `call` — Request metadata targeting `wl_shm_pool`.
// - `reader` — Payload reader positioned at request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_shm_pool(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::SHM_POOL_REQ_CREATE_BUFFER => {
      let req, ok = wl::decode_shm_pool_create_buffer(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.create_shm_buffer(tx, state, call, req);
    },
    wl::SHM_POOL_REQ_DESTROY => {
      guard wl::decode_shm_pool_destroy(reader) else { return DispatchResult.BadArgs; }

      if state.release_shm_pool(call.handle) {
        srv.destroy_object(tx, call.client_slot, call.obj_id, true);
      }
    },
    wl::SHM_POOL_REQ_RESIZE => {
      let req, ok = wl::decode_shm_pool_resize(reader);
      guard ok else { return DispatchResult.BadArgs; }

      srv.resize_shm_pool(tx, state, call, req.size);
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}

// Decodes and executes `wl_buffer` v1 requests (`destroy`).
//
// **Parameters**
//
// - `srv` — Wire server owning the object table.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `call` — Request metadata targeting `wl_buffer`.
// - `reader` — Payload reader positioned at request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_buffer(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  guard call.opcode == wl::BUFFER_REQ_DESTROY else { return DispatchResult.BadOpcode; }
  guard wl::decode_buffer_destroy(reader) else { return DispatchResult.BadArgs; }

  if state.release_shm_buffer(call.handle) {
    srv.destroy_object(tx, call.client_slot, call.obj_id, true);
  }

  return DispatchResult.Ok;
}
