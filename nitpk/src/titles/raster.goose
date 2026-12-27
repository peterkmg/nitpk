// One shaped, clipped strip per server frame. Pango resolves fallback runs and bidi ordering.
namespace titles;

import os;

import libnit;
import native.cairo.cairo;
import native.pango.pango;
import native.pango.pangocairo;
import src.config.model;

const FACE = "Sans Medium\0";
const MAX_WIDTH: i32 = 2048;

struct Key {
  top: ds::Handle = ds::Handle {},
  width: i32 = 0,
  scale: i32 = 120,
  icon_revision: u64 = 0,
  text: u8[..wayland::MAX_METADATA_BYTES] = [],
}

struct Job {
  key: Key = Key {},
  icon: config::Icon = config::Icon {},
}

struct Result {
  key: Key,
  height: i32,
  elapsed: i64,
  ellipsis: bool,
  pixels: u8[],
}

fn scaled(value: i32, scale: i32) -> i32 {
  return (value * scale + 60) / 120;
}

fn paint_text(context: u64, key: const Key&, left: i32, width: i32, ellipsis: bool&) -> bool {
  let layout = pangocairo::create_layout(context);
  guard layout != 0 else { return false; }
  defer pango::unref(layout);

  let font = pango::font(FACE[0]);
  guard font != 0 else { return false; }
  defer pango::free_font(font);

  pango::font_size(font, scaled(14, key.scale) * pango::SCALE);
  pango::set_font(layout, font);
  pango::set_text(layout, key.text[0], key.text.len as i32);
  pango::single_line(layout, 1);
  pango::set_width(layout, width * pango::SCALE);
  pango::ellipsize(layout, pango::ELLIPSIZE_END);
  ellipsis = pango::ellipsized(layout) != 0;

  let y = scaled(17, key.scale) - pango::baseline(layout) / pango::SCALE;
  cairo::move_to(context, left, y);
  cairo::source(context, 0.96, 0.97, 0.99);
  pangocairo::show_layout(context, layout);
  return cairo::status(context) == 0;
}

fn paint_icon(job: const Job&, pixels: u8[:], left: i32, side: i32, height: i32) {
  let top = (height - side) / 2;
  for y in side {
    for x in side {
      let src = ((y * config::ICON_SIDE / side) * config::ICON_SIDE + x * config::ICON_SIDE / side) * 4;
      let dst = ((y + top) * job.key.width + left + x) * 4;
      pixels[dst..dst + 4].copy_from(job.icon.bytes[src..src + 4]);
    }
  }
}

fn rasterize(job: const Job&, pixels: u8[>..]&, ellipsis: bool&) -> bool {
  let key .= job.key;
  guard key.width > 0 && key.width <= MAX_WIDTH && key.scale >= 120 && key.scale <= 480 else { return false; }
  let height = scaled(24, key.scale);
  let surface = cairo::image(cairo::ARGB32, key.width, height);
  defer cairo::surface_destroy(surface);
  guard cairo::surface_status(surface) == 0 && cairo::stride(surface) == key.width * 4 else { return false; }

  let padding = scaled(8, key.scale);
  let icon = scaled(config::ICON_SIDE, key.scale);
  let show = job.icon.bytes.len == config::ICON_BYTES && key.width >= padding * 2 + icon;
  let left = if show { icon + padding * 2 } else { padding };
  let width = key.width - left - padding;
  if key.text.len > 0 && width > 0 {
    let context = cairo::create(surface);
    defer cairo::destroy(context);
    guard paint_text(context, key, left, width, ellipsis) else { return false; }
  }

  cairo::flush(surface);
  let data = cairo::data(surface);
  guard data != 0 else { return false; }
  pixels.resize((key.width as i64) * height * 4, 0);
  platform::read_mapped(data, 0, pixels[0], pixels.len as u64);
  if show { paint_icon(job, pixels, padding, icon, height); }
  return true;
}

thread_fn worker(fd: i32) {
  var pixels: u8[>..] = [];
  loop {
    let job = qget<Job>();
    if !job.key.top.is_set() { break; }

    let start = clock_ns();
    var ellipsis = false;
    pixels.clear();
    let ok = rasterize(job, pixels, ellipsis);
    let _ = qput(Result {
      key: job.key,
      height: if ok { scaled(24, job.key.scale) } else { 0 },
      elapsed: clock_ns() - start,
      ellipsis: ellipsis,
      pixels: pixels[..],
    });
    let _ = platform::wakeup_signal(fd);
  }
}
