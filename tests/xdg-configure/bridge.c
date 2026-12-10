#include <stdbool.h>
#include <stdint.h>
#include <string.h>
#include <wayland-client.h>
#include "xdg-shell-client.h"

static struct wl_display *display;
static struct wl_registry *registry;
static struct wl_compositor *compositor;
static struct xdg_wm_base *shell;
static struct wl_surface *surface;
static struct xdg_surface *role;
static struct xdg_toplevel *toplevel;
static uint32_t configure_serial;
static uint32_t compositor_adv_version;
static uint32_t shell_adv_version;
static bool configured;
static bool closed;

static void ping(void *data, struct xdg_wm_base *wm, uint32_t serial) {
    xdg_wm_base_pong(wm, serial);
}

static const struct xdg_wm_base_listener shell_listener = { .ping = ping };

static void global_added(void *data, struct wl_registry *reg, uint32_t name,
                         const char *interface, uint32_t version) {
    if (!compositor && !strcmp(interface, wl_compositor_interface.name)) {
        compositor_adv_version = version;
        compositor = wl_registry_bind(reg, name, &wl_compositor_interface, 1);
    }
    if (!shell && !strcmp(interface, xdg_wm_base_interface.name)) {
        shell_adv_version = version;
        shell = wl_registry_bind(reg, name, &xdg_wm_base_interface, 1);
        if (shell) xdg_wm_base_add_listener(shell, &shell_listener, NULL);
    }
}

static void global_removed(void *data, struct wl_registry *reg, uint32_t name) {}

static const struct wl_registry_listener registry_listener = {
    .global = global_added,
    .global_remove = global_removed,
};

uint8_t connect_shell(void) {
    display = wl_display_connect(NULL);
    if (!display) return false;
    registry = wl_display_get_registry(display);
    if (!registry) return false;
    wl_registry_add_listener(registry, &registry_listener, NULL);
    return wl_display_roundtrip(display) >= 0 && compositor && shell;
}

static void configure(void *data, struct xdg_surface *xdg, uint32_t serial) {
    configure_serial = serial;
    configured = true;
}

static void geometry(void *data, struct xdg_toplevel *window,
                     int32_t width, int32_t height, struct wl_array *states) {}

static void close_toplevel(void *data, struct xdg_toplevel *window) {
    closed = true;
}

static const struct xdg_surface_listener role_listener = { .configure = configure };
static const struct xdg_toplevel_listener toplevel_listener = {
    .configure = geometry,
    .close = close_toplevel,
};

uint8_t begin_toplevel(void) {
    closed = configured = false;
    surface = wl_compositor_create_surface(compositor);
    if (!surface) return false;
    role = xdg_wm_base_get_xdg_surface(shell, surface);
    if (!role) return false;
    xdg_surface_add_listener(role, &role_listener, NULL);
    toplevel = xdg_surface_get_toplevel(role);
    if (!toplevel) return false;
    xdg_toplevel_add_listener(toplevel, &toplevel_listener, NULL);
    wl_surface_commit(surface);
    return true;
}

uint8_t await_configure(uint32_t *serial) {
    while (!configured && !closed) {
        if (wl_display_dispatch(display) < 0) return false;
    }
    *serial = configure_serial;
    return configured && !closed;
}

uint8_t acknowledge_and_destroy(uint32_t serial) {
    xdg_surface_ack_configure(role, serial);
    xdg_toplevel_destroy(toplevel);
    xdg_surface_destroy(role);
    wl_surface_destroy(surface);
    return wl_display_roundtrip(display) >= 0;
}

uint32_t compositor_advertised_version(void) {
    return compositor_adv_version;
}

uint32_t shell_advertised_version(void) {
    return shell_adv_version;
}

void disconnect_shell(void) {
    xdg_wm_base_destroy(shell);
    wl_compositor_destroy(compositor);
    wl_registry_destroy(registry);
    wl_display_disconnect(display);
}
