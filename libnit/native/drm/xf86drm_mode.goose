// Atomic modesetting and one-plane XRGB8888 framebuffers.
namespace drm;

const CRTC: u32 = 0xcccccccc;
const PLANE: u32 = 0xeeeeeeee;
const CONNECTOR: u32 = 0xc0c0c0c0;
const XRGB: u32 = 0x34325258;
const CONNECTED: i32 = 1;
const PRIMARY: u64 = 1;
const PREFERRED: u32 = 8;
const EVENT: u32 = 1;
const TEST: u32 = 256;
const NONBLOCK: u32 = 512;
const MODESET: u32 = 1024;

extern fn resources(fd: i32) -> u64 = "drmModeGetResources";

extern fn free_resources(res: u64) = "drmModeFreeResources";

extern fn resource(res: u64, kind: u32, index: u32) -> u32 = "shim_drm_resource";

extern fn connector(fd: i32, id: u32) -> u64 = "drmModeGetConnector";

extern fn free_connector(obj: u64) = "drmModeFreeConnector";

extern fn connection(obj: u64, enc: u32&, count: u32&) -> i32 = "shim_drm_connector";

extern fn encoder(obj: u64, index: u32) -> u32 = "shim_drm_encoder";

extern fn crtcs(fd: i32, id: u32, current: u32&) -> u32 = "shim_drm_crtcs";

struct Timing {
  width: u32 = 0,
  height: u32 = 0,
  clock: u32 = 0,
  htotal: u32 = 0,
  vtotal: u32 = 0,
}

struct Plane {
  object: u32,
  pitch: u32,
}

extern fn mode(obj: u64, index: u32, timing: Timing&) -> u32 = "shim_drm_mode";

extern fn blob(fd: i32, obj: u64, index: u32, id: u32&) -> i32 = "shim_drm_blob";

extern fn destroy_blob(fd: i32, id: u32) -> i32 = "drmModeDestroyPropertyBlob";

extern fn planes(fd: i32) -> u64 = "drmModeGetPlaneResources";

extern fn free_planes(obj: u64) = "drmModeFreePlaneResources";

extern fn plane(obj: u64, index: u32) -> u32 = "shim_drm_plane";

extern fn plane_crtcs(fd: i32, id: u32, format: u32) -> u32 = "shim_drm_plane_crtcs";

extern fn property(fd: i32, id: u32, kind: u32, name: const u8&, value: u64&) -> u32 = "shim_drm_property";

extern fn dumb(fd: i32, w: u32, h: u32, obj: u32&, pitch: u32&, bytes: u64&) -> i32 = "shim_drm_dumb";

extern fn destroy_dumb(fd: i32, obj: u32) -> i32 = "drmModeDestroyDumbBuffer";

extern fn add_fb(fd: i32, w: u32, h: u32, format: u32, plane: const Plane&, fb: u32&) -> i32 = "shim_drm_fb";

extern fn remove_fb(fd: i32, fb: u32) -> i32 = "drmModeRmFB";

extern fn fill(fd: i32, obj: u32, bytes: u64, pixel: u32) -> i32 = "shim_drm_fill";

extern fn request() -> u64 = "drmModeAtomicAlloc";

extern fn free_request(req: u64) = "drmModeAtomicFree";

extern fn add(req: u64, obj: u32, prop: u32, value: u64) -> i32 = "drmModeAtomicAddProperty";

extern fn commit(fd: i32, req: u64, flags: u32, data: u64) -> i32 = "drmModeAtomicCommit";

extern fn event(fd: i32, timeout: i32, token: u64&, crtc: u32&, sequence: u32&, stamp: u64&) -> i32 = "shim_drm_event";

extern fn readable(fd: i32, timeout: i32) -> i32 = "shim_drm_readable";
