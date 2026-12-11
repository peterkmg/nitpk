namespace linux;

const AF_UNIX: i32 = 1;
const SOCK_STREAM: i32 = 1;
const SOCK_CLOEXEC: i32 = 0x80000;
const SOCK_NONBLOCK: i32 = 0x800;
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

fn socket_error() -> i32 {
  let code = errno();

  return if code == EINTR || code == EAGAIN {
    -1
  } else {
    -2
  };
}

fn unix_accept(listen_fd: i32) -> i32 {
  let fd = accept4(listen_fd, 0, 0, SOCK_NONBLOCK | SOCK_CLOEXEC);
  if fd >= 0 {
    return fd;
  }

  return socket_error();
}

fn socket_read(fd: i32, dst: u8[:]) -> i64 {
  guard dst.len > 0 else { return 0; }

  loop {
    let n = recv(fd, dst[0], dst.len as u64, 0);
    if n >= 0 || errno() != EINTR {
      return n;
    }
  }
}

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

fn shut_write(fd: i32) -> bool { shutdown(fd, 1) == 0 }

// Receives bytes and any `SCM_RIGHTS` descriptors without blocking.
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
// `-1` if the read made no progress.
// `-2` on a fatal error. The caller closes any returned descriptors and the connection.
fn recv_msg(fd: i32, buf: u8[:], fds_out: i32[:], nfds: i32&) -> i32 {
  nfds = 0;
  if buf.len == 0 { return 0; }

  var rights = ReceivedRights {
    cap: fds_out.len as u64,
    ..
  };
  var unused: i32 = -1;
  const flags = MSG_DONTWAIT | MSG_CMSG_CLOEXEC;

  let n = if fds_out.len == 0 {
    recv_rights(fd, buf[0], buf.len as u64, unused, rights, flags)
  } else {
    recv_rights(fd, buf[0], buf.len as u64, fds_out[0], rights, flags)
  };

  if n < 0 {
    return socket_error();
  }

  nfds = rights.count;

  return if rights.truncated != 0 {
    -2
  } else {
    n as i32
  };
}

fn send_msg(fd: i32, buf: const u8[:], fds: const i32[:]) -> i32 {
  guard fds.len <= MAX_CMSG_FDS else { return -2; }

  if buf.len == 0 {
    return 0;
  }

  const flags = MSG_DONTWAIT | MSG_NOSIGNAL;

  let n = if fds.len == 0 {
    send(fd, buf[0], buf.len as u64, flags)
  } else {
    send_rights(fd, buf[0], buf.len as u64, fds[0], fds.len, flags)
  };

  return if n < 0 {
    socket_error()
  } else {
    n as i32
  };
}
