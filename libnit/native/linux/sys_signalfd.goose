// Raw signalfd constants and C ABI bindings.
namespace linux;

const SFD_NONBLOCK: i32 = 0x800;
const SFD_CLOEXEC: i32 = O_CLOEXEC;

extern fn create_signalfd(numbers: const i32&, count: u64, flags: i32) -> i32 = "shim_signalfd_create";

extern fn read_signal_record(fd: i32) -> i32 = "shim_read_signal_record";
