// Wayland Unix-socket server, epoll multiplexer, and client connection lifecycle.
namespace wire;

import dictionary;
import slice_pool;

import .client;
import .codec;
import .objects;
import src.io.fd_queue;
import src.io.span;
import src.proto.wayland;
import src.proto.xdg_shell;

const TAG_SIGNAL: u64 = 1;
const TAG_LISTEN: u64 = 2;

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
  socket_path: u8[..256] = [],
  lock_path: u8[..256] = [],
  clients: Client[>..] = [],
  free_clients: i64[>..<] = [],
  live_clients: i64 = 0,
  objects: dictionary<u64, ObjectEntry> = dictionary<u64, ObjectEntry> {},
  out_buf: u8[>..] = [],
  out_fds: io::FdQueue = io::FdQueue {},
}

// Validates that a relative Wayland socket name is bounded and free of path separators or NUL bytes.
//
// **Parameters**
//
// - `name` — Candidate Wayland socket filename under `XDG_RUNTIME_DIR`.
//
// **Returns**
//
// `true` if length is `1..=128` and contains no `'/'` or NUL bytes.
// `false` otherwise.
fn is_valid_socket_name(name: const u8[:]) -> bool {
  // if socket name is empty or exceeds 128 bytes, reject
  guard name.len > 0 && name.len <= 128 else { return false; }

  for ch in name {
    if ch == '/' || ch == 0 { return false; }
  }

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

  // if socket name is invalid or unsafe, fail startup
  guard is_valid_socket_name(socket_name) else { return false; }

  // if runtime_dir is missing, wrong owner, or has group/other permissions, fail startup
  guard linux::check_runtime_dir(runtime_dir) else { return false; }

  let sock_len = runtime_dir.len + 1 + socket_name.len;
  let lock_len = sock_len + 5; // ".lock"

  // if full socket or lock path exceeds Unix path buffer limits, fail startup
  guard sock_len <= linux::MAX_UNIX_PATH && lock_len <= linux::MAX_LOCK_PATH else { return false; }

  srv.socket_path.clear();
  srv.socket_path.append(runtime_dir);
  srv.socket_path.push('/');
  srv.socket_path.append(socket_name);

  srv.lock_path.clear();
  srv.lock_path.append(srv.socket_path);
  srv.lock_path.append(".lock");

  srv.sig_fd = linux::signalfd_create([linux::SIGINT, linux::SIGTERM], linux::SFD_NONBLOCK | linux::SFD_CLOEXEC);

  // if signalfd creation fails, abort before acquiring socket or lock
  guard srv.sig_fd >= 0 else { return false; }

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
  guard srv.listen_fd >= 0 else { return false; }

  srv.epfd = linux::epoll_create();

  // if epoll creation fails, fail and unwind via defer
  guard srv.epfd >= 0 else { return false; }

  // if registering signalfd with epoll fails, fail and unwind via defer
  guard linux::epoll_ctl(srv.epfd, linux::EPOLL_CTL_ADD, srv.sig_fd, linux::EPOLLIN, TAG_SIGNAL) else {
    return false;
  }

  // if registering listening socket with epoll fails, fail and unwind via defer
  guard linux::epoll_ctl(srv.epfd, linux::EPOLL_CTL_ADD, srv.listen_fd, linux::EPOLLIN, TAG_LISTEN) else {
    return false;
  }

  srv.running = true;
  return true;
}

// Advances a client slot generation counter, wrapping from `0xFFFFFFFF` to `1` so `0` stays reserved.
//
// **Parameters**
//
// - `g` — Previous generation counter stored in the recycled client slot.
//
// **Returns**
//
// Next non-zero generation counter.
fn next_client_gen(g: u32) -> u32 {
  if g == 0xFFFFFFFF { 1 } else { g + 1 }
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
fn accept_pending(srv: Server&) -> AcceptStatus {
  loop {
    let fd = linux::unix_accept(srv.listen_fd);

    // unix_accept returns -1 on EAGAIN/EINTR and -2 on fatal accept4 errors
    if fd == -1 {
      return AcceptStatus.Drained;
    } else if fd < 0 {
      return AcceptStatus.Err;
    }

    if srv.live_clients >= MAX_CLIENTS {
      linux::close_fd(fd);
      continue;
    }

    var slot: i32 = -1;
    var gen: u32 = 1;
    if srv.free_clients.len > 0 {
      slot = srv.free_clients.pop() as i32;
      gen = next_client_gen(srv.clients[slot].gen);
      reset_client_slot(srv.clients[slot], gen, fd);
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
      linux::close_fd(fd);
      deactivate_client_slot(srv.clients[slot]);
      srv.free_clients.push(slot);
      continue;
    }

    // every Wayland connection starts with wl_display pre-bound at object ID 1
    srv.live_clients += 1;
    srv.clients[slot].owned_ids.push(DISPLAY_ID);
    srv.clients[slot].live_objects = 1;
    srv.objects.insert(obj_key(slot, DISPLAY_ID), ObjectEntry {
      obj: Object.Display,
      version: 1,
      owned_idx: 0
    });
  }
}

// Moves staged outbound event bytes and FDs from `srv.out_buf`/`out_fds` into a client's transmit queue.
// Drops staged data for already-closing clients, arms close deadline on queue overflow, and always
// clears `srv.out_buf` and `srv.out_fds` before returning.
//
// **Parameters**
//
// - `srv` — Server holding the staged outbound buffers and client table.
// - `tx` — Shared transmit byte pool.
// - `client_slot` — Destination client slot index.
fn queue_events(srv: Server&, tx: slice_pool<u8>&, client_slot: i32) {
  // if nothing is staged to send, return without touching client queues
  guard srv.out_buf.len > 0 || io::fd_count(srv.out_fds) > 0;

  let c .= srv.clients[client_slot];
  if !c.closing {
    if !queue_bytes(tx, c, srv.out_buf) || !io::transfer_fds(c.send_fds, srv.out_fds) {
      c.closing = true;
      arm_close_deadline(c);
    }
  }

  srv.out_buf.clear();
  io::close_all_fds(srv.out_fds);
}

// Emits a fatal `wl_display.error` event, marks the client closing, and starts a bounded flush drain.
// No-ops if the client is already closing so the first fatal protocol error is preserved.
//
// **Parameters**
//
// - `srv` — Server holding the staging buffer, epoll FD, and client table.
// - `tx` — Shared transmit byte pool.
// - `client_slot` — Offending client slot index.
// - `target_id` — Wayland object ID associated with the protocol error.
// - `code` — Interface-specific protocol error code.
// - `msg` — Human-readable UTF-8 error description.
fn post_error(srv: Server&, tx: slice_pool<u8>&, client_slot: i32, target_id: u32, code: u32, msg: const u8[:]) {
  // if client is already closing, preserve the first fatal error and return
  guard !srv.clients[client_slot].closing;

  srv.out_buf.clear();
  io::close_all_fds(srv.out_fds);
  wl::send_display_error(srv.out_buf, DISPLAY_ID, target_id, code, msg);

  let c .= srv.clients[client_slot];
  let queued = queue_error_bytes(tx, c, srv.out_buf);
  srv.out_buf.clear();
  c.closing = true;

  if !queued {
    // cannot append without corrupting an in-flight frame; drop send queue and expire immediately
    c.send.head = 0;
    c.send.tail = 0;
    io::close_all_fds(c.send_fds);
    c.close_deadline_ns = 1;
    return;
  }

  c.close_deadline_ns = clock_ns() + CLOSE_TIMEOUT_NS;

  // attempt immediate nonblocking flush; remaining bytes drain on EPOLLOUT until deadline
  flush_client_io(srv.epfd, tx, client_slot, c);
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
fn disconnect_wire_client(srv: Server&, rx: slice_pool<u8>&, tx: slice_pool<u8>&, client_slot: i32) {
  // if client_slot is out of range, ignore disconnect
  guard client_slot >= 0 && client_slot < srv.clients.len;

  // if client slot is already inactive, skip double disconnect
  guard srv.clients[client_slot].active;

  for i in srv.clients[client_slot].owned_ids.len {
    let id = srv.clients[client_slot].owned_ids[i];
    srv.objects.remove(obj_key(client_slot, id));
  }

  let c .= srv.clients[client_slot];

  let fd = c.fd;
  if fd >= 0 {
    linux::epoll_ctl(srv.epfd, linux::EPOLL_CTL_DEL, fd, 0, 0);
    linux::close_fd(fd);
  }

  io::close_all_fds(c.recv_fds);
  io::close_all_fds(c.send_fds);

  free_client_buffers(rx, tx, c);
  deactivate_client_slot(c);

  srv.free_clients.push(client_slot);
  srv.live_clients -= 1;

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
  io::close_all_fds(srv.out_fds);
  srv.out_buf.clear();
  srv.epfd = -1;
  srv.listen_fd = -1;
  srv.lock_fd = -1;
  srv.sig_fd = -1;
  srv.owns_lock = false;
  srv.owns_socket = false;
  srv.running = false;
}
