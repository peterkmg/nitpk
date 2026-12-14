// Wayland Unix-socket server, epoll multiplexer, clock control, and client slot lifecycle.
namespace wire;

import dictionary;
import slice_pool;

import .client;
import .codec;
import .objects;
import .socket_name;
import .transport;
import src.io.fd_queue;
import src.io.span;
import src.log.log;
import src.proto.wayland;

const TAG_SIGNAL: u64 = 1;
const TAG_LISTEN: u64 = 2;
const TAG_PARENT: u64 = 3;

// Result of draining pending incoming connections from the listening socket.
enum AcceptStatus {
  Drained,
  Err,
}

// Root owner for server sockets, epoll state, client slots, wire objects, and outbound staging buffers.
root struct Server {
  epfd: i32 = -1,
  listen_fd: i32 = -1,
  lock_fd: i32 = -1,
  sig_fd: i32 = -1,
  owns_lock: bool = false,
  owns_socket: bool = false,
  running: bool = false,
  allow_client_fds: bool = ALLOW_CLIENT_FDS,
  manual_clock: bool = false,
  manual_now_ns: i64 = 0,
  socket_path: u8[..256] = [],
  lock_path: u8[..256] = [],
  clients: Client[>..] = [],
  free_clients: i64[>..<] = [],
  live_clients: i64 = 0,
  buffered_mask: u64 = 0,
  flush_mask: u64 = 0,
  close_deadline_mask: u64 = 0,
  objects: dictionary<u64, ObjectEntry> = dictionary<u64, ObjectEntry> {},
  out_buf: u8[>..] = [],
  out_fds: io::FdQueue = io::FdQueue {},
}

// Validates runtime directory and socket name, then builds the socket and lock paths on `srv`.
//
// **Parameters**
//
// - `srv` — Server whose `socket_path` and `lock_path` fields are populated.
// - `runtime_dir` — Path to `XDG_RUNTIME_DIR`, verified for uid ownership and `0700` permissions.
// - `socket_name` — Relative Wayland socket name under `runtime_dir`.
//
// **Returns**
//
// `true` when both paths are valid and populated.
// `false` after logging the failing precondition.
fn init_server_paths(srv: Server&, runtime_dir: const u8[:], socket_name: const u8[:]) -> bool {
  // if socket name is invalid or unsafe, fail startup
  guard is_valid_socket_name(socket_name) else {
    log::error("wire", "invalid Wayland socket name") {
      it.str("socket", socket_name);
    };
    return false;
  }

  // if runtime_dir is missing, wrong owner, or has group/other permissions, fail startup
  guard linux::check_runtime_dir(runtime_dir) else {
    log::error("wire", "invalid XDG_RUNTIME_DIR ownership or permissions") {
      it.str("dir", runtime_dir);
    };
    return false;
  }

  let sock_len = runtime_dir.len + 1 + socket_name.len;
  let lock_len = sock_len + 5; // ".lock"

  // if full socket or lock path exceeds Unix path buffer limits, fail startup
  guard sock_len <= linux::MAX_UNIX_PATH && lock_len <= linux::MAX_LOCK_PATH else {
    log::error("wire", "Wayland socket path exceeds Unix limit") {
      it.int("len", sock_len);
    };
    return false;
  }

  srv.socket_path.clear();
  srv.socket_path.append(runtime_dir);
  srv.socket_path.push('/');
  srv.socket_path.append(socket_name);

  srv.lock_path.clear();
  srv.lock_path.append(srv.socket_path);
  srv.lock_path.append(".lock");

  return true;
}

// Opens the Wayland listening socket, lock file, signalfd, and epoll instance.
// Rolls back any partial initialization on failure so the caller only calls `close_server` on success.
//
// **Parameters**
//
// - `srv` — Server state populated with open descriptors and path ownership flags.
// - `runtime_dir` — Path to `XDG_RUNTIME_DIR`, verified for uid ownership and `0700` permissions.
// - `socket_name` — Relative Wayland socket name under `runtime_dir`.
//
// **Returns**
//
// `true` if the server is running and ready to accept clients.
// `false` on error.
fn open_server(
  srv: Server&,
  runtime_dir: const u8[:],
  socket_name: const u8[:],
) -> bool {
  linux::ignore_signal(linux::SIGPIPE);

  guard init_server_paths(srv, runtime_dir, socket_name) else { return false; }

  srv.sig_fd = linux::signalfd_create([linux::SIGINT, linux::SIGTERM], linux::SFD_NONBLOCK | linux::SFD_CLOEXEC);

  // if signalfd creation fails, abort before acquiring socket or lock
  guard srv.sig_fd >= 0 else {
    log::error("wire", "failed to create signalfd");
    return false;
  }

  // unwind partially opened descriptors if any later step returns before srv.running = true
  defer if !srv.running {
    close_server(srv);
  }

  var lock_fd: i32 = -1;
  var owns_lock: bool = false;
  var owns_socket: bool = false;
  srv.listen_fd = linux::unix_listen(srv.socket_path, srv.lock_path, lock_fd, owns_lock, owns_socket);
  srv.lock_fd = lock_fd;
  srv.owns_lock = owns_lock;
  srv.owns_socket = owns_socket;

  // if lock is held or socket bind/listen fails, fail and unwind via defer
  guard srv.listen_fd >= 0 else {
    log::error("wire", "failed to lock or bind Wayland listening socket") {
      it.str("socket", socket_name);
    };
    return false;
  }

  srv.epfd = linux::epoll_create();

  // if epoll creation fails, fail and unwind via defer
  guard srv.epfd >= 0 else {
    log::error("wire", "failed to create epoll instance");
    return false;
  }

  // if registering signalfd with epoll fails, fail and unwind via defer
  guard linux::epoll_ctl(srv.epfd, linux::EPOLL_CTL_ADD, srv.sig_fd, linux::EPOLLIN, TAG_SIGNAL) else {
    log::error("wire", "failed to register signalfd with epoll");
    return false;
  }

  // if registering listening socket with epoll fails, fail and unwind via defer
  guard linux::epoll_ctl(srv.epfd, linux::EPOLL_CTL_ADD, srv.listen_fd, linux::EPOLLIN, TAG_LISTEN) else {
    log::error("wire", "failed to register listening socket with epoll");
    return false;
  }

  srv.running = true;
  return true;
}

// Returns the current monotonic timestamp in nanoseconds, or the deterministic manual clock when enabled.
//
// **Parameters**
//
// - `srv` — Server holding optional manual clock state.
//
// **Returns**
//
// Current timestamp in nanoseconds.
fn now_ns(srv: Server&) -> i64 {
  if srv.manual_clock { srv.manual_now_ns } else { clock_ns() }
}

// Switches `srv` to a deterministic manual clock initialized to `start_ns`.
//
// **Parameters**
//
// - `srv` — Server whose clock is switched to manual control.
// - `start_ns` — Non-negative starting timestamp in nanoseconds.
fn set_manual_clock(srv: Server&, start_ns: i64) {
  srv.manual_clock = true;
  srv.manual_now_ns = if start_ns < 0 { 0 } else { start_ns };
}

// Advances the manual clock on `srv` by `delta_ns` nanoseconds.
//
// **Parameters**
//
// - `srv` — Server running under manual clock control.
// - `delta_ns` — Positive nanosecond increment to add.
fn advance_clock(srv: Server&, delta_ns: i64) {
  // ignore calls when using real monotonic clock or non-positive increments
  guard srv.manual_clock && delta_ns > 0;

  srv.manual_now_ns = deadline_after(srv.manual_now_ns, delta_ns);
}

// Advances a client slot generation counter, wrapping from `0xFFFFFFFF` to `1` so `0` stays reserved.
//
// **Parameters**
//
// - `gen` — Previous generation counter stored in the recycled client slot.
//
// **Returns**
//
// Next non-zero generation counter.
fn next_client_gen(gen: u32) -> u32 {
  if gen == 0xFFFFFFFF { 1 } else { gen + 1 }
}

// Accepts queued Wayland client connections without blocking.
// Enforces `MAX_CLIENTS`, registers accepted sockets with epoll, and pre-binds `wl_display` (ID 1).
//
// **Parameters**
//
// - `srv` — Running server holding the listening socket, epoll FD, and client table.
//
// **Returns**
//
// `AcceptStatus.Drained` when `accept4` reports `EAGAIN` or `EINTR`.
// `AcceptStatus.Err` on a fatal `accept4` failure.
fn accept_clients(srv: Server&) -> AcceptStatus {
  loop {
    let fd = linux::unix_accept(srv.listen_fd);

    // unix_accept returns -1 on EAGAIN/EINTR and -2 on fatal accept4 errors
    if fd == -1 {
      return AcceptStatus.Drained;
    } else if fd < 0 {
      return AcceptStatus.Err;
    }

    if srv.live_clients >= MAX_CLIENTS {
      log::warn("wire", "client limit reached; rejecting connection") {
        it.int("max", MAX_CLIENTS);
      };
      linux::close_fd(fd);
      continue;
    }

    var slot: i32 = -1;
    var gen: u32 = 1;
    if srv.free_clients.len > 0 {
      slot = srv.free_clients.pop() as i32;
      gen = next_client_gen(srv.clients[slot].gen);
      activate_client(srv.clients[slot], gen, fd);
    } else {
      slot = srv.clients.len as i32;
      srv.clients.push(Client {
        active: true,
        gen: 1,
        fd: fd,
        ..
      });
    }

    // if epoll_ctl rejects the accepted fd, close socket, recycle slot, and keep draining
    guard linux::epoll_ctl(srv.epfd, linux::EPOLL_CTL_ADD, fd, linux::EPOLLIN, client_tag(slot, gen)) else {
      log::error("wire", "failed to register accepted client with epoll") {
        it.int("slot", slot).int("fd", fd);
      };
      linux::close_fd(fd);
      deactivate_client(srv.clients[slot]);
      srv.free_clients.push(slot);
      continue;
    }

    // every Wayland connection starts with wl_display pre-bound at object ID 1
    srv.live_clients += 1;
    srv.clients[slot].owned_ids.push(DISPLAY_ID);
    srv.clients[slot].live_objects = 1;
    srv.objects.insert(object_key(slot, DISPLAY_ID), ObjectEntry {
      obj: Object.Display,
      version: 1,
      owned_idx: 0
    });

    log::debug("wire", "client connected") {
      it.int("slot", slot).uint("gen", gen).int("live", srv.live_clients);
    };
  }
}

// Resolves a client slot and generation counter to a mutable nullable `Client` reference.
//
// **Parameters**
//
// - `srv` — Server owning the client table.
// - `slot` — Zero-based client slot index.
// - `gen` — Expected non-zero connection generation counter.
//
// **Returns**
//
// Live reference to the matching client slot.
// `null` if the slot is out of range, inactive, or belongs to another generation.
checkfree inline fn live_client(srv: Server&, slot: i32, gen: u32) -> Client? {
  let idx = slot as i64;
  guard gen != 0 && idx >= 0 && idx < srv.clients.len else { return null; }

  let client .= srv.clients[idx];
  guard client.active && client.gen == gen else { return null; }

  return client;
}

// Returns the single-bit mask corresponding to a valid client slot (`0..MAX_CLIENTS`).
//
// **Parameters**
//
// - `slot` — Client slot index.
//
// **Returns**
//
// Single-bit `u64` mask for `slot`, or `0` if out of bitmask range.
fn slot_bit(slot: i32) -> u64 {
  const assert MAX_CLIENTS <= 64, "client slot bitmasks require MAX_CLIENTS <= 64";
  if slot < 0 || slot >= MAX_CLIENTS { return 0; }
  return (1 as u64) << (slot as u64);
}

// Marks `client_slot` as needing a deferred outbound flush on the event loop.
//
// **Parameters**
//
// - `srv` — Server owning the deferred-flush bitmask.
// - `client_slot` — Client slot index to mark.
fn request_flush(srv: Server&, client_slot: i32) {
  guard client_slot >= 0 && client_slot < srv.clients.len;
  if srv.epfd >= 0 && srv.clients[client_slot].fd >= 0 && !srv.clients[client_slot].peer_hup {
    srv.flush_mask = srv.flush_mask | slot_bit(client_slot);
  }
}

// Clears the deferred-flush mark for `client_slot`.
//
// **Parameters**
//
// - `srv` — Server owning the deferred-flush bitmask.
// - `client_slot` — Client slot index to clear.
fn clear_flush_request(srv: Server&, client_slot: i32) {
  srv.flush_mask = srv.flush_mask & ~slot_bit(client_slot);
}

// Arms the bounded close deadline for `client_slot` if not already set and records it in
// `srv.close_deadline_mask`, skipping the clock read when a deadline is already active.
//
// **Parameters**
//
// - `srv` — Server owning client slots, clock control, and the close-deadline bitmask.
// - `client_slot` — Client slot index entering close or EOF drain.
fn track_close_deadline(srv: Server&, client_slot: i32) {
  if srv.clients[client_slot].close_deadline_ns == 0 {
    arm_close_deadline(srv.clients[client_slot], now_ns(srv));
  }
  srv.close_deadline_mask = srv.close_deadline_mask | slot_bit(client_slot);
}

// Removes all remaining wire objects for a client in `O(client objects)`, closes its socket and
// queued FDs, frees its pooled I/O spans, recycles its slot, and trims pools when idle.
//
// **Parameters**
//
// - `srv` — Server owning the client table, epoll FD, and wire object table.
// - `rx` — Shared receive byte pool (trimmed when the last client disconnects).
// - `tx` — Shared transmit byte pool (trimmed when the last client disconnects).
// - `client_slot` — Client slot index to disconnect.
fn close_client(srv: Server&, rx: slice_pool<u8>&, tx: slice_pool<u8>&, client_slot: i32) {
  // if client_slot is out of range, ignore disconnect
  guard client_slot >= 0 && client_slot < srv.clients.len;

  // if client slot is already inactive, skip double disconnect
  guard srv.clients[client_slot].active;

  for i in srv.clients[client_slot].owned_ids.len {
    let id = srv.clients[client_slot].owned_ids[i];
    srv.objects.remove(object_key(client_slot, id));
  }

  let client .= srv.clients[client_slot];

  let fd = client.fd;
  if fd >= 0 {
    linux::epoll_ctl(srv.epfd, linux::EPOLL_CTL_DEL, fd, 0, 0);
    linux::close_fd(fd);
  }

  io::close_fd_queue(client.recv_fds);
  io::close_fd_queue(client.send_fds);

  let gen = client.gen;
  free_client_buffers(rx, tx, client);
  deactivate_client(client);

  srv.free_clients.push(client_slot);
  srv.live_clients -= 1;
  clear_flush_request(srv, client_slot);
  srv.buffered_mask = srv.buffered_mask & ~slot_bit(client_slot);
  srv.close_deadline_mask = srv.close_deadline_mask & ~slot_bit(client_slot);

  log::debug("wire", "client disconnected") {
    it.int("slot", client_slot).uint("gen", gen).int("live", srv.live_clients);
  };

  // return free physical I/O pages to the OS once all clients have disconnected
  if srv.live_clients == 0 {
    rx.trim();
    tx.trim();
  }
}

// Closes epoll, signalfd, listening socket, and lock file, unlinking owned socket/lock paths.
// Callers must tear down live clients first while epoll and wire objects are still open.
//
// **Parameters**
//
// - `srv` — Server state to shut down and reset to closed defaults.
fn close_server(srv: Server&) {
  linux::close_fd(srv.epfd);
  linux::close_fd(srv.sig_fd);
  linux::unix_cleanup(srv.listen_fd, srv.lock_fd, srv.socket_path, srv.lock_path, srv.owns_socket, srv.owns_lock);
  io::close_fd_queue(srv.out_fds);
  srv.out_buf.clear();
  srv.epfd = -1;
  srv.listen_fd = -1;
  srv.lock_fd = -1;
  srv.sig_fd = -1;
  srv.owns_lock = false;
  srv.owns_socket = false;
  srv.running = false;
}
