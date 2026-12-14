// System libwayland-client bindings for the parent connection only.
namespace parent;

const COMPOSITOR: u32 = 1;
const WM_BASE: u32 = 2;
const DONE: u32 = 3;
const PING: u32 = 4;
const SIZE: u32 = 5;
const CONFIGURE: u32 = 6;
const CLOSE: u32 = 7;

// One copied listener invocation. Registry events use serial for the global name.
struct Event {
  kind: u32 = 0,
  serial: u32 = 0,
  width: i32 = 0,
  height: i32 = 0,
}

extern fn connect_fd(fd: i32) -> u64 = "wl_display_connect_to_fd";

extern fn disconnect(display: u64) = "wl_display_disconnect";

extern fn prepare_read(display: u64) -> i32 = "wl_display_prepare_read";

extern fn read_events(display: u64) -> i32 = "wl_display_read_events";

extern fn cancel_read(display: u64) = "wl_display_cancel_read";

extern fn flush(display: u64) -> i32 = "wl_display_flush";

extern fn destroy(proxy: u64) = "wl_proxy_destroy";

extern fn dispatch(display: u64, event: Event&) -> i32 = "shim_wl_dispatch";

extern fn registry(display: u64) -> u64 = "shim_wl_registry";

extern fn sync(display: u64) -> u64 = "shim_wl_sync";

extern fn compositor(registry: u64, name: u32, version: u32) -> u64 = "shim_wl_compositor";

extern fn wm_base(registry: u64, name: u32, version: u32) -> u64 = "shim_wl_wm";

extern fn surface(compositor: u64) -> u64 = "shim_wl_surface";

extern fn xdg_surface(wm: u64, surface: u64) -> u64 = "shim_wl_xdg_surface";

extern fn toplevel(role: u64) -> u64 = "shim_wl_toplevel";

extern fn title(top: u64, title: const u8&) = "shim_wl_title";

extern fn commit(surface: u64) = "shim_wl_commit";

extern fn ack(role: u64, serial: u32) = "shim_wl_ack";

extern fn pong(wm: u64, serial: u32) = "shim_wl_pong";
