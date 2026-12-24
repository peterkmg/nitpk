#define _POSIX_C_SOURCE 200809L
#include <stdint.h>
#include <time.h>

int64_t shim_clock_time_ns(int32_t clock_id)
{
  struct timespec value;
  if (clock_gettime(clock_id, &value) != 0 || value.tv_sec < 0
      || value.tv_sec > (INT64_MAX - value.tv_nsec) / 1000000000) {
    return -1;
  }
  return value.tv_sec * INT64_C(1000000000) + value.tv_nsec;
}
