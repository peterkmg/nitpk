// DRM device capabilities.
namespace drm;

const ATOMIC: u64 = 3;
const DUMB_BUFFER: u64 = 1;

extern fn cap(fd: i32, cap: u64) -> i32 = "shim_drm_cap";

extern fn set_client_cap(fd: i32, cap: u64, value: u64) -> i32 = "drmSetClientCap";

extern fn is_master(fd: i32) -> i32 = "drmIsMaster";
