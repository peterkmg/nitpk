namespace linux;

const FILE_TYPE: u32 = 0xF000;
const DIRECTORY: u32 = 0x4000;
const REGULAR_FILE: u32 = 0x8000;
const SOCKET_FILE: u32 = 0xC000;

struct FileStatus {
  inode: u64 = 0,
  device: u64 = 0,
  size: i64 = 0,
  uid: u32 = 0,
  mode: u32 = 0,
}

extern fn fstat(fd: i32, out: FileStatus&) -> i32 = "shim_fstat";

extern fn fstatat(fd: i32, path: const u8&, flags: i32, out: FileStatus&) -> i32 = "shim_fstatat";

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
  var path: u8[256] = [0; 256];

  guard terminate_path(dir, path) else { return false; }

  var status = FileStatus {};

  return fstatat(AT_FDCWD, path[0], 0, status) == 0
    && (status.mode & FILE_TYPE) == DIRECTORY
    && (status.mode & 0x3F) == 0
    && status.uid == geteuid()
    && access(path[0], 7) == 0;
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

  if fstatat(AT_FDCWD, path[0], AT_SYMLINK_NOFOLLOW, status) == 0 {
    return (status.mode & FILE_TYPE) == SOCKET_FILE && unlink(path[0]) == 0;
  }

  return errno() == ENOENT;
}
