namespace linux;

extern fn access(path: const u8&, mode: i32) -> i32;

extern fn geteuid() -> u32;

extern fn unlink(path: const u8&) -> i32;

extern fn close(fd: i32) -> i32;

extern fn pipe2(out: i32&, flags: i32) -> i32;

extern fn read(fd: i32, out: u8&, len: u64) -> i64;

extern fn write(fd: i32, input: const u8&, count: u64) -> i64;

fn close_fd(fd: i32) {
  if fd >= 0 {
    close(fd);
  }
}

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
