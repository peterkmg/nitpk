#include <libseat.h>
#include <stdint.h>
#include <string.h>

// The probe dispatches one seat on its opening thread.
static thread_local uint8_t event;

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

uint8_t shim_seat_take_event(void)
{
  uint8_t value = event;
  event = 0;
  return value;
}

uintptr_t shim_seat_open(void)
{
  static const struct libseat_seat_listener listener
      = { .enable_seat = enable_seat, .disable_seat = disable_seat };
  event = 0;
  return (uintptr_t)libseat_open_seat(&listener, &event);
}

int32_t shim_seat_open_device(uintptr_t seat, const char* path, void* out)
{
  int fd = -1;
  int id = libseat_open_device((struct libseat*)seat, path, &fd);
  memcpy(out, &fd, sizeof(fd));
  return id;
}
