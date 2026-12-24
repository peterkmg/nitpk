// Lifecycle handlers and dispatcher for wl_registry tombstones and wl_fixes v1-v2.
namespace wayland;

// Tombstoned dynamic global awaiting `wl_fixes.ack_global_remove` from live registries.
struct RemovedGlobal {
  active: bool = false,
  gen: u32 = 0,
  next_free: i32 = -1,
  name: u32 = 0,
  kind: GlobalKind = GlobalKind.Output,
  max_version: u32 = 0,
  pending_registries: i32 = 0,
}

// Per-registry link to a tombstoned global awaiting acknowledgement from that registry.
struct RegistryTombstone {
  active: bool = false,
  gen: u32 = 0,
  next_free: i32 = -1,
  removed: ds::Handle = ds::Handle {},
  link: ds::HandleLink = ds::HandleLink {},
}

// Core `wl_registry` entity tracking unacknowledged dynamic global removals for one binding.
struct Registry {
  active: bool = false,
  gen: u32 = 0,
  next_free: i32 = -1,
  client_slot: i32 = -1,
  object_id: u32 = 0,
  tombstones: ds::HandleList = ds::HandleList {},
}

// Dynamic global identity passed to per-client removal broadcasts.
struct GlobalRemoval {
  name: u32,
  kind: GlobalKind,
  max_version: u32,
}

// Allocates a `wl_registry` entity and binds `registry_id` in the client's wire object table.
//
// **Parameters**
//
// - `srv` - Wire server owning the object table.
// - `tx` - Shared transmit byte pool.
// - `state` - Core state owning the registry pool.
// - `client_slot` - Owning client slot index.
// - `registry_id` - Newly allocated client object ID for `wl_registry`.
//
// **Returns**
//
// `true` if the wire object and registry slot were created.
// `false` if `server::bind_object` posted a fatal error.
fn create_registry(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  registry_id: u32,
) -> bool {
  let handle = state.registries.next_handle();

  guard srv.bind_object(tx, client_slot, registry_id,
    server::Object.Registry { slot: handle.slot, gen: handle.gen }, 1,
  ) else {
    return false;
  }

  state.registries.commit_slot(Registry {
    active: true,
    gen: handle.gen,
    client_slot: client_slot,
    object_id: registry_id,
    ..
  });

  return true;
}

// Decrements the pending-registry reference count on a removed global and retires it at zero.
//
// **Parameters**
//
// - `state` - Core state owning the removed-global pool.
// - `handle` - Generation-checked handle to the removed global.
fn release_removed_global_ref(state: State&, handle: ds::Handle) {
  let removed = state.removed_globals.live_slot(handle);
  guard removed;

  if removed.pending_registries > 0 {
    removed.pending_registries -= 1;
  }

  if removed.pending_registries == 0 {
    state.removed_globals.release_slot(handle);
  }
}

// Attaches a tombstoned global reference to the head of `reg_handle`'s pending list.
//
// **Parameters**
//
// - `state` - Core state owning registries, tombstones, and removed globals.
// - `reg_handle` - Validated live registry handle.
// - `removed_handle` - Live removed-global tombstone handle.
fn attach_registry_tombstone(state: State&, reg_handle: ds::Handle, removed_handle: ds::Handle) {
  let reg = state.registries.live_slot(reg_handle);
  guard reg;

  let node_handle = state.registry_tombstones.next_handle();
  state.registry_tombstones.commit_slot(RegistryTombstone {
    active: true,
    gen: node_handle.gen,
    removed: removed_handle,
    ..
  });

  reg.tombstones.list_push_front(
    state.registry_tombstones, node_handle, state.registry_tombstones.items[node_handle.slot],
  );

  let removed = state.removed_globals.live_slot(removed_handle);
  if removed { removed.pending_registries += 1; }
}

// Releases a `wl_registry` slot and retires any tombstoned globals that were waiting only on it.
//
// **Parameters**
//
// - `state` - Core state owning the registry and removed-global pools.
// - `handle` - Generation-checked registry handle being destroyed or disconnected.
//
// **Returns**
//
// `true` if the registry slot was live and released.
// `false` for a stale or already-released handle.
fn release_registry(state: State&, handle: ds::Handle) -> bool {
  let reg = state.registries.live_slot(handle);
  guard reg else { return false; }

  var cur = reg.tombstones.list_take_all();
  while cur.is_set() {
    let node = state.registry_tombstones.live_slot(cur);
    guard node else { break; }

    let next = node.link.next;
    let removed = node.removed;

    state.registry_tombstones.release_slot(cur);
    state.release_removed_global_ref(removed);
    cur = next;
  }

  state.registries.release_slot(handle);

  return true;
}

// Allocates a tombstoned global record for a dynamic global removed while live registries exist.
//
// **Parameters**
//
// - `state` - Core state owning the removed-global pool.
// - `name` - Unique numeric name of the removed global.
// - `kind` - Dynamic global interface kind.
// - `max_version` - Maximum version advertised before removal.
//
// **Returns**
//
// Generation-checked handle to the newly allocated `RemovedGlobal` entry.
fn alloc_removed_global(state: State&, name: u32, kind: GlobalKind, max_version: u32) -> ds::Handle {
  let handle = state.removed_globals.next_handle();

  state.removed_globals.commit_slot(RemovedGlobal {
    active: true,
    gen: handle.gen,
    name: name,
    kind: kind,
    max_version: max_version,
    ..
  });

  return handle;
}

// Notifies all live registries owned by `slot` of a removed global and attaches tombstones.
fn notify_client_global_remove(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  slot: i32,
  removed: GlobalRemoval,
  tombstone: ds::Handle&,
) {
  for id in srv.clients[slot].owned_ids {
    let entry = srv.lookup_object(slot, id);
    guard entry else { continue; }

    match entry.obj {
      Registry bound => {
        let reg_handle = ds::Handle { slot: bound.slot, gen: bound.gen };
        guard state.registries.is_live(reg_handle) else { continue; }

        if !tombstone.is_set() {
          tombstone = state.alloc_removed_global(removed.name, removed.kind, removed.max_version);
        }

        state.attach_registry_tombstone(reg_handle, tombstone);
        wl::send_registry_global_remove(srv.out_buf, id, removed.name);
      },
      _ => {},
    }
  }

  srv.queue_events(tx, slot);
}

// Broadcasts `wl_registry.global_remove` to all active non-closing registries and records per-registry tombstones.
//
// **Parameters**
//
// - `srv` - Wire server owning clients and wire objects.
// - `tx` - Shared transmit byte pool.
// - `state` - Core state owning registries and tombstoned globals.
// - `name` - Numeric name of the removed dynamic global.
// - `kind` - Dynamic global kind retained for late-bind validation before retirement.
// - `max_version` - Maximum interface version advertised for the global.
fn broadcast_global_remove(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  name: u32,
  kind: GlobalKind,
  max_version: u32,
) {
  let removed = GlobalRemoval { name: name, kind: kind, max_version: max_version };
  var tombstone = ds::Handle {};

  for &client, i in srv.clients {
    if !client.active || client.closing { continue; }
    srv.notify_client_global_remove(tx, state, i as i32, removed, tombstone);
  }
}

// Finds the pending tombstone link node matching `name` on `reg_handle`.
//
// **Parameters**
//
// - `state` - Core state owning registries, link nodes, and removed globals.
// - `reg_handle` - Validated live registry handle.
// - `name` - Global name to search for.
//
// **Returns**
//
// Matching `RegistryTombstone` handle and its `RemovedGlobal` handle, or empty handles if absent.
fn find_registry_tombstone(state: State&, reg_handle: ds::Handle, name: u32) -> ds::Handle, ds::Handle {
  let reg = state.registries.live_slot(reg_handle);
  guard reg else { return ds::Handle {}, ds::Handle {}; }

  var cur = reg.tombstones.first;
  while cur.is_set() {
    let node = state.registry_tombstones.live_slot(cur);
    guard node else { break; }

    let removed_handle = node.removed;
    let next = node.link.next;
    let removed = state.removed_globals.live_slot(removed_handle);
    if removed && removed.name == name {
      return cur, removed_handle;
    }

    cur = next;
  }

  return ds::Handle {}, ds::Handle {};
}

// Unlinks and releases one `RegistryTombstone` node from `reg_handle`.
//
// **Parameters**
//
// - `state` - Core state owning registries and tombstone link nodes.
// - `reg_handle` - Owning live registry handle.
// - `node_handle` - Live `RegistryTombstone` handle to unlink.
fn unlink_registry_tombstone(state: State&, reg_handle: ds::Handle, node_handle: ds::Handle) {
  let node = state.registry_tombstones.live_slot(node_handle);
  guard node;

  let reg = state.registries.live_slot(reg_handle);
  if reg {
    reg.tombstones.list_unlink(state.registry_tombstones, node_handle, node);
  } else {
    ds::list_detach_neighbors(state.registry_tombstones, node);
  }

  state.registry_tombstones.release_slot(node_handle);
}

// Resolves a late `wl_registry.bind` against a global still tombstoned on the requesting registry.
// Creates an inert resource without sending events so async bind-vs-remove races do not kill the client,
// or posts `invalid_object` if the global name is neither live nor tombstoned on this registry.
//
// **Parameters**
//
// - `srv` - Wire server owning the object table.
// - `tx` - Shared transmit byte pool.
// - `state` - Core state owning registries and tombstoned globals.
// - `call` - Request metadata for the requesting `wl_registry`.
// - `req` - Decoded `wl_registry.bind` request.
fn bind_tombstoned_global(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: wl::RegistryBind,
) {
  let _, removed_handle = state.find_registry_tombstone(call.handle, req.name);
  let removed = state.removed_globals.live_slot(removed_handle);
  guard removed else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown global binding");
    return;
  }

  match removed.kind {
    Output => {
      // copy scalar fields before validate_global_bind mutates srv.out_buf while req holds a view
      let id = req.id;
      let version = req.version;
      guard srv.validate_global_bind(tx, call, req, wl::OUTPUT_INTERFACE, removed.max_version);

      let obj = server::Object.Output { gen: removed.name };
      let _ = srv.bind_object(tx, call.client_slot, id, obj, version);
    },
  }
}

fn resolve_registry(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call, id: u32) -> ds::Handle {
  let handle, ok = srv.resolve_object(state, call.client_slot, id, ObjectKind.Registry);
  guard ok else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "invalid registry object");
    return ds::Handle {};
  }

  return handle;
}

// Decodes and executes `wl_fixes` v1-v2 requests (`destroy`, `destroy_registry`, `ack_global_remove`).
//
// **Parameters**
//
// - `srv` - Wire server owning the object table.
// - `tx` - Shared transmit byte pool.
// - `state` - Core state owning registries and tombstoned globals.
// - `call` - Request metadata targeting the `wl_fixes` object.
// - `reader` - Payload reader positioned at the request arguments.
//
// **Returns**
//
// `DispatchResult.Ok`, `BadArgs`, or `BadOpcode`.
fn dispatch_fixes(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::FIXES_REQ_DESTROY => {
      guard wl::decode_fixes_destroy(reader) else { return DispatchResult.BadArgs; }

      srv.destroy_object(tx, call.client_slot, call.obj_id, true);
    },
    wl::FIXES_REQ_DESTROY_REGISTRY => {
      let req, ok = wl::decode_fixes_destroy_registry(reader);
      guard ok else { return DispatchResult.BadArgs; }

      let reg_handle = srv.resolve_registry(tx, state, call, req.registry);
      guard reg_handle.is_set() else { return DispatchResult.Ok; }

      let _ = state.release_registry(reg_handle);
      srv.destroy_object(tx, call.client_slot, req.registry, true);
    },
    wl::FIXES_REQ_ACK_GLOBAL_REMOVE => {
      let req, ok = wl::decode_fixes_ack_global_remove(reader);
      guard ok else { return DispatchResult.BadArgs; }

      let reg_handle = srv.resolve_registry(tx, state, call, req.registry);
      guard reg_handle.is_set() else { return DispatchResult.Ok; }

      let node_handle, removed_handle = state.find_registry_tombstone(reg_handle, req.name);
      guard node_handle.is_set() else {
        post_error(srv, tx, call, wl::FIXES_ERROR_INVALID_ACK_REMOVE, "invalid global removal acknowledgement");
        return DispatchResult.Ok;
      }

      state.unlink_registry_tombstone(reg_handle, node_handle);
      state.release_removed_global_ref(removed_handle);
    },
    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}
