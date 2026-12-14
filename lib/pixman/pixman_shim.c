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

void shim_pixman_region32_box_at(const pixman_region32_t* region, int32_t index, int32_t* x1,
                                 int32_t* y1, int32_t* x2, int32_t* y2)
{
  const pixman_box32_t* box = &pixman_region32_rectangles(region, nullptr)[index];
  *x1 = box->x1;
  *y1 = box->y1;
  *x2 = box->x2;
  *y2 = box->y2;
}
