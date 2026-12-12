#include <signal.h>
#include <stdint.h>

int32_t shim_ignore_signal(int32_t number)
{
  return signal(number, SIG_IGN) == SIG_ERR ? -1 : 0;
}
