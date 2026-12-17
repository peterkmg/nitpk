namespace linux;

const AF_UNIX: i32 = 1;
const SOCK_STREAM: i32 = 1;
const SOCK_SEQPACKET: i32 = 5;
const SOCK_CLOEXEC: i32 = 0x80000;
const SOCK_NONBLOCK: i32 = 0x800;
const SHUT_RDWR: i32 = 2;
const MSG_DONTWAIT: i32 = 0x40;
const MSG_NOSIGNAL: i32 = 0x4000;
const MSG_CMSG_CLOEXEC: i32 = 0x40000000;
const MAX_CMSG_FDS: i64 = 32;

struct ReceivedRights {
  cap: u64 = 0,
  count: i32 = 0,
  truncated: u32 = 0,
}

extern fn socket(domain: i32, kind: i32, protocol: i32) -> i32;

extern fn socketpair(domain: i32, kind: i32, protocol: i32, out: i32&) -> i32;

extern fn bind(fd: i32, addr: const UnixAddress&, len: u32) -> i32;

extern fn connect(fd: i32, addr: const UnixAddress&, len: u32) -> i32;

extern fn listen(fd: i32, backlog: i32) -> i32;

extern fn accept4(fd: i32, addr: u64, len: u64, flags: i32) -> i32;

extern fn shutdown(fd: i32, how: i32) -> i32;

extern fn recv(fd: i32, dst: u8&, len: u64, flags: i32) -> i64;

extern fn send(fd: i32, src: const u8&, len: u64, flags: i32) -> i64;

extern fn recv_rights(
  fd: i32,
  buf: u8&,
  len: u64,
  fds: i32&,
  rights: ReceivedRights&,
  flags: i32,
) -> i64 = "shim_recv_rights";

extern fn send_rights(
  fd: i32,
  buf: const u8&,
  len: u64,
  fds: const i32&,
  count: i64,
  flags: i32,
) -> i64 = "shim_send_rights";

// Classifies the most recent socket error for the event loop.
//
// **Returns**
//
// `-1` for `EINTR` or `EAGAIN`.
// `-2` for other errors.
fn socket_error() -> i32 {
  let code = errno();

  return if code == EINTR || code == EAGAIN {
    -1
  } else {
    -2
  };
}

// Accepts a nonblocking, close-on-exec connection.
//
// **Parameters**
//
// - `listen_fd` — Listening Unix socket.
//
// **Returns**
//
// Owned connection descriptor on success.
// `-1` for `EINTR` or `EAGAIN`.
// `-2` for other errors.
fn unix_accept(listen_fd: i32) -> i32 {
  let fd = accept4(listen_fd, 0, 0, SOCK_NONBLOCK | SOCK_CLOEXEC);
  if fd >= 0 { return fd; }

  return socket_error();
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
// Number of bytes received.
// `0` at EOF or for an empty buffer.
// `-1` on error.
fn socket_read(fd: i32, dst: u8[:]) -> i64 {
  guard dst.len > 0 else { return 0; }

  loop {
    let n = recv(fd, dst[0], dst.len as u64, 0);
    if n >= 0 || errno() != EINTR { return n; }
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
    let n = send(fd, src[off], (src.len - off) as u64, MSG_NOSIGNAL);
    if n > 0 {
      off += n;
    } else if n == 0 || errno() != EINTR {
      return false;
    }
  }

  return true;
}

// Closes the sending half of a socket.
//
// **Parameters**
//
// - `fd` — Connected socket.
//
// **Returns**
//
// `true` on success, `false` on failure.
fn shut_write(fd: i32) -> bool { shutdown(fd, 1) == 0 }

// Receives bytes and any `SCM_RIGHTS` descriptors with caller-selected `recvmsg` flags, retrying on `EINTR`.
//
// **Parameters**
//
// - `fd` — Connected socket to read from.
// - `buf` — Destination byte buffer.
// - `fds_out` — Destination buffer for received descriptors.
// - `nfds` — Number of descriptors returned in `fds_out`.
// - `flags` — Flags passed to `recvmsg` (always includes `MSG_CMSG_CLOEXEC`).
//
// **Returns**
//
// Number of bytes read, or `0` at EOF or when `buf` is empty.
// `-1` on `EAGAIN` backpressure.
// `-2` on a fatal error or truncated `SCM_RIGHTS`. The caller closes any returned descriptors.
fn recv_msg_flags(fd: i32, buf: u8[:], fds_out: i32[:], nfds: i32&, flags: i32) -> i32 {
  nfds = 0;
  if buf.len == 0 { return 0; }

  var unused: i32 = -1;
  let recv_flags = flags | MSG_CMSG_CLOEXEC;

  loop {
    var rights = ReceivedRights {
      cap: fds_out.len as u64,
      ..
    };

    let n = if fds_out.len == 0 {
      recv_rights(fd, buf[0], buf.len as u64, unused, rights, recv_flags)
    } else {
      recv_rights(fd, buf[0], buf.len as u64, fds_out[0], rights, recv_flags)
    };

    if n < 0 {
      let code = errno();
      if code == EINTR { continue; }
      return if code == EAGAIN { -1 } else { -2 };
    }

    nfds = rights.count;

    return if rights.truncated != 0 {
      -2
    } else {
      n as i32
    };
  }
}

// Receives bytes and any `SCM_RIGHTS` descriptors without blocking, retrying on `EINTR`.
//
// **Parameters**
//
// - `fd` — Connected socket to read from.
// - `buf` — Destination byte buffer.
// - `fds_out` — Destination buffer for received descriptors.
// - `nfds` — Number of descriptors returned in `fds_out`.
//
// **Returns**
//
// Number of bytes read, or `0` at EOF or when `buf` is empty.
// `-1` on `EAGAIN` backpressure.
// `-2` on a fatal error. The caller closes any returned descriptors and the connection.
fn recv_msg(fd: i32, buf: u8[:], fds_out: i32[:], nfds: i32&) -> i32 {
  recv_msg_flags(fd, buf, fds_out, nfds, MSG_DONTWAIT)
}

// Receives bytes and any `SCM_RIGHTS` descriptors using the socket's configured blocking mode.
//
// **Parameters**
//
// - `fd` — Connected socket to read from.
// - `buf` — Destination byte buffer.
// - `fds_out` — Destination buffer for received descriptors.
// - `nfds` — Number of descriptors returned in `fds_out`.
//
// **Returns**
//
// Number of bytes read, or `0` at EOF or when `buf` is empty.
// `-1` on `EAGAIN` backpressure for a nonblocking socket.
// `-2` on a fatal error or truncated `SCM_RIGHTS`. The caller closes any returned descriptors.
fn socket_recv_msg(fd: i32, buf: u8[:], fds_out: i32[:], nfds: i32&) -> i32 {
  recv_msg_flags(fd, buf, fds_out, nfds, 0)
}

// Sends bytes and optional descriptors with caller-selected `sendmsg` flags, retrying on `EINTR`.
//
// **Parameters**
//
// - `fd` — Connected socket.
// - `buf` — Payload bytes.
// - `fds` — Borrowed descriptors to pass with the first byte.
// - `flags` — Flags passed to `send`/`sendmsg` (always includes `MSG_NOSIGNAL`).
//
// **Returns**
//
// Number of bytes sent, or `0` for an empty payload.
// `-1` on `EAGAIN` backpressure.
// `-2` for excess descriptors or a fatal send error.
fn send_msg_flags(fd: i32, buf: const u8[:], fds: const i32[:], flags: i32) -> i32 {
  guard fds.len <= MAX_CMSG_FDS else { return -2; }

  if buf.len == 0 { return 0; }

  let send_flags = flags | MSG_NOSIGNAL;

  loop {
    let n = if fds.len == 0 {
      send(fd, buf[0], buf.len as u64, send_flags)
    } else {
      send_rights(fd, buf[0], buf.len as u64, fds[0], fds.len, send_flags)
    };

    if n < 0 {
      let code = errno();
      if code == EINTR { continue; }
      return if code == EAGAIN { -1 } else { -2 };
    }

    return n as i32;
  }
}

// Sends bytes and optional descriptors without blocking, retrying on `EINTR`.
// After a partial send, retry only the remaining bytes.
//
// **Parameters**
//
// - `fd` — Connected socket.
// - `buf` — Payload bytes.
// - `fds` — Borrowed descriptors to pass with the first byte.
//
// **Returns**
//
// Number of bytes sent, or `0` for an empty payload.
// `-1` on `EAGAIN` backpressure.
// `-2` for excess descriptors or a fatal send error.
fn send_msg(fd: i32, buf: const u8[:], fds: const i32[:]) -> i32 {
  send_msg_flags(fd, buf, fds, MSG_DONTWAIT)
}

// Sends bytes and optional descriptors using the socket's configured blocking mode.
// After a partial send, retry only the remaining bytes.
//
// **Parameters**
//
// - `fd` — Connected socket.
// - `buf` — Payload bytes.
// - `fds` — Borrowed descriptors to pass with the first byte.
//
// **Returns**
//
// Number of bytes sent, or `0` for an empty payload.
// `-1` on `EAGAIN` backpressure for a nonblocking socket.
// `-2` for excess descriptors or a fatal send error.
fn socket_send_msg(fd: i32, buf: const u8[:], fds: const i32[:]) -> i32 {
  send_msg_flags(fd, buf, fds, 0)
}
