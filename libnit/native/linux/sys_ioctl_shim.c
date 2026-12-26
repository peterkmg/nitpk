#include <stdint.h>
#include <sys/ioctl.h>

int32_t shim_queued_bytes(int32_t fd)
{
  int bytes;
  return ioctl(fd, TIOCOUTQ, &bytes) == 0 ? bytes : -1;
}
