// Surface, frame-callback, handle-resolution, and in-process SHM staging helpers for `harness::Session`.
namespace harness;

import src.platform.os;

// Allocates a fresh client object ID and tracks it as `TrackKind.Callback`.
//
// **Parameters**
//
// - `session` — Synthetic client session.
//
// **Returns**
//
// Fresh tracked `wl_callback` wire object ID.
fn alloc_callback(session: Session&) -> u32 {
  let id = session.alloc_id();
  session.track(id, TrackKind.Callback);
  return id;
}

// Allocates a surface ID and queues `wl_compositor.create_surface`.
//
// **Parameters**
//
// - `session` — Synthetic client session with `session.compositor` bound.
//
// **Returns**
//
// Newly staged `wl_surface` wire object ID.
fn create_surface(session: Session&) -> u32 {
  let surf = session.alloc_id();
  wl_req::req_compositor_create_surface(session.req, session.compositor, surf);
  return surf;
}

// Allocates and tracks a `wl_callback`, then queues `wl_surface.frame` and `wl_surface.commit`.
//
// **Parameters**
//
// - `session` — Synthetic client session.
// - `surf` — Target `wl_surface` wire object ID.
//
// **Returns**
//
// Newly staged and tracked `wl_callback` wire object ID.
fn commit_frame(session: Session&, surf: u32) -> u32 {
  let cb = session.alloc_callback();
  wl_req::req_surface_frame(session.req, surf, cb);
  wl_req::req_surface_commit(session.req, surf);
  return cb;
}

// Reports whether `cb` appears in `session.done_callbacks`.
//
// **Parameters**
//
// - `session` — Synthetic client session.
// - `cb` — Callback wire object ID to look up.
//
// **Returns**
//
// `true` if `wl_callback.done` was decoded for `cb`.
fn has_done_callback(session: Session&, cb: u32) -> bool {
  for id in session.done_callbacks {
    if id == cb {
      return true;
    }
  }

  return false;
}

// Resolves `surf_id` on `slot` as a live `Surface` handle and asserts it exists.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Wire server.
// - `state` — Core protocol state.
// - `slot` — Owning client slot index.
// - `surf_id` — Surface wire object ID.
//
// **Returns**
//
// Resolved live `Surface` handle.
fn resolve_surface<C>(
  t: C&,
  srv: server::Server&,
  state: wayland::State&,
  slot: i32,
  surf_id: u32,
) -> ds::Handle {
  let handle, found = wayland::resolve_object(srv, state, slot, surf_id, wayland::ObjectKind.Surface);
  t.assert_true(found);
  return handle;
}

// Resolves `surf_id` on `slot` and asserts that it has a latest committed frame batch.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Wire server.
// - `state` — Core protocol state.
// - `slot` — Owning client slot index.
// - `surf_id` — Surface wire object ID.
//
// **Returns**
//
// `(surface_handle, batch_handle)`.
fn latest_surface_batch<C>(
  t: C&,
  srv: server::Server&,
  state: wayland::State&,
  slot: i32,
  surf_id: u32,
) -> ds::Handle, ds::Handle {
  let surf_h = resolve_surface(t, srv, state, slot, surf_id);
  let batch_h, found = state.latest_frame_batch(surf_h);
  t.assert_true(found);
  return surf_h, batch_h;
}

// Stages a v1 SHM binding and a real backing FD in the in-process wire harness.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Server receiving the duplicated descriptor.
// - `session` — Open client session.
// - `fd` — Borrowed backing file covering the pool.
// - `size` specifies the pool length in bytes.
//
// **Returns**
//
// Newly allocated pool object ID.
fn stage_shm_pool<C>(t: C&, srv: server::Server&, session: Session&, fd: i32, size: i32 = 64) -> u32 {
  let shm = session.alloc_id();
  let pool = session.alloc_id();
  session.track(shm, TrackKind.Shm);
  t.assert_true(
    wl_req::req_registry_bind(session.req, session.registry, wayland::GLOBAL_SHM, wl::SHM_INTERFACE, 1, shm),
  );
  let owned = linux::dup_fd_cloexec(fd, 0);
  t.assert_true(wl_req::req_shm_create_pool(session.req, srv.clients[session.slot].recv_fds, shm, pool, owned, size));
  return pool;
}

// Stages a 2×2 buffer and tracks release events, including reuse of a destroyed ID.
//
// **Parameters**
//
// - `session` — Client staging the request.
// - `pool` — SHM pool with at least 64 bytes.
// - `format` — XRGB8888 or premultiplied ARGB8888.
// - `reuse` — Retired ID to reuse or zero for a fresh ID.
//
// **Returns**
//
// Buffer object ID.
fn stage_shm_buffer(session: Session&, pool: u32, format: u32, reuse: u32 = 0) -> u32 {
  let id = if reuse == 0 { session.alloc_id() } else { reuse };
  session.track(id, TrackKind.Buffer);
  wl_req::req_shm_pool_create_buffer(session.req, pool, id, 0, 2, 2, 8, format);
  return id;
}

// Maps a toplevel through the initial configure and a real SHM commit.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Server accepting SHM requests.
// - `rx` — Receive byte pool.
// - `tx` — Transmit byte pool.
// - `state` — Protocol state borrowing private pixel storage.
// - `session` — Open client session.
//
// **Returns**
//
// Mapped surface and role IDs.
fn map_toplevel<C>(
  t: C&,
  srv: server::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  session: Session&,
) -> SurfaceIds {
  let fd, _ = os_fd::make_backing_file(t, 64, false);
  defer platform::close_fd(fd);
  let pool = stage_shm_pool(t, srv, session, fd);
  let buffer = session.stage_shm_buffer(pool, wl::SHM_FORMAT_XRGB8888);
  let ids, serial = create_configured_toplevel(t, srv, rx, tx, state, session);
  xdg_req::req_surface_ack_configure(session.req, ids.xdg_id, serial);
  wl_req::req_surface_attach(session.req, ids.wl_id, buffer, 0, 0);
  wl_req::req_surface_commit(session.req, ids.wl_id);
  t.assert_true(srv.flush(rx, tx, state, session));
  t.assert_false(session.has_error);
  let role, ok = wayland::resolve_object(srv, state, session.slot, ids.role_id, wayland::ObjectKind.XdgToplevel);
  t.assert_true(ok);
  t.assert_true(state.is_toplevel_mapped(role));
  return ids;
}

// Stage a zero-filled XRGB buffer of the requested dimensions.
fn sized_buffer<C>(t: C&, srv: server::Server&, s: Session&, w: i32, h: i32) -> u32 {
  let size = w * h * 4;
  let fd = os_fd::make_memfd(t, size);
  defer platform::close_fd(fd);
  let pool = stage_shm_pool(t, srv, s, fd, size);
  let id = s.alloc_id();
  s.track(id, TrackKind.Buffer);
  wl_req::req_shm_pool_create_buffer(s.req, pool, id, 0, w, h, w * 4, wl::SHM_FORMAT_XRGB8888);
  return id;
}
