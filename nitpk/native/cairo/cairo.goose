// Cairo image surfaces and drawing contexts.
namespace cairo;

const ARGB32: i32 = 0;

extern fn image(format: i32, width: i32, height: i32) -> u64 = "cairo_image_surface_create";

extern fn surface_status(image: u64) -> i32 = "cairo_surface_status";

extern fn surface_destroy(image: u64) = "cairo_surface_destroy";

extern fn flush(image: u64) = "cairo_surface_flush";

extern fn stride(image: u64) -> i32 = "cairo_image_surface_get_stride";

extern fn data(image: u64) -> u64 = "cairo_image_surface_get_data";

extern fn create(image: u64) -> u64 = "cairo_create";

extern fn destroy(context: u64) = "cairo_destroy";

extern fn status(context: u64) -> i32 = "cairo_status";

extern fn source(context: u64, r: f64, g: f64, b: f64) = "cairo_set_source_rgb";

extern fn move_to(context: u64, x: f64, y: f64) = "cairo_move_to";
