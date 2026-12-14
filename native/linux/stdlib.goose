// Process environment changes before starting worker threads.
namespace linux;

extern fn setenv(name: const u8&, value: const u8&, overwrite: i32) -> i32 = "shim_setenv";

extern fn unsetenv(name: const u8&) -> i32 = "shim_unsetenv";
