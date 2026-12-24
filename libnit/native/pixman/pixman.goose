// Alignment-safe bindings to Pixman's 32-bit integer regions.
namespace pixman;

// Opaque inline region storage. The shim verifies size against pixman.h and copies via aligned locals.
struct Region32 {
  storage: u64[3] = [0; 3],
}

extern fn init(dest: Region32&) = "shim_pixman_region32_init";

extern fn init_rect(dest: Region32&, x: i32, y: i32, width: u32, height: u32) = "shim_pixman_region32_init_rect";

extern fn fini(value: Region32&) = "shim_pixman_region32_fini";

extern fn copy(dest: Region32&, source: const Region32&) -> i32 = "shim_pixman_region32_copy";

extern fn merge(dest: Region32&, a: const Region32&, b: const Region32&) -> i32 = "shim_pixman_region32_union";

extern fn subtract(dest: Region32&, a: const Region32&, b: const Region32&) -> i32 = "shim_pixman_region32_subtract";

extern fn count(value: const Region32&) -> i32 = "shim_pixman_region32_n_rects";

extern fn contains(value: const Region32&, x: i32, y: i32) -> i32 = "shim_pixman_region32_contains";

extern fn box_at(
  value: const Region32&,
  index: i32,
  x1: i32&,
  y1: i32&,
  x2: i32&,
  y2: i32&,
) = "shim_pixman_region32_box_at";
