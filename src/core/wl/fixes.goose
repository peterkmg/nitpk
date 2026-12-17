// Lifecycle handlers and dispatcher for wl_registry tombstones and wl_fixes v1-v2.
namespace core;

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
// `false` if `wire::bind_object` posted a fatal error.
fn create_registry(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  client_slot: i32,
  registry_id: u32,
) -> bool {
  let handle = next_handle(state.registries, state.free_registries);

  // bind_object posts the wire error on failure, so skip slot allocation
  guard wire::bind_object(
    srv,
    tx,
    client_slot,
    registry_id,
    wire::Object.Registry { slot: handle.slot, gen: handle.gen },
    1,
  ) else {
    return false;
  }

  commit_slot(
    state.registries,
    state.free_registries,
    state.live_registries,
    Registry {
      active: true,
      gen: handle.gen,
      client_slot: client_slot,
      object_id: registry_id,
      ..
    },
  );

  return true;
}

// Decrements the pending-registry reference count on a removed global and retires it at zero.
//
// **Parameters**
//
// - `state` - Core state owning the removed-global pool.
// - `handle` - Generation-checked handle to the removed global.
fn release_removed_global_ref(state: State&, handle: Handle) {
  let removed = live_slot(state.removed_globals, handle);
  guard removed;

  if removed.pending_registries > 0 {
    removed.pending_registries -= 1;
  }

  let retire = removed.pending_registries == 0;
  if retire {
    release_slot(state.removed_globals, state.free_removed_globals, state.live_removed_globals, handle);
  }
}

// Attaches a tombstoned global reference to the head of `reg_handle`'s pending list.
//
// **Parameters**
//
// - `state` - Core state owning registries, tombstones, and removed globals.
// - `reg_handle` - Validated live registry handle.
// - `removed_handle` - Live removed-global tombstone handle.
fn attach_registry_tombstone(state: State&, reg_handle: Handle, removed_handle: Handle) {
  var first = Handle {};
  {
    let reg = live_slot(state.registries, reg_handle);
    guard reg else { return; }
    first = reg.first_tombstone;
  }

  let node_handle = next_handle(state.registry_tombstones, state.free_registry_tombstones);
  commit_slot(
    state.registry_tombstones,
    state.free_registry_tombstones,
    state.live_registry_tombstones,
    RegistryTombstone {
      active: true,
      gen: node_handle.gen,
      removed: removed_handle,
      prev: Handle {},
      next: first,
    },
  );

  if is_set(first) {
    let head = live_slot(state.registry_tombstones, first);
    if head { head.prev = node_handle; }
  }

  let reg = live_slot(state.registries, reg_handle);
  if reg { reg.first_tombstone = node_handle; }

  let removed = live_slot(state.removed_globals, removed_handle);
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
fn release_registry(state: State&, handle: Handle) -> bool {
  var cur = Handle {};
  {
    let reg = live_slot(state.registries, handle);
    guard reg else { return false; }

    cur = reg.first_tombstone;
    reg.first_tombstone = Handle {};
  }

  while is_set(cur) {
    var next = Handle {};
    var removed = Handle {};
    {
      let node = live_slot(state.registry_tombstones, cur);
      guard node else { break; }

      next = node.next;
      removed = node.removed;
    }

    release_slot(
      state.registry_tombstones,
      state.free_registry_tombstones,
      state.live_registry_tombstones,
      cur,
    );
    release_removed_global_ref(state, removed);
    cur = next;
  }

  release_slot(state.registries, state.free_registries, state.live_registries, handle);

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
fn alloc_removed_global(state: State&, name: u32, kind: GlobalKind, max_version: u32) -> Handle {
  let handle = next_handle(state.removed_globals, state.free_removed_globals);
  commit_slot(
    state.removed_globals,
    state.free_removed_globals,
    state.live_removed_globals,
    RemovedGlobal {
      active: true,
      gen: handle.gen,
      name: name,
      kind: kind,
      max_version: max_version,
      pending_registries: 0,
    },
  );

  return handle;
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
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  name: u32,
  kind: GlobalKind,
  max_version: u32,
) {
  var tombstone = Handle {};

  for &client, i in srv.clients {
    if !client.active || client.closing { continue; }

    let slot = i as i32;
    for id in client.owned_ids {
      let entry = wire::lookup_object(srv, slot, id);
      guard entry else { continue; }

      match entry.obj {
        Registry bound => {
          let reg_handle = make_handle(bound.slot, bound.gen);
          guard is_live(state.registries, reg_handle) else { continue; }

          if !is_set(tombstone) {
            tombstone = alloc_removed_global(state, name, kind, max_version);
          }

          attach_registry_tombstone(state, reg_handle, tombstone);
          wl::send_registry_global_remove(srv.out_buf, id, name);
        },
        _ => {},
      }
    }

    wire::queue_events(srv, tx, slot);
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
fn find_registry_tombstone(state: State&, reg_handle: Handle, name: u32) -> Handle, Handle {
  var cur = Handle {};
  {
    let reg = live_slot(state.registries, reg_handle);
    guard reg else { return Handle {}, Handle {}; }
    cur = reg.first_tombstone;
  }

  while is_set(cur) {
    let node = live_slot(state.registry_tombstones, cur);
    guard node else { break; }

    let removed_handle = node.removed;
    let next = node.next;
    let removed = live_slot(state.removed_globals, removed_handle);
    if removed && removed.name == name {
      return cur, removed_handle;
    }

    cur = next;
  }

  return Handle {}, Handle {};
}

// Unlinks and releases one `RegistryTombstone` node from `reg_handle`.
//
// **Parameters**
//
// - `state` - Core state owning registries and tombstone link nodes.
// - `reg_handle` - Owning live registry handle.
// - `node_handle` - Live `RegistryTombstone` handle to unlink.
fn unlink_registry_tombstone(state: State&, reg_handle: Handle, node_handle: Handle) {
  var prev = Handle {};
  var next = Handle {};
  {
    let node = live_slot(state.registry_tombstones, node_handle);
    guard node else { return; }

    prev = node.prev;
    next = node.next;
  }

  if is_set(prev) {
    let prev_node = live_slot(state.registry_tombstones, prev);
    if prev_node { prev_node.next = next; }
  } else {
    let reg = live_slot(state.registries, reg_handle);
    if reg { reg.first_tombstone = next; }
  }

  if is_set(next) {
    let next_node = live_slot(state.registry_tombstones, next);
    if next_node { next_node.prev = prev; }
  }

  release_slot(
    state.registry_tombstones,
    state.free_registry_tombstones,
    state.live_registry_tombstones,
    node_handle,
  );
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
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: wl::RegistryBind,
) {
  let _, removed_handle = find_registry_tombstone(state, call.handle, req.name);
  guard is_set(removed_handle) else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown global binding");
    return;
  }

  let removed = live_slot(state.removed_globals, removed_handle);
  guard removed else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown global binding");
    return;
  }

  let kind = removed.kind;
  let max_version = removed.max_version;
  let global_name = removed.name;

  match kind {
    Output => {
      let id = req.id;
      let version = req.version;
      guard validate_global_bind(srv, tx, call, req, wl::OUTPUT_INTERFACE, max_version);

      let obj = wire::Object.Output {
        gen: global_name
      };
      let _ = wire::bind_object(srv, tx, call.client_slot, id, obj, version);
    },
  }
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
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::FIXES_REQ_DESTROY => {
      guard wl::decode_fixes_destroy(reader) else { return DispatchResult.BadArgs; }

      wire::destroy_object(srv, tx, call.client_slot, call.obj_id, true);
    },

    wl::FIXES_REQ_DESTROY_REGISTRY => {
      let req, ok = wl::decode_fixes_destroy_registry(reader);
      guard ok else { return DispatchResult.BadArgs; }

      let reg_handle, reg_ok = resolve_object(srv, state, call.client_slot, req.registry, ObjectKind.Registry);
      guard reg_ok else {
        post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "invalid registry object");
        return DispatchResult.Ok;
      }

      let _ = release_registry(state, reg_handle);
      wire::destroy_object(srv, tx, call.client_slot, req.registry, true);
    },

    wl::FIXES_REQ_ACK_GLOBAL_REMOVE => {
      let req, ok = wl::decode_fixes_ack_global_remove(reader);
      guard ok else { return DispatchResult.BadArgs; }

      let reg_handle, reg_ok = resolve_object(srv, state, call.client_slot, req.registry, ObjectKind.Registry);
      guard reg_ok else {
        post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "invalid registry object");
        return DispatchResult.Ok;
      }

      let node_handle, removed_handle = find_registry_tombstone(state, reg_handle, req.name);
      guard is_set(node_handle) else {
        post_error(srv, tx, call, wl::FIXES_ERROR_INVALID_ACK_REMOVE, "invalid global removal acknowledgement");
        return DispatchResult.Ok;
      }

      unlink_registry_tombstone(state, reg_handle, node_handle);
      release_removed_global_ref(state, removed_handle);
    },

    _ => { return DispatchResult.BadOpcode; },
  }

  return DispatchResult.Ok;
}
