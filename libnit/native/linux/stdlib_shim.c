#define _POSIX_C_SOURCE 200809L
#include <stdint.h>
#include <stdlib.h>

// Goose declares byte pointers as unsigned, unlike the libc environment functions.
int32_t shim_setenv(const uint8_t* name, const uint8_t* value, int32_t overwrite)
{
  return setenv((const char*)name, (const char*)value, overwrite);
}

int32_t shim_unsetenv(const uint8_t* name)
{
  return unsetenv((const char*)name);
}
