#include <pixman.h>
#include <stdint.h>
#include <string.h>

// Goose packs ordinary structs to 1-byte alignment, so every entry point copies through
// stack-aligned storage.
static_assert(sizeof(pixman_region32_t) == 3 * sizeof(uint64_t));
static_assert(sizeof(pixman_bool_t) == sizeof(int32_t));

static inline pixman_region32_t load_region(const void* src)
{
  pixman_region32_t value;
  memcpy(&value, src, sizeof(value));
  return value;
}

static inline void store_region(void* dst, const pixman_region32_t* value)
{
  memcpy(dst, value, sizeof(*value));
}

void shim_pixman_region32_init(void* dest)
{
  pixman_region32_t value;
  pixman_region32_init(&value);
  store_region(dest, &value);
}

void shim_pixman_region32_init_rect(void* dest, int32_t x, int32_t y, uint32_t width,
                                    uint32_t height)
{
  pixman_region32_t value;
  pixman_region32_init_rect(&value, x, y, width, height);
  store_region(dest, &value);
}

void shim_pixman_region32_fini(void* value)
{
  pixman_region32_t region = load_region(value);
  pixman_region32_fini(&region);
  store_region(value, &region);
}

int32_t shim_pixman_region32_copy(void* dest, const void* source)
{
  if (dest == source) {
    return 1;
  }

  pixman_region32_t dst_val = load_region(dest);
  const pixman_region32_t src_val = load_region(source);
  const pixman_bool_t ok = pixman_region32_copy(&dst_val, &src_val);
  store_region(dest, &dst_val);
  return ok;
}

int32_t shim_pixman_region32_union(void* dest, const void* a, const void* b)
{
  pixman_region32_t dst_val = load_region(dest);
  pixman_region32_t a_val;
  pixman_region32_t b_val;

  const pixman_region32_t* pa = (a == dest) ? &dst_val : (a_val = load_region(a), &a_val);
  const pixman_region32_t* pb = (b == dest) ? &dst_val
      : (b == a)                            ? pa
                                            : (b_val = load_region(b), &b_val);

  const pixman_bool_t ok = pixman_region32_union(&dst_val, pa, pb);
  store_region(dest, &dst_val);
  return ok;
}

int32_t shim_pixman_region32_subtract(void* dest, const void* a, const void* b)
{
  pixman_region32_t dst_val = load_region(dest);
  pixman_region32_t a_val;
  pixman_region32_t b_val;

  const pixman_region32_t* pa = (a == dest) ? &dst_val : (a_val = load_region(a), &a_val);
  const pixman_region32_t* pb = (b == dest) ? &dst_val
      : (b == a)                            ? pa
                                            : (b_val = load_region(b), &b_val);

  const pixman_bool_t ok = pixman_region32_subtract(&dst_val, pa, pb);
  store_region(dest, &dst_val);
  return ok;
}

int32_t shim_pixman_region32_n_rects(const void* value)
{
  const pixman_region32_t region = load_region(value);
  return pixman_region32_n_rects(&region);
}

int32_t shim_pixman_region32_contains(const void* value, int32_t x, int32_t y)
{
  const pixman_region32_t region = load_region(value);
  return pixman_region32_contains_point(&region, x, y, nullptr);
}

void shim_pixman_region32_box_at(const void* value, int32_t index, void* x1, void* y1, void* x2,
                                 void* y2)
{
  const pixman_region32_t region = load_region(value);
  const pixman_box32_t* box = &pixman_region32_rectangles(&region, nullptr)[index];
  memcpy(x1, &box->x1, sizeof(box->x1));
  memcpy(y1, &box->y1, sizeof(box->y1));
  memcpy(x2, &box->x2, sizeof(box->x2));
  memcpy(y2, &box->y2, sizeof(box->y2));
}
