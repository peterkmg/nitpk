namespace linux;

const SIGINT: i32 = 2;
const SIGPIPE: i32 = 13;
const SIGTERM: i32 = 15;

extern fn ignore_signal(number: i32) -> i32 = "shim_ignore_signal";
