// Pango layout on a Cairo context.
namespace pangocairo;

extern fn create_layout(context: u64) -> u64 = "pango_cairo_create_layout";

extern fn show_layout(context: u64, layout: u64) = "pango_cairo_show_layout";
