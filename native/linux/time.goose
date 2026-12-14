// POSIX clock readings in nanoseconds.
namespace linux;

// Reads a nonnegative POSIX clock timestamp.
//
// **Parameters**
//
// - `clock_id` — Clock identifier announced by the compositor.
//
// **Returns**
//
// Nanoseconds on that clock, or -1 if unavailable or outside the signed range.
extern fn clock_time_ns(clock_id: i32) -> i64 = "shim_clock_time_ns";
