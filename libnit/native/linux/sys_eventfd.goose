// Raw eventfd constants and C ABI bindings.
namespace linux;

const EFD_CLOEXEC: i32 = 0x80000;
const EFD_NONBLOCK: i32 = 0x800;

extern fn eventfd_create(initval: u32, flags: i32) -> i32 = "eventfd";

extern fn eventfd_read_raw(fd: i32, out: u64&) -> i32 = "shim_eventfd_read";

extern fn eventfd_write_raw(fd: i32, val: u64) -> i32 = "shim_eventfd_write";
