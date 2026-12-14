#define _POSIX_C_SOURCE 200809L
#include <fcntl.h>
#include <stdint.h>

int32_t shim_open_with_mode(const uint8_t* path, int32_t flags, uint32_t mode)
{
  return open((const char*)path, flags, (mode_t)mode);
}

int32_t shim_dup_fd_cloexec(int32_t fd, int32_t minimum_fd)
{
  return fcntl(fd, F_DUPFD_CLOEXEC, minimum_fd);
}

int32_t shim_get_fd_flags(int32_t fd)
{
  return fcntl(fd, F_GETFL);
}
