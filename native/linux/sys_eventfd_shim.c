#include <stdint.h>
#include <string.h>
#include <sys/eventfd.h>
#include <unistd.h>

int32_t shim_eventfd_create(uint32_t initval, int32_t flags)
{
  return eventfd(initval, flags);
}

int32_t shim_eventfd_read(int32_t fd, void* out)
{
  uint64_t value = 0;
  const ssize_t n = read(fd, &value, sizeof(value));
  if (n != (ssize_t)sizeof(value)) {
    return -1;
  }

  memcpy(out, &value, sizeof(value));
  return 0;
}

int32_t shim_eventfd_write(int32_t fd, uint64_t val)
{
  const ssize_t n = write(fd, &val, sizeof(val));
  return n == (ssize_t)sizeof(val) ? 0 : -1;
}
