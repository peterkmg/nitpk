// Per-client Wayland wire object table.
namespace server;

// Protocol object binding stored in the server's wire object dictionary.
enum Object {
  Display,
  Registry { slot: i32, gen: u32 },
  Fixes,
  Seat,
  Pointer { gen: u32 },
  Keyboard { gen: u32 },
  Callback,
  Compositor,
  Shm,
  Dmabuf,
  DmaParams { slot: i32, gen: u32 },
  DmaFeedback,
  Output { gen: u32 },
  ShmPool { slot: i32, gen: u32 },
  Buffer { slot: i32, gen: u32 },
  Surface { slot: i32, gen: u32 },
  Region { slot: i32, gen: u32 },
  Subcompositor,
  Subsurface { slot: i32, gen: u32 },
  Viewporter,
  Viewport { slot: i32, gen: u32 },
  FractionalManager,
  FractionalScale { slot: i32, gen: u32 },
  DecorationManager,
  Decoration { slot: i32, gen: u32 },
  DataDeviceManager,
  DataOffer { slot: i32, gen: u32 },
  DataDevice { slot: i32, gen: u32 },
  DataSource { slot: i32, gen: u32 },
  XdgWmBase { slot: i32, gen: u32 },
  XdgPositioner { slot: i32, gen: u32 },
  XdgSurface { slot: i32, gen: u32 },
  XdgToplevel { slot: i32, gen: u32 },
  XdgPopup { slot: i32, gen: u32 },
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
  guard obj_id > wire::DISPLAY_ID && obj_id <= wire::MAX_CLIENT_ID else {
    srv.post_error(tx, client_slot, wire::DISPLAY_ID, wl::DISPLAY_ERROR_INVALID_OBJECT, "invalid new object id");
    return false;
  }

  // if client skipped ahead past next_client_id, post invalid_object error (reusing deleted IDs is allowed)
  guard obj_id <= srv.clients[client_slot].next_client_id else {
    srv.post_error(
      tx,
      client_slot,
      wire::DISPLAY_ID,
      wl::DISPLAY_ERROR_INVALID_OBJECT,
      "skipped object id allocation",
    );

    return false;
  }

  // if client reached MAX_CLIENT_OBJS (also client.owned_ids cap of 1024), post no_memory error and fail
  guard srv.clients[client_slot].live_objects < MAX_CLIENT_OBJS else {
    srv.post_error(tx, client_slot, wire::DISPLAY_ID, wl::DISPLAY_ERROR_NO_MEMORY, "client object limit exceeded");
    return false;
  }

  let key = object_key(client_slot, obj_id);

  // if object id is already live for this client, post invalid_object error and fail
  guard !srv.objects.contains(key) else {
    srv.post_error(tx, client_slot, wire::DISPLAY_ID, wl::DISPLAY_ERROR_INVALID_OBJECT, "object id already in use");
    return false;
  }

  let client .= srv.clients[client_slot];
  if obj_id == client.next_client_id && client.next_client_id < wire::MAX_CLIENT_ID {
    client.next_client_id += 1;
  }

  srv.insert_binding(client_slot, obj_id, obj, version);

  return true;
}

// Allocate the lowest free ID in the server namespace. The live object cap bounds the search.
//
// **Parameters**
//
// - `srv` — Wire table and client resources.
// - `tx` — Output queue for limit errors.
// - `slot` — Recipient of the new object.
// - `obj` — Protocol object associated with the ID.
// - `version` — Version inherited from the creating resource.
//
// **Returns**
//
// A server ID or zero after posting a fatal object limit error.
fn bind_server_object(srv: Server&, tx: slice_pool<u8>&, slot: i32, obj: Object, version: u32) -> u32 {
  guard srv.clients[slot].live_objects < MAX_CLIENT_OBJS else {
    srv.post_error(tx, slot, wire::DISPLAY_ID, wl::DISPLAY_ERROR_NO_MEMORY, "client object limit exceeded");
    return 0;
  }

  var id = wire::MAX_CLIENT_ID + 1;
  while srv.objects.contains(object_key(slot, id)) { id += 1; }

  srv.insert_binding(slot, id, obj, version);
  return id;
}

fn insert_binding(srv: Server&, client_slot: i32, obj_id: u32, obj: Object, version: u32) {
  let client .= srv.clients[client_slot];
  let owned_idx = client.owned_ids.len as i32;
  client.owned_ids.push(obj_id);
  client.track_input_change(obj);
  client.live_objects += 1;

  srv.objects.insert(object_key(client_slot, obj_id), ObjectEntry { obj, version, owned_idx });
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

// Only input bindings and swap-removals that move them invalidate focused device lists.
fn track_input_change(client: Client&, obj: Object) {
  match obj {
    Pointer _ => { client.input_revision += 1; },
    Keyboard _ => { client.input_revision += 1; },
    _ => {},
  }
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

  let entry = srv.objects.get(key);
  if entry && entry.owned_idx >= 0 {
    let owned_idx = entry.owned_idx;
    let client .= srv.clients[client_slot];
    client.track_input_change(entry.obj);
    let _ = srv.objects.remove(key);
    if client.live_objects > 0 {
      client.live_objects -= 1;
    }

    // swap-remove from client.owned_ids in O(1) so disconnect stays proportional to live objects
    if owned_idx < client.owned_ids.len {
      let last_id = client.owned_ids.pop();
      if owned_idx < client.owned_ids.len {
        client.owned_ids[owned_idx] = last_id;

        let swapped = srv.objects.get(object_key(client_slot, last_id));
        if swapped {
          swapped.owned_idx = owned_idx;
          client.track_input_change(swapped.obj);
        }
      }
    }
  }

  if notify_client && obj_id <= wire::MAX_CLIENT_ID {
    wl::send_display_delete_id(srv.out_buf, wire::DISPLAY_ID, obj_id);
    srv.queue_events(tx, client_slot);
  }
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
