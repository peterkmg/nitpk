// Anonymous file descriptors for shared memory.
namespace linux;

const MFD_CLOEXEC: u32 = 1;

extern fn memfd_create(name: const u8&, flags: u32) -> i32;
