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
};

static_assert(sizeof(struct shim_event) == 16);

static thread_local struct shim_event event;

static void global(void* data, struct wl_registry* registry, uint32_t name, const char* interface,
                   uint32_t version)
{
  (void)data;
  (void)registry;
  (void)version;

  if (strcmp(interface, wl_compositor_interface.name) == 0) {
    event = (struct shim_event) { .kind = 1, .serial = name };
  } else if (strcmp(interface, xdg_wm_base_interface.name) == 0) {
    event = (struct shim_event) { .kind = 2, .serial = name };
  }
}

static void removed(void* data, struct wl_registry* registry, uint32_t name)
{
  (void)data;
  (void)registry;
  (void)name;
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
