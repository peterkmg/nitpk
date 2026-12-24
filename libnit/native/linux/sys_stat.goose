// Raw file status constants, ABI layout, and C ABI bindings.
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
