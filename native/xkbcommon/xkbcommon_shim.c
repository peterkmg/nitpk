#include <stdint.h>
#include <string.h>
#include <xkbcommon/xkbcommon.h>

uint32_t shim_xkb_update_mask(uint64_t state, const void* src)
{
  uint32_t mask[4];
  memcpy(mask, src, sizeof(mask));
  return xkb_state_update_mask((struct xkb_state*)(uintptr_t)state, mask[0], mask[1], mask[2], 0, 0,
                               mask[3]);
}
