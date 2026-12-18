#include <stdint.h>
#include <string.h>
#include <wayland-client.h>

#include "../../build/xdg-shell-client.h"

#define PROXY(type, value) ((struct type*)(uintptr_t)(value))
#define TOKEN(value) ((uint64_t)(uintptr_t)(value))

// Dispatch one event at a time. Never call back into a running Goose program.
struct shim_event {
  uint32_t kind, serial;
  int32_t width, height;
  uint32_t extra;
};

static_assert(sizeof(struct shim_event) == 20);

static thread_local struct shim_event event;

static void global(void* data, struct wl_registry* registry, uint32_t name, const char* interface,
                   uint32_t version)
{
  (void)data;
  (void)registry;

  if (strcmp(interface, wl_seat_interface.name) == 0) {
    event = (struct shim_event) { .kind = 8, .serial = name, .extra = version };
  } else if (strcmp(interface, wl_compositor_interface.name) == 0) {
    event = (struct shim_event) { .kind = 1, .serial = name };
  } else if (strcmp(interface, xdg_wm_base_interface.name) == 0) {
    event = (struct shim_event) { .kind = 2, .serial = name };
  }
}

static void removed(void* data, struct wl_registry* registry, uint32_t name)
{
  (void)data;
  (void)registry;
  event = (struct shim_event) { .kind = 9, .serial = name };
}

static void done(void* data, struct wl_callback* callback, uint32_t serial)
{
  (void)data;
  (void)callback;

  event = (struct shim_event) { .kind = 3, .serial = serial };
}

static void ping(void* data, struct xdg_wm_base* wm, uint32_t serial)
{
  (void)data;
  (void)wm;

  event = (struct shim_event) { .kind = 4, .serial = serial };
}

static void configure(void* data, struct xdg_toplevel* top, int32_t width, int32_t height,
                      struct wl_array* states)
{
  (void)data;
  (void)top;
  (void)states;

  event = (struct shim_event) { .kind = 5, .width = width, .height = height };
}

static void surface_configure(void* data, struct xdg_surface* surface, uint32_t serial)
{
  (void)data;
  (void)surface;

  event = (struct shim_event) { .kind = 6, .serial = serial };
}

static void close_window(void* data, struct xdg_toplevel* top)
{
  (void)data;
  (void)top;

  event = (struct shim_event) { .kind = 7 };
}

int32_t shim_wl_dispatch(uint64_t display, void* out)
{
  event = (struct shim_event) { };

  int result = wl_display_dispatch_pending_single(PROXY(wl_display, display));
  memcpy(out, &event, sizeof(event));

  return result;
}

uint64_t shim_wl_registry(uint64_t display)
{
  static const struct wl_registry_listener listener = { global, removed };
  struct wl_registry* registry = wl_display_get_registry(PROXY(wl_display, display));

  if (registry) wl_registry_add_listener(registry, &listener, nullptr);

  return TOKEN(registry);
}

uint64_t shim_wl_sync(uint64_t display)
{
  static const struct wl_callback_listener listener = { done };
  struct wl_callback* callback = wl_display_sync(PROXY(wl_display, display));

  if (callback) wl_callback_add_listener(callback, &listener, nullptr);

  return TOKEN(callback);
}

uint64_t shim_wl_compositor(uint64_t registry, uint32_t name, uint32_t version)
{
  return TOKEN(
      wl_registry_bind(PROXY(wl_registry, registry), name, &wl_compositor_interface, version));
}

uint64_t shim_wl_wm(uint64_t registry, uint32_t name, uint32_t version)
{
  static const struct xdg_wm_base_listener listener = { ping };
  struct xdg_wm_base* wm
      = wl_registry_bind(PROXY(wl_registry, registry), name, &xdg_wm_base_interface, version);

  if (wm) xdg_wm_base_add_listener(wm, &listener, nullptr);

  return TOKEN(wm);
}

uint64_t shim_wl_surface(uint64_t compositor)
{
  return TOKEN(wl_compositor_create_surface(PROXY(wl_compositor, compositor)));
}

uint64_t shim_wl_xdg_surface(uint64_t wm, uint64_t surface)
{
  static const struct xdg_surface_listener listener = { surface_configure };
  struct xdg_surface* role
      = xdg_wm_base_get_xdg_surface(PROXY(xdg_wm_base, wm), PROXY(wl_surface, surface));

  if (role) xdg_surface_add_listener(role, &listener, nullptr);

  return TOKEN(role);
}

uint64_t shim_wl_toplevel(uint64_t role)
{
  static const struct xdg_toplevel_listener listener
      = { .configure = configure, .close = close_window };

  struct xdg_toplevel* top = xdg_surface_get_toplevel(PROXY(xdg_surface, role));

  if (top) xdg_toplevel_add_listener(top, &listener, nullptr);

  return TOKEN(top);
}

void shim_wl_title(uint64_t top, const uint8_t* title)
{
  xdg_toplevel_set_title(PROXY(xdg_toplevel, top), (const char*)title);
}

void shim_wl_commit(uint64_t surface)
{
  wl_surface_commit(PROXY(wl_surface, surface));
}

void shim_wl_ack(uint64_t role, uint32_t serial)
{
  xdg_surface_ack_configure(PROXY(xdg_surface, role), serial);
}

void shim_wl_pong(uint64_t wm, uint32_t serial)
{
  xdg_wm_base_pong(PROXY(xdg_wm_base, wm), serial);
}

// Copy listener arguments while libwayland still owns their storage.
static void capabilities(void*, struct wl_seat*, uint32_t caps)
{
  event = (struct shim_event) { .kind = 10, .serial = caps };
}

static void seat_name(void*, struct wl_seat*, const char*) { }

static void pointer_enter(void*, struct wl_pointer*, uint32_t serial, struct wl_surface*,
                          wl_fixed_t x, wl_fixed_t y)
{
  event = (struct shim_event) { .kind = 11, .serial = serial, .width = x, .height = y };
}

static void pointer_leave(void*, struct wl_pointer*, uint32_t, struct wl_surface*)
{
  event = (struct shim_event) { .kind = 12 };
}

static void motion(void*, struct wl_pointer*, uint32_t time, wl_fixed_t x, wl_fixed_t y)
{
  event = (struct shim_event) { .kind = 13, .serial = time, .width = x, .height = y };
}

static void button(void*, struct wl_pointer*, uint32_t, uint32_t time, uint32_t code,
                   uint32_t state)
{
  event = (struct shim_event) {
    .kind = 14, .serial = time, .width = (int32_t)code, .height = (int32_t)state
  };
}

static void axis(void*, struct wl_pointer*, uint32_t time, uint32_t axis, wl_fixed_t value)
{
  event
      = (struct shim_event) { .kind = 15, .serial = time, .width = (int32_t)axis, .height = value };
}

static void frame(void*, struct wl_pointer*)
{
  event = (struct shim_event) { .kind = 16 };
}

static void source(void*, struct wl_pointer*, uint32_t source)
{
  event = (struct shim_event) { .kind = 17, .serial = source };
}

static void stop(void*, struct wl_pointer*, uint32_t time, uint32_t axis)
{
  event = (struct shim_event) { .kind = 18, .serial = time, .width = (int32_t)axis };
}

static void discrete(void*, struct wl_pointer*, uint32_t axis, int32_t steps)
{
  event = (struct shim_event) { .kind = 19, .width = (int32_t)axis, .height = steps };
}

static void keymap(void*, struct wl_keyboard*, uint32_t format, int32_t fd, uint32_t size)
{
  event = (struct shim_event) { .kind = 20, .serial = format, .width = fd, .extra = size };
}

static thread_local uint32_t held[128];

static void keyboard_enter(void*, struct wl_keyboard*, uint32_t, struct wl_surface*,
                           struct wl_array* keys)
{
  event = (struct shim_event) { .kind = 21, .extra = (uint32_t)keys->size };
  if (keys->size && keys->size <= sizeof(held)) memcpy(held, keys->data, keys->size);
}

void shim_wl_enter_keys(void* out)
{
  memcpy(out, held, sizeof(held));
}

static void keyboard_leave(void*, struct wl_keyboard*, uint32_t, struct wl_surface*)
{
  event = (struct shim_event) { .kind = 22 };
}

static void key(void*, struct wl_keyboard*, uint32_t, uint32_t time, uint32_t code, uint32_t state)
{
  event = (struct shim_event) {
    .kind = 23, .serial = time, .width = (int32_t)code, .height = (int32_t)state
  };
}

static void modifiers(void*, struct wl_keyboard*, uint32_t, uint32_t depressed, uint32_t latched,
                      uint32_t locked, uint32_t group)
{
  event = (struct shim_event) { .kind = 24,
                                .serial = depressed,
                                .width = (int32_t)latched,
                                .height = (int32_t)locked,
                                .extra = group };
}

static void repeat_info(void*, struct wl_keyboard*, int32_t rate, int32_t delay)
{
  event = (struct shim_event) { .kind = 25, .width = rate, .height = delay };
}

uint64_t shim_wl_seat(uint64_t registry, uint32_t name, uint32_t version)
{
  static const struct wl_seat_listener listener = { capabilities, seat_name };
  struct wl_seat* seat
      = wl_registry_bind(PROXY(wl_registry, registry), name, &wl_seat_interface, version);
  if (seat) wl_seat_add_listener(seat, &listener, nullptr);
  return TOKEN(seat);
}

uint64_t shim_wl_pointer(uint64_t seat)
{
  static const struct wl_pointer_listener listener = { .enter = pointer_enter,
                                                       .leave = pointer_leave,
                                                       .motion = motion,
                                                       .button = button,
                                                       .axis = axis,
                                                       .frame = frame,
                                                       .axis_source = source,
                                                       .axis_stop = stop,
                                                       .axis_discrete = discrete };
  struct wl_pointer* ptr = wl_seat_get_pointer(PROXY(wl_seat, seat));
  if (ptr) wl_pointer_add_listener(ptr, &listener, nullptr);
  return TOKEN(ptr);
}

uint64_t shim_wl_keyboard(uint64_t seat)
{
  static const struct wl_keyboard_listener listener
      = { keymap, keyboard_enter, keyboard_leave, key, modifiers, repeat_info };
  struct wl_keyboard* kb = wl_seat_get_keyboard(PROXY(wl_seat, seat));
  if (kb) wl_keyboard_add_listener(kb, &listener, nullptr);
  return TOKEN(kb);
}

void shim_wl_pointer_release(uint64_t ptr)
{
  wl_pointer_release(PROXY(wl_pointer, ptr));
}

void shim_wl_keyboard_release(uint64_t kb)
{
  wl_keyboard_release(PROXY(wl_keyboard, kb));
}

void shim_wl_seat_release(uint64_t seat)
{
  wl_seat_release(PROXY(wl_seat, seat));
}
