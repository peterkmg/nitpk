// In-process Wayland compositor harness and session helpers for goosetest suites.
namespace harness;

import binary;
import slice_pool;

import .events;
import goosetest;
import src.core.dispatch;
import src.core.state;
import src.io.span;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.wire.client;
import src.wire.codec;
import src.wire.objects;
import src.wire.server;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

// Object role tracked by `Session` for unambiguous decoding of emitted server events.
enum TrackKind {
  Callback,
  XdgSurface,
  Toplevel,
  Popup,
}

// Association between a client-allocated object ID and its expected event interface.
struct TrackedId {
  id: u32,
  kind: TrackKind,
}

// Decoded `wl_registry.global` event fields.
struct GlobalEvent {
  name: u32,
  version: u32,
  is_compositor: bool,
  is_wm_base: bool,
}

// Decoded `xdg_surface.configure` event fields.
struct XdgConfigureEvent {
  xdg_id: u32,
  serial: u32,
}

// Decoded `xdg_toplevel.configure` event fields.
struct ToplevelConfigureEvent {
  role_id: u32,
  width: i32,
  height: i32,
  maximized: bool,
  fullscreen: bool,
}

// Decoded `xdg_popup.configure` event fields.
struct PopupConfigureEvent {
  role_id: u32,
  x: i32,
  y: i32,
  width: i32,
  height: i32,
}

// Grouped object IDs for a surface and its optional xdg shell wrappers.
struct SurfaceIds {
  wl_id: u32,
  xdg_id: u32 = 0,
  role_id: u32 = 0,
}

// Declarative parameters for creating an `xdg_positioner` and attaching an `xdg_popup`.
struct PopupSpec {
  width: i32 = 100,
  height: i32 = 80,
  set_anchor_rect: bool = true,
  anchor_x: i32 = 0,
  anchor_y: i32 = 0,
  anchor_w: i32 = 50,
  anchor_h: i32 = 30,
  offset_x: i32 = 0,
  offset_y: i32 = 0,
  anchor: u32 = 0,
  gravity: u32 = 0,
  constraint: u32 = 0,
}

// Synthetic in-process Wayland client state and decoded outbound event log.
root struct Session {
  slot: i32 = -1,
  next_id: u32 = 2,
  registry: u32 = 0,
  compositor: u32 = 0,
  wm_base: u32 = 0,
  req: u8[>..] = [],
  tracked: TrackedId[>..] = [],
  has_error: bool = false,
  error_id: u32 = 0,
  error_code: u32 = 0,
  deleted_ids: u32[>..] = [],
  done_callbacks: u32[>..] = [],
  done_timestamps: u32[>..] = [],
  globals: GlobalEvent[>..] = [],
  xdg_configures: XdgConfigureEvent[>..] = [],
  toplevel_configures: ToplevelConfigureEvent[>..] = [],
  popup_configures: PopupConfigureEvent[>..] = [],
  popup_dones: u32[>..] = [],
  toplevel_closes: u32[>..] = [],
  ping_serials: u32[>..] = [],
}

// Allocates the next dense client-side Wayland object ID for `s`.
//
// **Parameters**
//
// - `s` — Synthetic client session.
//
// **Returns**
//
// Fresh client-allocated Wayland object ID (`>= 2`).
fn alloc_id(s: Session&) -> u32 {
  let id = s.next_id;
  s.next_id += 1;
  return id;
}

// Records or updates the expected event interface for `id` so `flush` decodes events unambiguously.
//
// **Parameters**
//
// - `s` — Synthetic client session.
// - `id` — Wayland object ID to track.
// - `kind` — Expected event interface for `id`.
fn track(s: Session&, id: u32, kind: TrackKind) {
  for &entry in s.tracked {
    if entry.id == id {
      entry.kind = kind;
      return;
    }
  }

  s.tracked.push(TrackedId {
    id,
    kind
  });
}

// Looks up the tracked event interface for `id`.
//
// **Parameters**
//
// - `s` — Synthetic client session.
// - `id` — Wayland object ID from an emitted event header.
//
// **Returns**
//
// Matching `TrackKind` and `true` if tracked, or `(TrackKind.Callback, false)` otherwise.
fn lookup_track(s: Session&, id: u32) -> TrackKind, bool {
  for i in s.tracked.len {
    if s.tracked[i].id == id {
      return s.tracked[i].kind, true;
    }
  }

  return TrackKind.Callback, false;
}

// Clears all decoded event arrays and error flags on `s` without resetting object bindings.
//
// **Parameters**
//
// - `s` — Synthetic client session whose event log is cleared.
fn clear_events(s: Session&) {
  s.has_error = false;
  s.error_id = 0;
  s.error_code = 0;
  s.deleted_ids.clear();
  s.done_callbacks.clear();
  s.done_timestamps.clear();
  s.globals.clear();
  s.xdg_configures.clear();
  s.toplevel_configures.clear();
  s.popup_configures.clear();
  s.popup_dones.clear();
  s.toplevel_closes.clear();
  s.ping_serials.clear();
}

// Attaches a synthetic in-process client (`fd = -1`) with `wl_display` pre-bound at ID 1.
//
// **Parameters**
//
// - `srv` — Wire server receiving the synthetic client slot.
// - `s` — Session reset and bound to the newly allocated client slot.
fn attach_client(srv: wire::Server&, s: Session&) {
  var slot: i32 = -1;
  var gen: u32 = 1;
  if srv.free_clients.len > 0 {
    slot = srv.free_clients.pop() as i32;
    gen = wire::next_client_gen(srv.clients[slot].gen);
    wire::reset_client_slot(srv.clients[slot], gen, -1);
  } else {
    slot = srv.clients.len as i32;
    srv.clients.push(wire::Client {
      active: true,
      gen: 1,
      fd: -1,
      ..
    });
  }

  srv.live_clients += 1;
  srv.clients[slot].owned_ids.push(wire::DISPLAY_ID);
  srv.clients[slot].live_objects = 1;
  srv.objects.insert(
    wire::obj_key(slot, wire::DISPLAY_ID),
    wire::ObjectEntry {
      obj: wire::Object.Display,
      version: 1,
      owned_idx: 0,
    },
  );

  s.slot = slot;
  s.next_id = 2;
  s.registry = 0;
  s.compositor = 0;
  s.wm_base = 0;
  s.req.clear();
  s.tracked.clear();
  clear_events(s);
}

// Appends staged requests in `s.req` into `rx`, drains all complete frames through `core::drain_client_messages`,
// and decodes every emitted event from `tx` into `s`.
//
// **Parameters**
//
// - `srv` — Wire server owning client slots and wire objects.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `s` — Synthetic client session whose staged requests are sent.
//
// **Returns**
//
// `true` if bytes queued and all emitted server events decoded cleanly, `false` otherwise.
fn flush(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  s: Session&,
) -> bool {
  if s.req.len > 0 {
    let ok = io::append_span_bytes(rx, srv.clients[s.slot].recv, s.req, wire::RECV_BUF_CAP, wire::RECV_BUF_CAP);
    s.req.clear();

    // if receive buffer rejected staged request bytes, fail flush
    guard ok else { return false; }
  }

  loop {
    let more = core::drain_client_messages(srv, rx, tx, state, s.slot);
    if !more {
      break;
    }
  }

  return drain_outbound(srv, tx, s);
}

// Attaches a synthetic client, binds `wl_registry`, `wl_compositor` v1, and `xdg_wm_base` v1,
// and clears setup events so `s` starts clean.
// Generic `C` avoids eager non-local-return checking when a target does not call every helper.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Wire server.
// - `rx` — Receive byte pool.
// - `tx` — Transmit byte pool.
// - `state` — Protocol state.
// - `s` — Synthetic client session.
fn open_session<C>(
  t: C&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  s: Session&,
) {
  attach_client(srv, s);
  s.registry = alloc_id(s);
  wl_req::req_display_get_registry(s.req, wire::DISPLAY_ID, s.registry);
  t.assert_true(flush(srv, rx, tx, state, s));

  s.compositor = alloc_id(s);
  s.wm_base = alloc_id(s);
  wl_req::req_registry_bind(s.req, s.registry, wire::GLOBAL_COMPOSITOR, wl::COMPOSITOR_INTERFACE, 1, s.compositor);
  wl_req::req_registry_bind(s.req, s.registry, wire::GLOBAL_XDG_WM_BASE, xdg::WM_BASE_INTERFACE, 1, s.wm_base);
  t.assert_true(flush(srv, rx, tx, state, s));
  t.assert_false(s.has_error);
  clear_events(s);
}

// Tears down `s` and asserts that zero core objects, wire objects, and clients remain live.
// Generic `C` avoids eager non-local-return checking when a target does not call every helper.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Wire server.
// - `rx` — Receive byte pool.
// - `tx` — Transmit byte pool.
// - `state` — Protocol state.
// - `s` — Synthetic client session.
fn close_session<C>(
  t: C&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  s: Session&,
) {
  core::teardown_client(srv, rx, tx, state, s.slot);
  t.assert_eq(0, core::live_core_object_count(state));
  t.assert_eq(0, wire::live_wire_object_count(srv));
  t.assert_eq(0, srv.live_clients);
}

// Sends a `wl_display.sync` roundtrip, flushes, and checks that the callback completed without error.
//
// **Parameters**
//
// - `srv` — Wire server.
// - `rx` — Receive byte pool.
// - `tx` — Transmit byte pool.
// - `state` — Protocol state.
// - `s` — Synthetic client session.
//
// **Returns**
//
// `true` if the matching callback arrived without an error, `false` otherwise.
fn sync(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  s: Session&,
) -> bool {
  let cb = alloc_id(s);
  track(s, cb, TrackKind.Callback);
  wl_req::req_display_sync(s.req, wire::DISPLAY_ID, cb);

  // if flush failed or server posted a protocol error, sync failed
  guard flush(srv, rx, tx, state, s) && !s.has_error else { return false; }

  for id in s.done_callbacks {
    if id == cb {
      return true;
    }
  }

  return false;
}

// Queues `wl_compositor.create_surface` and `xdg_wm_base.get_xdg_surface` without a role.
//
// **Parameters**
//
// - `s` — Synthetic client session.
//
// **Returns**
//
// Allocated surface and wrapper IDs with no role.
fn create_xdg_surface(s: Session&) -> SurfaceIds {
  let wl_id = alloc_id(s);
  let xdg_id = alloc_id(s);
  track(s, xdg_id, TrackKind.XdgSurface);
  wl_req::req_compositor_create_surface(s.req, s.compositor, wl_id);
  xdg_req::req_wm_base_get_xdg_surface(s.req, s.wm_base, xdg_id, wl_id);
  return SurfaceIds {
    wl_id,
    xdg_id
  };
}

// Queues `xdg_surface.get_toplevel` for an existing roleless `xdg_surface`.
//
// **Parameters**
//
// - `s` — Synthetic client session.
// - `ids` — Surface IDs updated with the new role ID.
fn attach_toplevel(s: Session&, ids: SurfaceIds&) {
  let role_id = alloc_id(s);
  track(s, role_id, TrackKind.Toplevel);
  xdg_req::req_surface_get_toplevel(s.req, ids.xdg_id, role_id);
  ids.role_id = role_id;
}

// Queues `wl_surface`, `xdg_surface`, and `xdg_toplevel` creation in one call.
//
// **Parameters**
//
// - `s` — Synthetic client session.
//
// **Returns**
//
// Allocated surface, wrapper and role IDs.
fn create_toplevel(s: Session&) -> SurfaceIds {
  var ids = create_xdg_surface(s);
  attach_toplevel(s, ids);
  return ids;
}

// Creates a toplevel, performs the initial commit, flushes, and returns its configure serial.
// Generic `C` avoids eager non-local-return checking when a target does not call every helper.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Wire server.
// - `rx` — Receive byte pool.
// - `tx` — Transmit byte pool.
// - `state` — Protocol state.
// - `s` — Synthetic client session.
//
// **Returns**
//
// Surface IDs and the initial configure serial.
fn create_configured_toplevel<C>(
  t: C&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  s: Session&,
) -> SurfaceIds, u32 {
  let ids = create_toplevel(s);
  wl_req::req_surface_commit(s.req, ids.wl_id);
  t.assert_true(flush(srv, rx, tx, state, s));
  t.assert_false(s.has_error);

  let serial, found = latest_configure_serial(s, ids.xdg_id);
  t.assert_true(found);
  t.assert_ne(0, serial);
  return ids, serial;
}

// Creates a temporary `xdg_positioner` from `spec`, attaches an `xdg_popup` to `ids`, and destroys the positioner.
//
// **Parameters**
//
// - `s` — Synthetic client session.
// - `ids` — Popup surface IDs updated with the new role ID.
// - `parent_xdg_id` — Parent xdg_surface ID.
// - `spec` — Positioner geometry and constraints.
fn attach_popup(s: Session&, ids: SurfaceIds&, parent_xdg_id: u32, spec: PopupSpec) {
  let pos = alloc_id(s);
  xdg_req::req_wm_base_create_positioner(s.req, s.wm_base, pos);
  xdg_req::req_positioner_set_size(s.req, pos, spec.width, spec.height);

  if spec.set_anchor_rect {
    xdg_req::req_positioner_set_anchor_rect(s.req, pos, spec.anchor_x, spec.anchor_y, spec.anchor_w, spec.anchor_h);
  }

  if spec.offset_x != 0 || spec.offset_y != 0 {
    xdg_req::req_positioner_set_offset(s.req, pos, spec.offset_x, spec.offset_y);
  }

  if spec.anchor != 0 {
    xdg_req::req_positioner_set_anchor(s.req, pos, spec.anchor);
  }

  if spec.gravity != 0 {
    xdg_req::req_positioner_set_gravity(s.req, pos, spec.gravity);
  }

  if spec.constraint != 0 {
    xdg_req::req_positioner_set_constraint_adjustment(s.req, pos, spec.constraint);
  }

  let role_id = alloc_id(s);
  track(s, role_id, TrackKind.Popup);
  xdg_req::req_surface_get_popup(s.req, ids.xdg_id, role_id, parent_xdg_id, pos);
  xdg_req::req_positioner_destroy(s.req, pos);
  ids.role_id = role_id;
}

// Returns the most recent `xdg_surface.configure` serial decoded for `xdg_id`.
//
// **Parameters**
//
// - `s` — Synthetic client session.
// - `xdg_id` — Target xdg_surface ID.
//
// **Returns**
//
// Latest matching serial and `true`.
// `(0, false)` if no configure was recorded.
fn latest_configure_serial(s: Session&, xdg_id: u32) -> u32, bool {
  var serial: u32 = 0;
  var found = false;
  for ev in s.xdg_configures {
    if ev.xdg_id == xdg_id {
      serial = ev.serial;
      found = true;
    }
  }

  return serial, found;
}

// Counts how many `xdg_surface.configure` events were decoded for `xdg_id`.
//
// **Parameters**
//
// - `s` — Synthetic client session.
// - `xdg_id` — Target xdg_surface ID.
//
// **Returns**
//
// Number of matching configure events.
fn count_configures(s: Session&, xdg_id: u32) -> i64 {
  var n: i64 = 0;
  for ev in s.xdg_configures {
    if ev.xdg_id == xdg_id {
      n += 1;
    }
  }

  return n;
}

// Asserts that `s` received a fatal `wl_display.error` matching `expected_id` and `expected_code`.
// Generic `C` avoids eager non-local-return checking when a target does not call every helper.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Wire server.
// - `s` — Synthetic client session.
// - `expected_id` — Expected offending object ID.
// - `expected_code` — Expected protocol error code.
fn assert_error<C>(
  t: C&,
  srv: wire::Server&,
  s: Session&,
  expected_id: u32,
  expected_code: u32,
) {
  t.assert_true(s.has_error);
  t.assert_eq(expected_id, s.error_id);
  t.assert_eq(expected_code, s.error_code);
  t.assert_true(srv.clients[s.slot].closing);
}
