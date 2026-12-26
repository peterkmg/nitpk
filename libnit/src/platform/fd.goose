// Platform file descriptors, file status, error inspection, path termination, and environment helpers.
namespace platform;

import std;

const MAX_CMSG_FDS: i64 = 32;
const PATH_BUF_CAP: i64 = 256;

type FileStatus = linux::FileStatus;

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
fn terminate_path(path: const u8[:], out: u8[PATH_BUF_CAP]&) -> bool {
  guard path.len > 0 && path.len < PATH_BUF_CAP && position(path, 0) < 0 else { return false; }

  out[..path.len].copy_from(path);
  out[path.len] = 0;

  return true;
}

// Closes a descriptor if it is nonnegative.
//
// **Parameters**
//
// - `fd` — Owned descriptor or a negative sentinel.
fn close_fd(fd: i32) {
  if fd >= 0 {
    let _ = linux::close(fd);
  }
}

// Duplicates `fd` with close-on-exec at or above `minimum_fd`.
inline fn dup_fd_cloexec(fd: i32, minimum_fd: i32 = 0) -> i32 {
  return linux::dup_fd_cloexec(fd, minimum_fd);
}

// Writes the entire buffer, retrying interrupted writes.
//
// **Parameters**
//
// - `fd` — Destination descriptor.
// - `buf` — Bytes to write.
//
// **Returns**
//
// `true` if all bytes were written, `false` if progress stopped early.
fn write_fd(fd: i32, buf: const u8[:]) -> bool {
  var offset: i64 = 0;
  while offset < buf.len {
    let n = linux::write(fd, buf[offset], (buf.len - offset) as u64);
    if n > 0 {
      offset += n;
    } else if n == 0 || linux::errno() != linux::EINTR {
      return false;
    }
  }

  return true;
}

inline fn stat_fd(fd: i32, out: FileStatus&) -> bool {
  return linux::fstat(fd, out) == 0;
}

inline fn is_regular_file(st: const FileStatus&) -> bool {
  return (st.mode & linux::FILE_TYPE) == linux::REGULAR_FILE;
}

// Reports whether `fd` is an open descriptor whose access mode permits reading.
//
// **Parameters**
//
// - `fd` — File descriptor to inspect via `F_GETFL`.
//
// **Returns**
//
// `true` for a readable (`O_RDONLY` or `O_RDWR`) descriptor, `false` otherwise.
fn is_fd_readable(fd: i32) -> bool {
  guard fd >= 0 else { return false; }

  let flags = linux::get_fd_flags(fd);
  return flags >= 0 && (flags & linux::O_ACCMODE) != linux::O_WRONLY;
}

inline fn is_would_block() -> bool {
  return linux::errno() == linux::EAGAIN;
}

// Sets an environment variable (`name` and `value` must be NUL-terminated).
inline fn set_env(name: const u8[:], value: const u8[:], overwrite: bool = true) -> bool {
  guard name.len > 0 && value.len > 0 else { return false; }
  return linux::setenv(name[0], value[0], if overwrite { 1 } else { 0 }) == 0;
}

// Removes an environment variable (`name` must be NUL-terminated).
inline fn unset_env(name: const u8[:]) -> bool {
  guard name.len > 0 else { return false; }
  return linux::unsetenv(name[0]) == 0;
}

// Fills a small identifier with kernel randomness, retrying interrupted calls.
fn random_bytes(out: u8[:]) -> bool {
  var offset: i64 = 0;
  while offset < out.len {
    let count = linux::getrandom(out[offset], (out.len - offset) as u64, 0);
    if count < 0 && linux::errno() == linux::EINTR { continue; }
    guard count > 0 else { return false; }
    offset += count;
  }

  return true;
}
