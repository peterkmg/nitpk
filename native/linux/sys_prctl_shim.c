#include <stdint.h>
#include <sys/prctl.h>

int32_t shim_set_thread_name(const uint8_t* name)
{
  return prctl(PR_SET_NAME, (unsigned long)(const char*)name, 0, 0, 0);
}
