#include <png.h>
#include <stdint.h>

// Restrict writes to the dimensions supplied by the caller, even for an inconsistent header.
int32_t shim_png_bgra(const uint8_t* src, uint64_t len, uint8_t* dst, uint32_t width,
                      uint32_t height)
{
  png_image image = { .version = PNG_IMAGE_VERSION };
  int32_t ok = 0;
  if (png_image_begin_read_from_memory(&image, src, len) && image.width == width
      && image.height == height) {
    image.format = PNG_FORMAT_BGRA;
    ok = png_image_finish_read(&image, NULL, dst, 0, NULL);
  }
  png_image_free(&image);
  return ok;
}
