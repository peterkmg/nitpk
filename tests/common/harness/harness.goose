// In-process Wayland compositor harness and session helpers for goosetest suites.
namespace harness;

import binary;
import slice_pool;

import .events;
import .surface;
import .xdg;
import goosetest;
import native.linux;
import src.core.dispatch;
import src.core.state;
import src.io.span;
import src.proto.wayland;
import src.proto.xdg_shell;
import src.wire.client;
import src.wire.codec;
import src.wire.objects;
import src.wire.server;
import tests.common.os_fd;
import tests.common.proto.wayland_client;
import tests.common.proto.xdg_shell_client;

// Object role tracked by `Session` for unambiguous decoding of emitted server events.
enum TrackKind {
  Registry,
  Callback,
  Shm,
  Buffer,
  XdgSurface,
  Toplevel,
  Popup,
  Seat,
  Pointer,
  DataSource,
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
  is_fixes: bool,
  is_subcompositor: bool,
  is_data_device_manager: bool,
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
  resizing: bool,
}

// Decoded `xdg_popup.configure` event fields.
struct PopupConfigureEvent {
  role_id: u32,
  x: i32,
  y: i32,
  width: i32,
  height: i32,
}

// Synthetic in-process Wayland client state and decoded outbound event log.
root struct Session {
  slot: i32 = -1,
  next_id: u32 = 2,
  registry: u32 = 0,
  compositor: u32 = 0,
  compositor_version: u32 = 1,
  wm_base: u32 = 0,
  req: u8[>..] = [],
  tracked: TrackedId[>..] = [],
  has_error: bool = false,
  press_serial: u32 = 0,
  error_id: u32 = 0,
  error_code: u32 = 0,
  deleted_ids: u32[>..] = [],
  released_buffers: u32[>..] = [],
  done_callbacks: u32[>..] = [],
  done_timestamps: u32[>..] = [],
  globals: GlobalEvent[>..] = [],
  removed_globals: u32[>..] = [],
  xdg_configures: XdgConfigureEvent[>..] = [],
  toplevel_configures: ToplevelConfigureEvent[>..] = [],
  popup_configures: PopupConfigureEvent[>..] = [],
  popup_dones: u32[>..] = [],
  toplevel_closes: u32[>..] = [],
  ping_serials: u32[>..] = [],
  cancelled_sources: u32[>..] = [],
}

// Allocates the next dense client-side Wayland object ID for `session`.
//
// **Parameters**
//
// - `session` — Synthetic client session.
//
// **Returns**
//
// Fresh client-allocated Wayland object ID (`>= 2`).
fn alloc_id(session: Session&) -> u32 {
  let id = session.next_id;
  session.next_id += 1;
  return id;
}

// Records or updates the expected event interface for `id` so `flush` decodes events unambiguously.
//
// **Parameters**
//
// - `session` — Synthetic client session.
// - `id` — Wayland object ID to track.
// - `kind` — Expected event interface for `id`.
fn track(session: Session&, id: u32, kind: TrackKind) {
  for &entry in session.tracked {
    if entry.id == id {
      entry.kind = kind;
      return;
    }
  }

  session.tracked.push(TrackedId {
    id,
    kind
  });
}

// Looks up the tracked event interface for `id`.
//
// **Parameters**
//
// - `session` — Synthetic client session.
// - `id` — Wayland object ID from an emitted event header.
//
// **Returns**
//
// Matching `TrackKind` and `true` if tracked, or `(TrackKind.Callback, false)` otherwise.
fn lookup_track(session: Session&, id: u32) -> TrackKind, bool {
  for i in session.tracked.len {
    if session.tracked[i].id == id {
      return session.tracked[i].kind, true;
    }
  }

  return TrackKind.Callback, false;
}

// Clears all decoded event arrays and error flags on `session` without resetting object bindings.
//
// **Parameters**
//
// - `session` — Synthetic client session whose event log is cleared.
fn clear_events(session: Session&) {
  session.has_error = false;
  session.error_id = 0;
  session.press_serial = 0;
  session.error_code = 0;
  session.deleted_ids.clear();
  session.released_buffers.clear();
  session.done_callbacks.clear();
  session.done_timestamps.clear();
  session.globals.clear();
  session.removed_globals.clear();
  session.xdg_configures.clear();
  session.toplevel_configures.clear();
  session.popup_configures.clear();
  session.popup_dones.clear();
  session.toplevel_closes.clear();
  session.ping_serials.clear();
  session.cancelled_sources.clear();
}

// Attaches a synthetic in-process client (`fd = -1`) with `wl_display` pre-bound at ID 1.
//
// **Parameters**
//
// - `srv` — Wire server receiving the synthetic client slot.
// - `session` — Session reset and bound to the newly allocated client slot.
fn attach_client(srv: wire::Server&, session: Session&) {
  var slot: i32 = -1;
  var gen: u32 = 1;
  if srv.free_clients.len > 0 {
    slot = srv.free_clients.pop() as i32;
    gen = wire::next_client_gen(srv.clients[slot].gen);
    wire::activate_client(srv.clients[slot], gen, -1);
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
    wire::object_key(slot, wire::DISPLAY_ID),
    wire::ObjectEntry {
      obj: wire::Object.Display,
      version: 1,
      owned_idx: 0,
    },
  );

  session.slot = slot;
  session.next_id = 2;
  session.registry = 0;
  session.compositor = 0;
  session.wm_base = 0;
  session.req.clear();
  session.tracked.clear();
  clear_events(session);
}

// Appends staged requests in `session.req` into `rx`, drains complete frames through `core::drain_requests`,
// and decodes every emitted event from `tx` into `session`.
//
// **Parameters**
//
// - `srv` — Wire server owning client slots and wire objects.
// - `rx` — Shared receive byte pool.
// - `tx` — Shared transmit byte pool.
// - `state` — Core protocol entity state.
// - `session` — Synthetic client session whose staged requests are sent.
//
// **Returns**
//
// `true` if bytes queued and all emitted server events decoded cleanly, `false` otherwise.
fn flush(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  session: Session&,
) -> bool {
  if session.req.len > 0 {
    let ok = io::append_bytes(rx, srv.clients[session.slot].recv, session.req, wire::RECV_BUF_CAP, wire::RECV_BUF_CAP);
    session.req.clear();

    // if receive buffer rejected staged request bytes, fail flush
    guard ok else { return false; }
  }

  loop {
    let more = core::drain_requests(srv, rx, tx, state, session.slot);
    if !more {
      break;
    }
  }

  return drain_outbound(srv, tx, session);
}

// Attaches a synthetic client, binds `wl_registry`, `wl_compositor`, and `xdg_wm_base` v1,
// and clears setup events so `session` starts clean.
// Generic `C` avoids eager non-local-return checking when a target does not call every helper.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Wire server.
// - `rx` — Receive byte pool.
// - `tx` — Transmit byte pool.
// - `state` — Protocol state.
// - `session` — Synthetic client session.
fn open_session<C>(
  t: C&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  session: Session&,
) {
  attach_client(srv, session);
  session.registry = alloc_id(session);
  wl_req::req_display_get_registry(session.req, wire::DISPLAY_ID, session.registry);
  t.assert_true(flush(srv, rx, tx, state, session));

  session.compositor = alloc_id(session);
  session.wm_base = alloc_id(session);
  wl_req::req_registry_bind(
    session.req,
    session.registry,
    core::GLOBAL_COMPOSITOR,
    wl::COMPOSITOR_INTERFACE,
    session.compositor_version,
    session.compositor,
  );
  wl_req::req_registry_bind(
    session.req,
    session.registry,
    core::GLOBAL_XDG_WM_BASE,
    xdg::WM_BASE_INTERFACE,
    1,
    session.wm_base,
  );
  t.assert_true(flush(srv, rx, tx, state, session));
  t.assert_false(session.has_error);
  clear_events(session);
}

// Tears down `session` and asserts that zero core objects, wire objects, and clients remain live.
// Generic `C` avoids eager non-local-return checking when a target does not call every helper.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Wire server.
// - `rx` — Receive byte pool.
// - `tx` — Transmit byte pool.
// - `state` — Protocol state.
// - `session` — Synthetic client session.
fn close_session<C>(
  t: C&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  session: Session&,
) {
  core::disconnect_client(srv, rx, tx, state, session.slot);
  t.assert_eq(0, core::object_count(state));
  t.assert_eq(0, wire::object_count(srv));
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
// - `session` — Synthetic client session.
//
// **Returns**
//
// `true` if the matching callback arrived without an error, `false` otherwise.
fn sync(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  session: Session&,
) -> bool {
  let cb = alloc_callback(session);
  wl_req::req_display_sync(session.req, wire::DISPLAY_ID, cb);

  // if flush failed or server posted a protocol error, sync failed
  guard flush(srv, rx, tx, state, session) && !session.has_error else { return false; }

  return has_done_callback(session, cb);
}

// Asserts that `session` received a fatal `wl_display.error` matching `expected_id` and `expected_code`.
// Generic `C` avoids eager non-local-return checking when a target does not call every helper.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `srv` — Wire server.
// - `session` — Synthetic client session.
// - `expected_id` — Expected offending object ID.
// - `expected_code` — Expected protocol error code.
fn assert_error<C>(
  t: C&,
  srv: wire::Server&,
  session: Session&,
  expected_id: u32,
  expected_code: u32,
) {
  t.assert_true(session.has_error);
  t.assert_eq(expected_id, session.error_id);
  t.assert_eq(expected_code, session.error_code);
  t.assert_true(srv.clients[session.slot].closing);
}
