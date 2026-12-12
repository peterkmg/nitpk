namespace linux;

const MAX_UNIX_PATH: i64 = 107;
const MAX_LOCK_PATH: i64 = 255;

struct UnixAddress {
  family: u16 = AF_UNIX as u16,
  path: u8[108] = [0; 108],
}

// Builds a pathname socket address.
//
// **Parameters**
//
// - `path` — Filesystem path of the Unix socket.
// - `out` — Destination address.
//
// **Returns**
//
// `true` on success, `false` for an empty, oversized or NUL-containing path.
fn unix_address(path: const u8[:], out: UnixAddress&) -> bool {
  guard path.len > 0 && path.len <= MAX_UNIX_PATH && position(path, 0) < 0 else { return false; }
  out = UnixAddress {};
  out.path[..path.len].copy_from(path);
  return true;
}

// Copies a filesystem path and appends a NUL terminator.
//
// **Parameters**
//
// - `path` — Unterminated path.
// - `out` — Storage for the path and terminator.
//
// **Returns**
//
// `true` on success, `false` for an empty, oversized or NUL-containing path.
fn terminate_path(path: const u8[:], out: u8[256]&) -> bool {
  guard path.len > 0 && path.len < 256 && position(path, 0) < 0 else { return false; }
  out[..path.len].copy_from(path);
  out[path.len] = 0;
  return true;
}

// Connects a close-on-exec stream socket.
//
// **Parameters**
//
// - `path` — Filesystem path of the Unix socket.
//
// **Returns**
//
// Owned connection descriptor on success.
// `-1` for an invalid path or socket failure.
fn unix_connect(path: const u8[:]) -> i32 {
  var addr = UnixAddress {};
  guard unix_address(path, addr) else { return -1; }

  let fd = socket(AF_UNIX, SOCK_STREAM | SOCK_CLOEXEC, 0);
  guard fd >= 0 else { return -1; }

  guard connect(fd, addr, (path.len + 3) as u32) == 0 else {
    close_fd(fd);
    return -1;
  }
  return fd;
}

// Locks the socket path and starts a nonblocking listener.
//
// **Parameters**
//
// - `path` — Filesystem path of the Unix socket.
// - `lock_path` — Companion lock path.
// - `lock_fd` — Receives the held lock descriptor or `-1`.
// - `owns_lock` — Receives ownership of the lock path on success.
// - `owns_socket` — Receives ownership of the socket path on success.
//
// **Returns**
//
// Owned listening descriptor on success.
// `-1` on failure with both ownership flags cleared.
fn unix_listen(
  path: const u8[:],
  lock_path: const u8[:],
  lock_fd: i32&,
  owns_lock: bool&,
  owns_socket: bool&,
) -> i32 {
  lock_fd = -1;
  owns_lock = false;
  owns_socket = false;

  var addr = UnixAddress {};
  var lock_name: u8[256] = [0; 256];
  guard unix_address(path, addr) && terminate_path(lock_path, lock_name) else { return -1; }

  let lock = acquire_lock(lock_name);
  guard lock >= 0 else { return -1; }

  defer {
    if !owns_lock {
      unlink(lock_name[0]);
      close_fd(lock);
    }
  }

  guard remove_stale_socket(addr.path) else { return -1; }

  let listener = socket(AF_UNIX, SOCK_STREAM | SOCK_NONBLOCK | SOCK_CLOEXEC, 0);
  guard listener >= 0 else { return -1; }

  guard bind(listener, addr, (path.len + 3) as u32) == 0 else {
    close_fd(listener);
    return -1;
  }

  guard listen(listener, 128) == 0 else {
    close_fd(listener);
    unlink(addr.path[0]);
    return -1;
  }

  lock_fd = lock;
  owns_lock = true;
  owns_socket = true;

  return listener;
}

// Closes the listener and removes owned paths before releasing the lock.
//
// **Parameters**
//
// - `listen_fd` — Listening descriptor.
// - `lock_fd` — Held lock descriptor.
// - `path` — Filesystem path of the Unix socket.
// - `lock_path` — Companion lock path.
// - `owns_socket` — Whether to unlink the socket.
// - `owns_lock` — Whether to unlink the lock file.
fn unix_cleanup(
  listen_fd: i32,
  lock_fd: i32,
  path: const u8[:],
  lock_path: const u8[:],
  owns_socket: bool,
  owns_lock: bool,
) {
  close_fd(listen_fd);
  defer close_fd(lock_fd);

  var name: u8[256] = [0; 256];

  // keep the lock held until both names have been removed.
  if owns_socket && terminate_path(path, name) {
    unlink(name[0]);
  }

  if owns_lock && lock_fd >= 0 && terminate_path(lock_path, name) {
    unlink(name[0]);
  }
}
