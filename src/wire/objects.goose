// Per-client Wayland wire object table and registry global advertisements.
namespace wire;

const GLOBAL_COMPOSITOR: u32 = 1;
const GLOBAL_XDG_WM_BASE: u32 = 2;
const GLOBAL_SHM: u32 = 3;

// Protocol object binding stored in the server's wire object dictionary.
enum Object {
  Display,
  Registry,
  Callback,
  Compositor,
  Shm,
  ShmPool {
    slot: i32,
    gen: u32
  },
  Buffer {
    slot: i32,
    gen: u32
  },
  Surface {
    slot: i32,
    gen: u32
  },
  Region {
    slot: i32,
    gen: u32
  },
  XdgWmBase {
    slot: i32,
    gen: u32
  },
  XdgPositioner {
    slot: i32,
    gen: u32
  },
  XdgSurface {
    slot: i32,
    gen: u32
  },
  XdgToplevel {
    slot: i32,
    gen: u32
  },
  XdgPopup {
    slot: i32,
    gen: u32
  },
}

// Entry stored per live `(client_slot, obj_id)` in `Server.objects`.
struct ObjectEntry {
  obj: Object,
  version: u32,
  owned_idx: i32,
}

// Packs a client slot and Wayland object ID into a unique composite dictionary key.
//
// **Parameters**
//
// - `client_slot` — Index of the owning client slot.
// - `obj_id` — Client-scoped Wayland object ID.
//
// **Returns**
//
// 64-bit lookup key with `client_slot` in the upper 32 bits and `obj_id` in the lower 32 bits.
fn object_key(client_slot: i32, obj_id: u32) -> u64 {
  ((client_slot as u64) << 32) | obj_id
}

// Registers a new client-allocated Wayland object ID in the wire object table.
// Enforces ID range, dense first-allocation order, per-client object cap, and uniqueness.
//
// **Parameters**
//
// - `srv` — Server owning the shared object dictionary and client table.
// - `tx` — Shared transmit byte pool used to post `wl_display.error` on failure.
// - `client_slot` — Owning client slot index.
// - `obj_id` — Client-allocated Wayland object ID to bind.
// - `obj` — Protocol object variant and handle payload to associate with `obj_id`.
// - `version` — Negotiated Wayland interface version.
//
// **Returns**
//
// `true` if bound.
// `false` if a fatal `wl_display.error` was posted.
fn bind_object(srv: Server&, tx: slice_pool<u8>&, client_slot: i32, obj_id: u32, obj: Object, version: u32) -> bool {
  // if id is 0, 1 (wl_display), or in server range, post invalid_object error and fail
  guard obj_id > DISPLAY_ID && obj_id <= MAX_CLIENT_ID else {
    post_error(srv, tx, client_slot, DISPLAY_ID, wl::DISPLAY_ERROR_INVALID_OBJECT, "invalid new object id");
    return false;
  }

  // if client skipped ahead past next_client_id, post invalid_object error (reusing deleted IDs is allowed)
  guard obj_id <= srv.clients[client_slot].next_client_id else {
    post_error(srv, tx, client_slot, DISPLAY_ID, wl::DISPLAY_ERROR_INVALID_OBJECT, "skipped object id allocation");
    return false;
  }

  // if client reached MAX_CLIENT_OBJS (also c.owned_ids cap of 1024), post no_memory error and fail
  guard srv.clients[client_slot].live_objects < MAX_CLIENT_OBJS else {
    post_error(srv, tx, client_slot, DISPLAY_ID, wl::DISPLAY_ERROR_NO_MEMORY, "client object limit exceeded");
    return false;
  }

  let key = object_key(client_slot, obj_id);

  // if object id is already live for this client, post invalid_object error and fail
  guard !srv.objects.contains(key) else {
    post_error(srv, tx, client_slot, DISPLAY_ID, wl::DISPLAY_ERROR_INVALID_OBJECT, "object id already in use");
    return false;
  }

  let c .= srv.clients[client_slot];
  if obj_id == c.next_client_id && c.next_client_id < MAX_CLIENT_ID {
    c.next_client_id += 1;
  }

  let owned_idx = c.owned_ids.len as i32;
  c.owned_ids.push(obj_id);
  c.live_objects += 1;

  srv.objects.insert(key, ObjectEntry {
    obj,
    version,
    owned_idx
  });

  return true;
}

// Looks up a live Wayland object entry for a client in `Server.objects`.
//
// **Parameters**
//
// - `srv` — Server owning the wire object table.
// - `client_slot` — Owning client slot index.
// - `obj_id` — Wayland object ID to resolve.
//
// **Returns**
//
// Matching `ObjectEntry` if live for this client, or none.
fn lookup_object(srv: Server&, client_slot: i32, obj_id: u32) -> ObjectEntry? {
  srv.objects.get(object_key(client_slot, obj_id))
}

// Removes a client's wire object entry in `O(1)` via `owned_ids` swap-remove and optionally
// sends `wl_display.delete_id` so the client may reuse the ID.
//
// **Parameters**
//
// - `srv` — Server owning the wire object table and client slots.
// - `tx` — Shared transmit byte pool.
// - `client_slot` — Owning client slot index.
// - `obj_id` — Wayland object ID to destroy.
// - `notify_client` — When `true`, emits `wl_display.delete_id` for client-allocated IDs.
fn destroy_object(srv: Server&, tx: slice_pool<u8>&, client_slot: i32, obj_id: u32, notify_client: bool) {
  let key = object_key(client_slot, obj_id);

  let owned_idx: i32 = {
    let entry = srv.objects.get(key);
    if entry { entry.owned_idx } else { -1 }
  };

  if owned_idx >= 0 && srv.objects.remove(key) {
    let c .= srv.clients[client_slot];
    if c.live_objects > 0 {
      c.live_objects -= 1;
    }

    // swap-remove from c.owned_ids in O(1) so disconnect stays proportional to live objects
    if owned_idx < c.owned_ids.len {
      let last_id = c.owned_ids.pop();
      if owned_idx < c.owned_ids.len {
        c.owned_ids[owned_idx] = last_id;

        let swapped = srv.objects.get(object_key(client_slot, last_id));
        if swapped {
          swapped.owned_idx = owned_idx;
        }
      }
    }
  }

  if notify_client && obj_id <= MAX_CLIENT_ID {
    wl::send_display_delete_id(srv.out_buf, DISPLAY_ID, obj_id);
    queue_events(srv, tx, client_slot);
  }
}

// Advertises the globals supported by this server on a new registry.
//
// **Parameters**
//
// - `srv` — Server holding the staging buffer and client table.
// - `tx` — Shared transmit byte pool.
// - `client_slot` — Client slot owning the registry.
// - `registry_id` — Newly bound `wl_registry` object ID.
// - `enable_shm` — Whether the compositor accepts SHM buffers.
fn advertise_globals(srv: Server&, tx: slice_pool<u8>&, client_slot: i32, registry_id: u32, enable_shm: bool) {
  wl::send_registry_global(
    srv.out_buf,
    registry_id,
    GLOBAL_COMPOSITOR,
    wl::COMPOSITOR_INTERFACE,
    wl::COMPOSITOR_VERSION,
  );

  wl::send_registry_global(
    srv.out_buf,
    registry_id,
    GLOBAL_XDG_WM_BASE,
    xdg::WM_BASE_INTERFACE,
    xdg::WM_BASE_VERSION,
  );

  if enable_shm {
    wl::send_registry_global(
      srv.out_buf,
      registry_id,
      GLOBAL_SHM,
      wl::SHM_INTERFACE,
      wl::SHM_VERSION,
    );
  }

  queue_events(srv, tx, client_slot);
}

// Returns the total number of live wire objects across all connected clients.
//
// **Parameters**
//
// - `srv` — Server owning the wire object table.
//
// **Returns**
//
// Live wire object count in `srv.objects`.
fn object_count(srv: Server&) -> i64 { srv.objects.count }
