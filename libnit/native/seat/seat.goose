// The listener writes one byte owned by the dispatch thread for the seat lifetime.
namespace seat;

const ENABLED: u8 = 1;
const DISABLED: u8 = 2;

extern fn open() -> u64 = "shim_seat_open";

extern fn take_event() -> u8 = "shim_seat_take_event";

extern fn open_device(seat: u64, path: const u8&, fd: i32&) -> i32 = "shim_seat_open_device";

extern fn close_device(seat: u64, id: i32) -> i32 = "libseat_close_device";

extern fn dispatch(seat: u64, timeout: i32) -> i32 = "libseat_dispatch";

extern fn disable(seat: u64) -> i32 = "libseat_disable_seat";

extern fn close(seat: u64) -> i32 = "libseat_close_seat";
