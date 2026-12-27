// The shell supplies premultiplied BGRA pixels. The window owns the CPU copy until replacement.
namespace wayland;

const MAX_CAPTION_BYTES: i64 = 32 * 1024 * 1024;

struct Caption {
  offset: i64 = 0,
  width: i32 = 0,
  height: i32 = 0,
}

fn release_caption(state: State&, win: Window&) {
  if win.frame.caption == 0 { return; }

  let pool = state.pixels;
  guard pool;

  let offset = win.caption.offset;
  let bytes = (win.caption.width as i64) * win.caption.height * 4;
  pool.free_slice(pool.items[offset..offset + bytes]);
  state.caption_bytes -= bytes;
  win.caption = Caption {};
  win.frame.caption = 0;
}

// Replace a decorated window's title strip without changing its input geometry.
//
// **Parameters**
//
// - `state` owns the desktop and pixel pool.
// - `top` identifies the mapped toplevel.
// - `width` and `height` give the physical size, both zero for removal.
// - `pixels` contains tightly packed premultiplied BGRA rows.
//
// **Returns**
//
// True after publication or a redundant removal. False preserves the old content on invalid input or quota exhaustion.
fn set_caption(state: State&, top: ds::Handle, width: i32, height: i32, pixels: const u8[:]) -> bool {
  let surface = state.live_window_surface(top);
  let pool = state.pixels;
  guard surface && pool && surface.window.frame.outer.width > 0 else { return false; }
  let win .= surface.window;
  if width == 0 && height == 0 && pixels.len == 0 {
    if win.frame.caption != 0 {
      state.release_caption(win);
      state.desktop.revision += 1;
    }
    return true;
  }

  guard width > 0
    && width <= 2048
    && height > 0
    && height <= 128
    && pixels.len == (width as i64) * height * 4 else { return false; }

  let old = (win.caption.width as i64) * win.caption.height * 4;
  guard state.caption_bytes - old + pixels.len <= MAX_CAPTION_BYTES else { return false; }

  if old == pixels.len {
    let start = win.caption.offset;
    pool.items[start..start + old].move_from(pixels);
  } else {
    state.release_caption(win);
    let dst = pool.alloc_copy(pixels);
    win.caption.offset = pool.items.range_index(dst);
    state.caption_bytes += pixels.len;
  }

  win.caption.width = width;
  win.caption.height = height;
  state.desktop.revision += 1;
  win.frame.caption = state.desktop.revision;
  return true;
}
