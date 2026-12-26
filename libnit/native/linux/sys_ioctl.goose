// Fixed-signature Linux socket queue query.
namespace linux;

extern fn queued_bytes(fd: i32) -> i32 = "shim_queued_bytes";
