namespace linux;

const LOCK_EX: i32 = 2;
const LOCK_NB: i32 = 4;

extern fn flock(fd: i32, op: i32) -> i32;

// Checks that the lock path still names the open file.
//
// **Parameters**
//
// - `fd` — Open lock descriptor.
// - `path` — NUL-terminated lock file path.
//
// **Returns**
//
// `true` if device and inode match, `false` on mismatch or lookup failure.
fn lock_matches(fd: i32, path: const u8[:]) -> bool {
  var file = FileStatus {};
  var link = FileStatus {};

  return fstat(fd, file) == 0
    && fstatat(AT_FDCWD, path[0], 0, link) == 0
    && file.inode == link.inode
    && file.device == link.device;
}

// Takes an exclusive nonblocking lock and retries if the path changed.
//
// **Parameters**
//
// - `path` — NUL-terminated lock file path.
//
// **Returns**
//
// Owned descriptor holding the lock.
// `-1` if the file cannot be opened, locked or verified.
fn acquire_lock(path: const u8[:]) -> i32 {
  // a previous instance can unlink its locked inode as it exits.
  for attempt in 4 {
    let fd = open_with_mode(path[0], O_RDWR | O_CREAT | O_CLOEXEC, 0x180);
    guard fd >= 0 else { return -1; }

    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
      close_fd(fd);
      return -1;
    }

    if lock_matches(fd, path) {
      return fd;
    }

    close_fd(fd);
  }

  return -1;
}
