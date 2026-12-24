// Raw flock constants and C ABI binding.
namespace linux;

const LOCK_EX: i32 = 2;
const LOCK_NB: i32 = 4;

extern fn flock(fd: i32, op: i32) -> i32;
