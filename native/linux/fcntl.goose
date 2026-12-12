namespace linux;

const O_RDWR: i32 = 2;
const O_CREAT: i32 = 0x40;
const O_CLOEXEC: i32 = 0x80000;
const AT_FDCWD: i32 = -100;
const AT_SYMLINK_NOFOLLOW: i32 = 0x100;

extern fn open_with_mode(path: const u8&, flags: i32, mode: u32) -> i32 = "shim_open_with_mode";

extern fn dup_fd_cloexec(fd: i32, minimum_fd: i32) -> i32 = "shim_dup_fd_cloexec";

// Duplicates the readiness descriptor with close-on-exec and closes the original on success.
//
// **Parameters**
//
// - `fd` — Descriptor supplied by the launcher.
//
// **Returns**
//
// Owned duplicate on success.
// `-1` if the descriptor is invalid or duplication fails.
fn take_ready_fd(fd: i32) -> i32 {
  guard fd >= 0 else { return -1; }

  let copy = dup_fd_cloexec(fd, 0);
  if copy >= 0 {
    close_fd(fd);
  }

  return copy;
}
