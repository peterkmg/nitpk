#include <errno.h>
#include <stdint.h>

int32_t shim_errno()
{
  return errno;
}
