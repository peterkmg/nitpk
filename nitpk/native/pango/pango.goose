// Single-paragraph layout, font description and object lifetime.
namespace pango;

const SCALE: i32 = 1024;
const ELLIPSIZE_END: i32 = 3;

extern fn font(name: const u8&) -> u64 = "pango_font_description_from_string";

extern fn font_size(font: u64, size: f64) = "pango_font_description_set_absolute_size";

extern fn free_font(font: u64) = "pango_font_description_free";

extern fn set_font(layout: u64, font: u64) = "pango_layout_set_font_description";

extern fn set_text(layout: u64, text: const u8&, len: i32) = "pango_layout_set_text";

extern fn set_width(layout: u64, width: i32) = "pango_layout_set_width";

extern fn single_line(layout: u64, enabled: i32) = "pango_layout_set_single_paragraph_mode";

extern fn ellipsize(layout: u64, mode: i32) = "pango_layout_set_ellipsize";

extern fn baseline(layout: u64) -> i32 = "pango_layout_get_baseline";

extern fn ellipsized(layout: u64) -> i32 = "pango_layout_is_ellipsized";

extern fn unref(obj: u64) = "g_object_unref";
