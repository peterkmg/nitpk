// Shared Linux file descriptor, pipe, socketpair, and backing-file helpers for tests.
namespace os_fd;

import os;

import native.linux;
import src.platform.os;

// Probes the lowest currently unused kernel file descriptor number via a temporary pipe.
//
// **Parameters**
//
// - `t` — Test context for assertions.
//
// **Returns**
//
// Lowest free file descriptor number observed before closing the probe pipe.
fn probe_lowest_fd<C>(t: C&) -> i32 {
  var ends: i32[2] = [-1; 2];
  t.assert_eq(0, linux::pipe2(ends[0], linux::SOCK_NONBLOCK | linux::SOCK_CLOEXEC));
  let low = ends[0];
  platform::close_fd(ends[0]);
  platform::close_fd(ends[1]);
  return low;
}

// Creates a nonblocking close-on-exec pipe pair for FD ownership verification.
//
// **Parameters**
//
// - `t` — Test context for assertions.
//
// **Returns**
//
// `(read_fd, write_fd)` descriptors for the new pipe.
fn make_pipe<C>(t: C&) -> i32, i32 {
  var ends: i32[2] = [-1; 2];
  t.assert_eq(0, linux::pipe2(ends[0], linux::SOCK_NONBLOCK | linux::SOCK_CLOEXEC));
  return ends[0], ends[1];
}

// Reports whether reading from nonblocking `read_fd` returns `0` (all write ends closed).
//
// **Parameters**
//
// - `read_fd` — Nonblocking pipe read descriptor.
//
// **Returns**
//
// `true` when the pipe has reached EOF.
fn is_pipe_eof(read_fd: i32) -> bool {
  var byte_buf = default<u8[1]>();
  return linux::read(read_fd, byte_buf[0], 1) == 0;
}

// Creates a close-on-exec `AF_UNIX` stream socketpair, optionally nonblocking.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `nonblock` — When `true`, sets `SOCK_NONBLOCK` on both descriptors.
//
// **Returns**
//
// Pair of connected socket descriptors.
fn make_socketpair<C>(t: C&, nonblock: bool = true) -> i32, i32 {
  var socks: i32[2] = [-1; 2];
  let flags = if nonblock {
    linux::SOCK_STREAM | linux::SOCK_NONBLOCK | linux::SOCK_CLOEXEC
  } else {
    linux::SOCK_STREAM | linux::SOCK_CLOEXEC
  };
  t.assert_eq(0, linux::socketpair(linux::AF_UNIX, flags, 0, socks[0]));
  return socks[0], socks[1];
}

// Appends unsigned decimal digits of `val` into `out`.
//
// **Parameters**
//
// - `out` — Destination byte buffer.
// - `val` — Unsigned integer value to format.
fn append_u64(out: u8[>..]&, val: u64) {
  if val == 0 {
    out.push('0');
    return;
  }

  var digits = default<u8[24]>();
  var count: i64 = 0;
  var rem = val;
  while rem > 0 {
    digits[count] = ('0' + (rem % 10)) as! u8;
    rem /= 10;
    count += 1;
  }

  for i in count {
    out.push(digits[count - 1 - i]);
  }
}

// Creates a real unlinked regular file in `/tmp` sized to `size` bytes, plus an optional write-only handle.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `size` — Initial file size in bytes (`>= 0`).
// - `open_wronly` — When `true`, also opens a separate `O_WRONLY` descriptor before unlinking.
//
// **Returns**
//
// `(rw_fd, wronly_fd)` where `wronly_fd` is `-1` when `open_wronly` is `false`.
fn make_backing_file<C>(t: C&, size: i64, open_wronly: bool) -> i32, i32 {
  let stamp = clock_ns() as u64;
  var path: u8[>..] = [];
  var rw_fd: i32 = -1;

  for attempt in 64 {
    path.clear();
    path.append("/tmp/nitpk-shm-");
    path.append_u64(stamp);
    path.push('-');
    path.append_u64(attempt as u64);
    path.push(0);

    let flags = linux::O_RDWR | linux::O_CREAT | linux::O_EXCL | linux::O_CLOEXEC;
    rw_fd = linux::open_with_mode(path[0], flags, 0x180);
    if rw_fd >= 0 { break; }
  }

  t.assert_true(rw_fd >= 0);

  var wo_fd: i32 = -1;
  if open_wronly {
    wo_fd = linux::open_with_mode(path[0], linux::O_WRONLY | linux::O_CLOEXEC, 0);
    t.assert_true(wo_fd >= 0);
  }

  t.assert_eq(0, linux::unlink(path[0]));
  if size > 0 {
    t.assert_eq(0, linux::ftruncate(rw_fd, size));
  }

  return rw_fd, wo_fd;
}

// Creates a close-on-exec `memfd` sized to `size` bytes for SHM backing tests.
//
// **Parameters**
//
// - `t` — Test context for assertions.
// - `size` — Initial file size in bytes (`>= 0`).
//
// **Returns**
//
// Open `memfd` descriptor.
fn make_memfd<C>(t: C&, size: i64) -> i32 {
  let name = "nitpk-shm-test\0";
  let fd = linux::memfd_create(name[0], linux::MFD_CLOEXEC);
  t.assert_true(fd >= 0);

  if size > 0 {
    t.assert_eq(0, linux::ftruncate(fd, size));
  }

  return fd;
}
