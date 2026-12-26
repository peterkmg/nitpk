// Linux getrandom(2) for process-local identifiers.
namespace linux;

extern fn getrandom(out: u8&, bytes: u64, flags: u32) -> i64;
