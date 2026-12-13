#include <pixman.h>
#include <stdint.h>

// Goose reserves three aligned words for each opaque region record.
static_assert(sizeof(pixman_region32_t) == 3 * sizeof(uint64_t));
static_assert(alignof(pixman_region32_t) <= alignof(uint64_t));
static_assert(sizeof(pixman_bool_t) == sizeof(int32_t));

int32_t shim_pixman_region32_contains(const pixman_region32_t* region, int32_t x, int32_t y)
{
  return pixman_region32_contains_point(region, x, y, nullptr);
}
