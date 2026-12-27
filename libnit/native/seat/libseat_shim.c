#include <libseat.h>
#include <stdint.h>
#include <string.h>

static void enable_seat(struct libseat* seat, void* data)
{
  (void)seat;
  *(uint8_t*)data = 1;
}

static void disable_seat(struct libseat* seat, void* data)
{
  (void)seat;
  *(uint8_t*)data = 2;
}

uintptr_t shim_seat_open(void* event)
{
  static const struct libseat_seat_listener listener
      = { .enable_seat = enable_seat, .disable_seat = disable_seat };
  return (uintptr_t)libseat_open_seat(&listener, event);
}

int32_t shim_seat_open_device(uintptr_t seat, const char* path, void* out)
{
  int fd = -1;
  int id = libseat_open_device((struct libseat*)seat, path, &fd);
  memcpy(out, &fd, sizeof(fd));
  return id;
}
