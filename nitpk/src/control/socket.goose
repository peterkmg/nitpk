// One bounded nonblocking socket per control peer. The kernel owns all queued packets.
namespace control;

import slice_pool;

import .protocol;
import libnit;

const LISTENER: u64 = server::TAG_USER_BASE + 4;
const FIRST_PEER: u64 = LISTENER + 1;

struct Peer {
  fd: i32 = -1,
  subscribed: bool = false,
}

root struct Hub {
  fd: i32 = -1,
  lock: i32 = -1,
  owns_lock: bool = false,
  owns_socket: bool = false,
  path: u8[>..] = [],
  lock_path: u8[>..] = [],
  cursor: Cursor = Cursor {},
  peers: Peer[MAX_PEERS] = default<Peer[MAX_PEERS]>(),
  readers: i64 = 0,
  dropped: i64 = 0,
  snapshots: i64 = 0,
  events: i64 = 0,
  stats: bool = false,
  peak: i32 = 0,
  buf: u8[>..] = [],
}

fn default_path(dir: const u8[:], name: const u8[:], path: u8[>..]&) -> bool {
  guard server::is_valid_socket_name(name) && dir.len > 0 else { return false; }

  path.clear();
  path.append(dir);
  path.append("/nitpk.");
  path.append(name);
  return path.len <= platform::MAX_UNIX_PATH;
}

fn start(hub: Hub&, srv: server::Server&, dir: const u8[:], name: const u8[:]) -> bool {
  if !default_path(dir, name, hub.path) {
    // a valid Wayland path can leave too little room for the control prefix
    log::warn("control", "socket path too long, control disabled");
    return platform::unset_env("NITPK_SOCKET\0");
  }

  hub.lock_path.append(hub.path);
  hub.lock_path.append(".lock");

  var random = default<u8[6]>();
  guard platform::random_bytes(random) else { return false; }
  for byte in random { hub.cursor.instance = hub.cursor.instance * 256 + byte; }
  hub.cursor.instance += 1;

  hub.fd = platform::unix_listen(hub.path, hub.lock_path, hub.lock, hub.owns_lock, hub.owns_socket, true);
  guard hub.fd >= 0 && reactor::add_user_fd(srv, hub.fd, platform::POLL_IN, LISTENER) else { return false; }

  var path = default<u8[platform::PATH_BUF_CAP]>();
  guard platform::terminate_path(hub.path, path) && platform::set_env("NITPK_SOCKET\0", path) else { return false; }

  log::info("control", "listening") {
    it.str("socket", hub.path);
  };
  return true;
}

fn disconnect(hub: Hub&, index: i64) {
  let peer .= hub.peers[index];
  if peer.subscribed { hub.readers -= 1; }

  platform::close_fd(peer.fd);
  peer = Peer {};
}

fn stop(hub: Hub&) {
  for i in MAX_PEERS { hub.disconnect(i); }

  platform::unix_cleanup(hub.fd, hub.lock, hub.path, hub.lock_path, hub.owns_socket, hub.owns_lock);
  if hub.stats {
    let _ = log::write_record("control_stats") {
      it.int("events", hub.events)
        .int("snapshots", hub.snapshots)
        .int("dropped", hub.dropped)
        .int("peak_queued", hub.peak);
    };
  }
}

fn accept_peer(hub: Hub&, srv: server::Server&) {
  let fd = platform::unix_accept(hub.fd);
  if fd < 0 { return; }

  var accepted = false;
  defer if !accepted { platform::close_fd(fd); }

  guard platform::same_user(fd);
  let limit = platform::set_send_buffer(fd, RESPONSE_BYTES as i32);
  guard limit > RESPONSE_BYTES && limit <= 2 * RESPONSE_BYTES;

  for &peer, i in hub.peers {
    if peer.fd >= 0 { continue; }

    guard reactor::add_user_fd(srv, fd, platform::POLL_IN, FIRST_PEER + (i as u64)) else { return; }
    peer.fd = fd;
    accepted = true;
    return;
  }
}

// A sequenced packet is accepted in full or rejected. Never wait for a slow reader.
fn send(hub: Hub&, index: i64) {
  let empty: i32[0] = [];
  let sent = platform::send_msg(hub.peers[index].fd, hub.buf, empty);
  if hub.stats {
    hub.peak = max(hub.peak, platform::queued_bytes(hub.peers[index].fd));
  }

  if sent != hub.buf.len {
    // count backpressure separately from a peer closing before its final notification
    if sent == -1 { hub.dropped += 1; }
    hub.disconnect(index);
  }
}

fn publish(hub: Hub&, state: wayland::State&, metadata: u64, id: i64, error: const u8[:]) {
  hub.cursor.revision = state.desktop.revision;
  hub.cursor.metadata = metadata;
  hub.cursor.seq += 1;
  if hub.readers == 0 { return; }

  hub.events += 1;
  hub.buf.header(hub.cursor, id, state.desktop.focus);
  hub.buf.append(if id > 0 { ",\"event\":\"focus\"" } else { ",\"event\":\"changed\"" });
  hub.buf.result(error);
  for i in MAX_PEERS {
    if hub.peers[i].subscribed { hub.send(i); }
  }
}

fn observe(hub: Hub&, state: wayland::State&, metadata: u64) {
  if hub.cursor.revision != state.desktop.revision || hub.cursor.metadata != metadata {
    hub.publish(state, metadata, 0, "");
  }
}

enum FocusResult {
  Accepted,
  WrongInstance,
  GrabActive,
  StaleWindow,
}

fn focus(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  instance: i64,
  req: Request,
) -> FocusResult {
  guard req.instance == instance else { return FocusResult.WrongInstance; }
  guard !state.seat.popup.is_set() && !state.seat.drag.surface.is_set() && state.seat.buttons.len == 0 else {
    return FocusResult.GrabActive;
  }

  let changed = !state.desktop.focus.same_handle(req.target);
  guard wayland::set_focus(srv, tx, state, req.target, changed) else { return FocusResult.StaleWindow; }
  return FocusResult.Accepted;
}

fn handle(
  hub: Hub&,
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: wayland::State&,
  tag: u64,
  metadata: u64,
) {
  if tag == LISTENER {
    hub.accept_peer(srv);
    return;
  }
  guard tag >= FIRST_PEER && tag < FIRST_PEER + (MAX_PEERS as u64);

  let index = (tag - FIRST_PEER) as i64;
  let fd = hub.peers[index].fd;
  if fd < 0 { return; }

  var bytes = default<u8[REQUEST_BYTES + 1]>();
  let n = platform::socket_read(fd, bytes);
  if n < 0 && platform::is_would_block() { return; }
  if n <= 0 || hub.peers[index].subscribed {
    hub.disconnect(index);
    return;
  }

  hub.observe(state, metadata);
  let req = parse_request(bytes[..n]);
  var error: u8[..32] = [];
  if req.command == Command.Focus {
    let outcome = focus(srv, tx, state, hub.cursor.instance, req);
    match outcome {
      Accepted => {},
      WrongInstance => { error.append("wrong_instance"); },
      GrabActive => { error.append("grab_active"); },
      StaleWindow => { error.append("stale_window"); },
    };
    hub.publish(state, metadata, req.id, error);
  }

  hub.buf.header(hub.cursor, req.id, state.desktop.focus);
  match req.command {
    Capabilities => { hub.buf.capabilities(); },
    List, Subscribe => {
      if req.command == Command.Subscribe {
        hub.peers[index].subscribed = true;
        hub.readers += 1;
      }
      hub.snapshots += 1;
      if !hub.buf.snapshot(state) {
        error.append("snapshot_too_large");
        if hub.peers[index].subscribed {
          hub.peers[index].subscribed = false;
          hub.readers -= 1;
        }
      }
    },
    Invalid => { error.append(if n > REQUEST_BYTES { "request_too_large" } else { "bad_request" }); },
    Focus => {},
  }

  hub.buf.result(error);
  hub.send(index);
}
