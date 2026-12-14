// Read-only SHM pixels shared by the protocol and renderer.
namespace core;

// Supported wl_shm v1 pixel formats. ARGB8888 carries premultiplied alpha.
enum ShmFormat {
  Argb8888,
  Xrgb8888,
}

// Borrowed read-only view of a compositor-owned private pixel copy.
struct PixelView {
  valid: bool = false,
  format: ShmFormat = ShmFormat.Xrgb8888,
  width: i32 = 0,
  height: i32 = 0,
  stride: i32 = 0,
  bytes: const u8[:] = ""[..0],
}
