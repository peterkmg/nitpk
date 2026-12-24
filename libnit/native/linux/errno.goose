namespace linux;

const ENOENT: i32 = 2;
const EINTR: i32 = 4;
const EAGAIN: i32 = 11;

extern fn errno() -> i32 = "shim_errno";
