// Request dispatchers and lifecycle handlers for wl_shm, wl_shm_pool, and wl_buffer v1.
namespace core;

// Emits the supported `wl_shm.format` events (`ARGB8888` and `XRGB8888`) on a newly bound `wl_shm`.
//
// **Parameters**
//
// - `srv` — Wire server holding the staging buffer and client slots.
// - `tx` — Shared transmit byte pool.
// - `client_slot` — Owning client slot index.
// - `shm_id` — Newly bound `wl_shm` wire object ID.
fn advertise_shm_formats(srv: wire::Server&, tx: slice_pool<u8>&, client_slot: i32, shm_id: u32) {
  wl::send_shm_format(srv.out_buf, shm_id, wl::SHM_FORMAT_ARGB8888);
  wl::send_shm_format(srv.out_buf, shm_id, wl::SHM_FORMAT_XRGB8888);
  wire::queue_events(srv, tx, client_slot);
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
  let pool_handle = next_handle(state.shm_pools, state.free_shm_pools);
  let backing_handle = next_handle(state.shm_backings, state.free_shm_backings);
  let seals = linux::get_fd_seals(fd);
  let is_shmem = seals >= 0;
  let shrink_sealed = is_shmem && (seals & linux::F_SEAL_SHRINK) != 0;

  commit_slot(
    state.shm_backings,
    state.free_shm_backings,
    state.live_shm_backings,
    ShmBacking {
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

  commit_slot(
    state.shm_pools,
    state.free_shm_pools,
    state.live_shm_pools,
    ShmPool {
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
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: wl::ShmCreatePool,
) {
  var owned_fd = req.fd;
  defer linux::close_fd(owned_fd);

  // reject non-positive pool size on wl_shm with invalid_stride
  guard req.size > 0 else {
    post_error(srv, tx, call, wl::SHM_ERROR_INVALID_STRIDE, "shm pool size must be positive");
    return;
  }

  let size = req.size as i64;
  let client_gen = srv.clients[call.client_slot].gen;
  sync_shm_client(state, call.client_slot, client_gen);

  // enforce pool, per-client, and server-wide backing byte and FD limits on wl_display
  guard size <= state.shm.limits.max_pool_bytes && can_reserve_backing(state, call.client_slot, size, 1) else {
    wire::post_error(
      srv,
      tx,
      call.client_slot,
      wire::DISPLAY_ID,
      wl::DISPLAY_ERROR_NO_MEMORY,
      "shm pool limit exceeded",
    );
    return;
  }

  // verify readable regular file and backing length on wl_shm with invalid_fd
  guard validate_shm_fd(owned_fd, size) else {
    post_error(srv, tx, call, wl::SHM_ERROR_INVALID_FD, "invalid shm pool file descriptor");
    return;
  }

  let pool_handle = next_handle(state.shm_pools, state.free_shm_pools);

  // if wire binding fails, bind_object posted the error and defer closes owned_fd
  guard wire::bind_object(
    srv,
    tx,
    call.client_slot,
    req.id,
    wire::Object.ShmPool { slot: pool_handle.slot, gen: pool_handle.gen },
    call.version,
  );

  let fd = owned_fd;
  owned_fd = -1;
  commit_shm_pool(state, call, req.id, fd, size, client_gen);

  log::debug("core", "created shm pool") {
    it.int("client", call.client_slot).uint("object", req.id).int("size", size);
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
fn resize_shm_pool(srv: wire::Server&, tx: slice_pool<u8>&, state: State&, call: Call, new_size: i32) {
  let pool = live_slot(state.shm_pools, call.handle);
  guard pool;

  let backing_handle = pool.backing;
  let backing = live_slot(state.shm_backings, backing_handle);
  guard backing;

  let current_size = backing.size;
  let target_size = new_size as i64;

  // wl_shm_pool.resize is strictly grow-only; shrinking posts invalid_stride on wl_shm_pool
  guard target_size >= current_size else {
    post_error(srv, tx, call, wl::SHM_ERROR_INVALID_STRIDE, "shrinking shm pool is invalid");
    return;
  }

  if target_size == current_size {
    return;
  }

  let delta = target_size - current_size;
  let fd = backing.fd;

  guard target_size <= state.shm.limits.max_pool_bytes && can_reserve_backing(state, call.client_slot, delta, 0) else {
    wire::post_error(
      srv,
      tx,
      call.client_slot,
      wire::DISPLAY_ID,
      wl::DISPLAY_ERROR_NO_MEMORY,
      "shm pool limit exceeded",
    );
    return;
  }

  // verify backing file has grown to at least target_size before expanding logical pool capacity
  guard validate_shm_fd(fd, target_size) else {
    post_error(srv, tx, call, wl::SHM_ERROR_INVALID_FD, "shm backing file smaller than resized pool");
    return;
  }

  let updated = live_slot(state.shm_backings, backing_handle);
  guard updated;

  updated.size = target_size;
  state.shm.client_backing_bytes[call.client_slot] += delta;
  state.shm.total_backing_bytes += delta;

  log::debug("core", "resized shm pool") {
    it.int("client", call.client_slot).uint("object", call.obj_id).int("old", current_size).int("new", target_size);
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
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: wl::ShmPoolCreateBuffer,
) {
  let pool = live_slot(state.shm_pools, call.handle);
  guard pool;

  let backing_handle = pool.backing;
  let backing = live_slot(state.shm_backings, backing_handle);
  guard backing;

  let format, format_ok = parse_shm_format(req.format);
  guard format_ok else {
    post_error(srv, tx, call, wl::SHM_ERROR_INVALID_FORMAT, "unsupported shm pixel format");
    return;
  }

  let pool_size = backing.size;
  let _, layout_ok = validate_shm_layout(req.offset, req.width, req.height, req.stride, pool_size);
  guard layout_ok else {
    post_error(srv, tx, call, wl::SHM_ERROR_INVALID_STRIDE, "invalid shm buffer layout");
    return;
  }

  let buf_handle = next_handle(state.shm_buffers, state.free_shm_buffers);

  // wl_buffer is frozen at version 1 regardless of factory version
  guard wire::bind_object(
    srv,
    tx,
    call.client_slot,
    req.id,
    wire::Object.Buffer { slot: buf_handle.slot, gen: buf_handle.gen },
    wl::BUFFER_VERSION,
  );

  backing.ref_count += 1;

  commit_slot(
    state.shm_buffers,
    state.free_shm_buffers,
    state.live_shm_buffers,
    ShmBuffer {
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
    },
  );
}

// Decodes and executes `wl_shm` v1 requests (`create_pool`).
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
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  guard call.opcode == wl::SHM_REQ_CREATE_POOL else { return DispatchResult.BadOpcode; }

  let req, status = wl::decode_shm_create_pool(reader, srv.clients[call.client_slot].recv_fds);
  return match status {
    NeedFds => DispatchResult.NeedFds,
    BadPayload => DispatchResult.BadArgs,
    Ok => {
      create_shm_pool(srv, tx, state, call, req);
      DispatchResult.Ok
    },
  };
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
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::SHM_POOL_REQ_CREATE_BUFFER => {
      let req, ok = wl::decode_shm_pool_create_buffer(reader);
      guard ok else { return DispatchResult.BadArgs; }

      create_shm_buffer(srv, tx, state, call, req);
    },
    wl::SHM_POOL_REQ_DESTROY => {
      guard wl::decode_shm_pool_destroy(reader) else { return DispatchResult.BadArgs; }

      if release_shm_pool(state, call.handle) {
        wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);
      }
    },
    wl::SHM_POOL_REQ_RESIZE => {
      let req, ok = wl::decode_shm_pool_resize(reader);
      guard ok else { return DispatchResult.BadArgs; }

      resize_shm_pool(srv, tx, state, call, req.size);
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
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  guard call.opcode == wl::BUFFER_REQ_DESTROY else { return DispatchResult.BadOpcode; }
  guard wl::decode_buffer_destroy(reader) else { return DispatchResult.BadArgs; }

  if release_shm_buffer(state, call.handle) {
    wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);
  }

  return DispatchResult.Ok;
}
