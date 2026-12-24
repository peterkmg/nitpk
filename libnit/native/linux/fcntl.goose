// Raw fcntl constants and C ABI bindings.
namespace linux;

const O_RDONLY: i32 = 0;
const O_WRONLY: i32 = 1;
const O_RDWR: i32 = 2;
const O_ACCMODE: i32 = 3;
const O_CREAT: i32 = 0x40;
const O_EXCL: i32 = 0x80;
const O_TRUNC: i32 = 0x200;
const O_CLOEXEC: i32 = 0x80000;
const AT_FDCWD: i32 = -100;
const AT_SYMLINK_NOFOLLOW: i32 = 0x100;
const F_SEAL_SHRINK: i32 = 0x0002;
const F_SEAL_GROW: i32 = 4;
const F_SEAL_WRITE: i32 = 8;

extern fn open_with_mode(path: const u8&, flags: i32, mode: u32) -> i32 = "shim_open_with_mode";

extern fn dup_fd_cloexec(fd: i32, minimum_fd: i32) -> i32 = "shim_dup_fd_cloexec";

extern fn get_fd_flags(fd: i32) -> i32 = "shim_get_fd_flags";

extern fn get_fd_seals(fd: i32) -> i32 = "shim_get_fd_seals";

extern fn add_seals(fd: i32, seals: i32) -> i32 = "shim_add_seals";
