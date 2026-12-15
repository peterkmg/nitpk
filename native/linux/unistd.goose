namespace linux;

extern fn access(path: const u8&, mode: i32) -> i32 = "shim_access";

extern fn geteuid() -> u32;

extern fn unlink(path: const u8&) -> i32 = "shim_unlink";

extern fn close(fd: i32) -> i32;

extern fn pipe2(out: i32&, flags: i32) -> i32 = "shim_pipe2";

extern fn read(fd: i32, out: u8&, len: u64) -> i64 = "shim_read";

extern fn write(fd: i32, input: const u8&, count: u64) -> i64 = "shim_write";

extern fn pread(fd: i32, out: u8&, len: u64, offset: i64) -> i64 = "shim_pread";

extern fn pwrite(fd: i32, input: const u8&, count: u64, offset: i64) -> i64 = "shim_pwrite";

extern fn ftruncate(fd: i32, length: i64) -> i32;

// Closes a descriptor if it is nonnegative.
//
// **Parameters**
//
// - `fd` — Owned descriptor or a negative sentinel.
fn close_fd(fd: i32) {
  if fd >= 0 {
    close(fd);
  }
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
    let n = write(fd, buf[offset], (buf.len - offset) as u64);
    if n > 0 {
      offset += n;
    } else if n == 0 || errno() != EINTR {
      return false;
    }
  }

  return true;
}

// Performs a single positional read at `offset` without changing the file cursor, retrying `EINTR`.
//
// **Parameters**
//
// - `fd` — Readable seekable file descriptor.
// - `buf` — Destination buffer slice.
// - `offset` — Nonnegative byte offset into the file.
//
// **Returns**
//
// Nonnegative byte count read (`0` on EOF or empty destination slice).
// `-1` on a non-`EINTR` I/O error or negative offset.
fn pread_once(fd: i32, buf: u8[:], offset: i64) -> i64 {
  guard fd >= 0 && offset >= 0 else { return -1; }
  guard buf.len > 0 else { return 0; }

  let len = buf.len as u64;
  let head .= buf[0];

  loop {
    let n = pread(fd, head, len, offset);
    if n >= 0 {
      return n;
    }
    if errno() != EINTR {
      return -1;
    }
  }
}

// Writes all bytes of `buf` at `offset` without moving the file cursor, retrying short and interrupted writes.
//
// **Parameters**
//
// - `fd` — Writable seekable file descriptor.
// - `buf` — Source byte slice to write.
// - `offset` — Nonnegative byte offset into the file.
//
// **Returns**
//
// `true` if all bytes were written.
// `false` if an error occurred or progress stopped early.
fn pwrite_all(fd: i32, buf: const u8[:], offset: i64) -> bool {
  guard fd >= 0 && offset >= 0 else { return false; }

  var written: i64 = 0;
  while written < buf.len {
    let n = pwrite(fd, buf[written], (buf.len - written) as u64, offset + written);
    if n > 0 {
      written += n;
    } else if n == 0 || errno() != EINTR {
      return false;
    }
  }

  return true;
}
