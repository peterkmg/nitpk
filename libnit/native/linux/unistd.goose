// Raw unistd C ABI bindings.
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
