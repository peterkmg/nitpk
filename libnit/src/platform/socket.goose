// Platform Unix domain sockets, listener lifecycle, seqpacket pairs, and SCM_RIGHTS I/O.
namespace platform;

import std;

const LISTEN_BACKLOG: i32 = 128;

// Builds a pathname socket address.
fn unix_address(path: const u8[:], out: linux::UnixAddress&) -> bool {
  guard path.len > 0 && path.len <= linux::MAX_UNIX_PATH && position(path, 0) < 0 else { return false; }

  out = linux::UnixAddress {};
  out.path[..path.len].copy_from(path);

  return true;
}

// Classifies the most recent socket error for the event loop (`-1` retryable, `-2` fatal).
fn socket_error() -> i32 {
  let code = linux::errno();
  return if code == linux::EINTR || code == linux::EAGAIN { -1 } else { -2 };
}

// Connects a close-on-exec Unix socket.
//
// **Parameters**
//
// - `path` — Filesystem path of the Unix socket.
// - `packet` — Preserve packet boundaries when true.
//
// **Returns**
//
// Owned connection descriptor on success, or `-1` for an invalid path or socket failure.
fn unix_connect(path: const u8[:], packet: bool = false) -> i32 {
  var addr = linux::UnixAddress {};
  guard unix_address(path, addr) else { return -1; }

  let kind = if packet { linux::SOCK_SEQPACKET } else { linux::SOCK_STREAM };
  let fd = linux::socket(linux::AF_UNIX, kind | linux::SOCK_CLOEXEC, 0);
  guard fd >= 0 else { return -1; }

  guard linux::connect(fd, addr, (path.len + 3) as u32) == 0 else {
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
// - `packet` — Accept sequenced packets instead of a byte stream.
//
// **Returns**
//
// Owned listening descriptor on success, or `-1` on failure with both ownership flags cleared.
fn unix_listen(
  path: const u8[:],
  lock_path: const u8[:],
  lock_fd: i32&,
  owns_lock: bool&,
  owns_socket: bool&,
  packet: bool = false,
) -> i32 {
  lock_fd = -1;
  owns_lock = false;
  owns_socket = false;

  var addr = linux::UnixAddress {};
  var lock_name = default<u8[PATH_BUF_CAP]>();
  guard unix_address(path, addr) && terminate_path(lock_path, lock_name) else { return -1; }

  let lock = acquire_lock(lock_name);
  guard lock >= 0 else { return -1; }

  defer {
    if !owns_lock {
      let _ = linux::unlink(lock_name[0]);
      close_fd(lock);
    }
  }

  guard remove_stale_socket(addr.path) else { return -1; }

  let kind = if packet { linux::SOCK_SEQPACKET } else { linux::SOCK_STREAM };
  let flags = kind | linux::SOCK_NONBLOCK | linux::SOCK_CLOEXEC;
  let listener = linux::socket(linux::AF_UNIX, flags, 0);
  guard listener >= 0 else { return -1; }

  guard linux::bind(listener, addr, (path.len + 3) as u32) == 0 else {
    close_fd(listener);
    return -1;
  }

  guard linux::listen(listener, LISTEN_BACKLOG) == 0 else {
    close_fd(listener);
    let _ = linux::unlink(addr.path[0]);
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

  var name = default<u8[PATH_BUF_CAP]>();

  // keep the lock held until both names have been removed
  if owns_socket && terminate_path(path, name) {
    let _ = linux::unlink(name[0]);
  }

  if owns_lock && lock_fd >= 0 && terminate_path(lock_path, name) {
    let _ = linux::unlink(name[0]);
  }
}

// Accepts a nonblocking, close-on-exec connection.
//
// **Parameters**
//
// - `listen_fd` — Listening Unix socket.
//
// **Returns**
//
// Owned connection descriptor on success, `-1` for `EINTR`/`EAGAIN`, or `-2` for other errors.
fn unix_accept(listen_fd: i32) -> i32 {
  let fd = linux::accept4(listen_fd, 0, 0, linux::SOCK_NONBLOCK | linux::SOCK_CLOEXEC);
  if fd >= 0 { return fd; }

  return socket_error();
}

// Creates a close-on-exec Unix SOCK_SEQPACKET socket pair for in-process worker IPC.
inline fn seqpacket_pair(out: i32[2]&) -> bool {
  return linux::socketpair(linux::AF_UNIX, linux::SOCK_SEQPACKET | linux::SOCK_CLOEXEC, 0, out[0]) == 0;
}

// Closes the sending half of a socket.
inline fn shutdown_write(fd: i32) -> bool {
  return linux::shutdown(fd, linux::SHUT_WR) == 0;
}

// Shuts down both directions of a socket.
inline fn shutdown_both(fd: i32) {
  let _ = linux::shutdown(fd, linux::SHUT_RDWR);
}

// Receives bytes from a socket, retrying interrupted reads.
//
// **Parameters**
//
// - `fd` — Connected socket.
// - `dst` — Destination buffer.
//
// **Returns**
//
// Number of bytes received, `0` at EOF or empty buffer, or `-1` on error.
fn socket_read(fd: i32, dst: u8[:]) -> i64 {
  guard dst.len > 0 else { return 0; }

  loop {
    let n = linux::recv(fd, dst[0], dst.len as u64, 0);
    if n >= 0 || linux::errno() != linux::EINTR { return n; }
  }
}

// Sends the entire buffer without raising `SIGPIPE`.
//
// **Parameters**
//
// - `fd` — Connected socket.
// - `src` — Bytes to send.
//
// **Returns**
//
// `true` on completion, `false` if the send stopped early.
fn socket_write(fd: i32, src: const u8[:]) -> bool {
  var off: i64 = 0;
  while off < src.len {
    let n = linux::send(fd, src[off], (src.len - off) as u64, linux::MSG_NOSIGNAL);
    if n > 0 {
      off += n;
    } else if n == 0 || linux::errno() != linux::EINTR {
      return false;
    }
  }

  return true;
}

// Receives bytes and any `SCM_RIGHTS` descriptors with caller-selected `recvmsg` flags, retrying on `EINTR`.
fn recv_msg_flags(fd: i32, buf: u8[:], fds_out: i32[:], nfds: i32&, flags: i32) -> i32 {
  nfds = 0;
  if buf.len == 0 { return 0; }

  var unused: i32 = -1;
  let recv_flags = flags | linux::MSG_CMSG_CLOEXEC;

  loop {
    var rights = linux::ReceivedRights { cap: fds_out.len as u64, .. };

    let n = if fds_out.len == 0 {
      linux::recv_rights(fd, buf[0], buf.len as u64, unused, rights, recv_flags)
    } else {
      linux::recv_rights(fd, buf[0], buf.len as u64, fds_out[0], rights, recv_flags)
    };

    if n < 0 {
      let code = linux::errno();
      if code == linux::EINTR { continue; }
      return if code == linux::EAGAIN { -1 } else { -2 };
    }

    nfds = rights.count;

    return if rights.truncated != 0 { -2 } else { n as i32 };
  }
}

// Receives bytes and any `SCM_RIGHTS` descriptors without blocking, retrying on `EINTR`.
fn recv_msg(fd: i32, buf: u8[:], fds_out: i32[:], nfds: i32&) -> i32 {
  return recv_msg_flags(fd, buf, fds_out, nfds, linux::MSG_DONTWAIT);
}

// Receives bytes and any `SCM_RIGHTS` descriptors using the socket's configured blocking mode.
fn socket_recv_msg(fd: i32, buf: u8[:], fds_out: i32[:], nfds: i32&) -> i32 {
  return recv_msg_flags(fd, buf, fds_out, nfds, 0);
}

// Sends bytes and optional descriptors with caller-selected `sendmsg` flags, retrying on `EINTR`.
fn send_msg_flags(fd: i32, buf: const u8[:], fds: const i32[:], flags: i32) -> i32 {
  guard fds.len <= MAX_CMSG_FDS else { return -2; }

  if buf.len == 0 { return 0; }

  let send_flags = flags | linux::MSG_NOSIGNAL;

  loop {
    let n = if fds.len == 0 {
      linux::send(fd, buf[0], buf.len as u64, send_flags)
    } else {
      linux::send_rights(fd, buf[0], buf.len as u64, fds[0], fds.len, send_flags)
    };

    if n < 0 {
      let code = linux::errno();
      if code == linux::EINTR { continue; }

      return if code == linux::EAGAIN { -1 } else { -2 };
    }

    return n as i32;
  }
}

// Sends bytes and optional descriptors without blocking, retrying on `EINTR`.
fn send_msg(fd: i32, buf: const u8[:], fds: const i32[:]) -> i32 {
  return send_msg_flags(fd, buf, fds, linux::MSG_DONTWAIT);
}

// Sends bytes and optional descriptors using the socket's configured blocking mode.
fn socket_send_msg(fd: i32, buf: const u8[:], fds: const i32[:]) -> i32 {
  return send_msg_flags(fd, buf, fds, 0);
}

// Checks the kernel credentials of a connected Unix peer against the effective user.
fn same_user(fd: i32) -> bool {
  return linux::peer_uid(fd) == linux::geteuid();
}

// Sets a socket send buffer and returns the effective kernel limit, or -1 on failure.
fn set_send_buffer(fd: i32, bytes: i32) -> i32 {
  return linux::socket_send_buffer(fd, bytes);
}

// Reports kernel-accounted bytes pending on a socket, or -1 on failure.
fn queued_bytes(fd: i32) -> i32 {
  return linux::queued_bytes(fd);
}
