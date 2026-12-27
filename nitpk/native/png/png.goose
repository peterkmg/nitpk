// libpng simplified memory decoder with a caller-provided BGRA destination.
namespace png;

extern fn decode(src: const u8&, len: u64, dst: u8&, width: u32, height: u32) -> i32 = "shim_png_bgra";
