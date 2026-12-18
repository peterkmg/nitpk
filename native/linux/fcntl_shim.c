#define _GNU_SOURCE // Required for Linux F_GET_SEALS on glibc and musl.
#include <errno.h>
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

int32_t shim_get_fd_seals(int32_t fd)
{
#ifdef F_GET_SEALS
  return fcntl(fd, F_GET_SEALS);
#else
  (void)fd;
  errno = EINVAL;
  return -1;
#endif
}

int32_t shim_add_seals(int32_t fd, int32_t seals)
{
  return fcntl(fd, F_ADD_SEALS, seals);
}
