// Platform runtime-directory validation, lockfiles, and stale socket cleanup.
namespace platform;

// Group and world permission bits (0077) that must be cleared on private runtime directories.
const GROUP_OTHER_PERMS: u32 = 0x3F;
// `access(2)` mask requiring read, write, and execute permissions (`R_OK | W_OK | X_OK`).
const ACCESS_RWX: i32 = 7;

// Owner read/write permission bits (0600) for newly created lock files.
const LOCK_FILE_MODE: u32 = 0x180;

// Checks ownership, privacy and access to the runtime directory.
//
// **Parameters**
//
// - `dir` — Runtime directory path.
//
// **Returns**
//
// `true` for an accessible private directory owned by the effective user, `false` otherwise.
fn check_runtime_dir(dir: const u8[:]) -> bool {
  var path = default<u8[PATH_BUF_CAP]>();
  guard terminate_path(dir, path) else { return false; }

  var status = FileStatus {};

  return linux::fstatat(linux::AT_FDCWD, path[0], 0, status) == 0
    && (status.mode & linux::FILE_TYPE) == linux::DIRECTORY
    && (status.mode & GROUP_OTHER_PERMS) == 0
    && status.uid == linux::geteuid()
    && linux::access(path[0], ACCESS_RWX) == 0;
}

// Removes a socket path without following symbolic links.
//
// **Parameters**
//
// - `path` — NUL-terminated path protected by the listener lock.
//
// **Returns**
//
// `true` if removed or already absent, `false` for other file types or errors.
fn remove_stale_socket(path: const u8[:]) -> bool {
  var status = FileStatus {};

  if linux::fstatat(linux::AT_FDCWD, path[0], linux::AT_SYMLINK_NOFOLLOW, status) == 0 {
    return (status.mode & linux::FILE_TYPE) == linux::SOCKET_FILE && linux::unlink(path[0]) == 0;
  }

  return linux::errno() == linux::ENOENT;
}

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

  return linux::fstat(fd, file) == 0
    && linux::fstatat(linux::AT_FDCWD, path[0], 0, link) == 0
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
// Owned descriptor holding the lock, or `-1` if opening, locking, or verification fails.
fn acquire_lock(path: const u8[:]) -> i32 {
  // a previous instance can unlink its locked inode as it exits
  for attempt in 4 {
    let fd = linux::open_with_mode(
      path[0], linux::O_RDWR | linux::O_CREAT | linux::O_CLOEXEC, LOCK_FILE_MODE,
    );

    guard fd >= 0 else { return -1; }

    guard linux::flock(fd, linux::LOCK_EX | linux::LOCK_NB) == 0 else {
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
