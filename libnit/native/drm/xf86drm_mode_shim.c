#include <drm_fourcc.h>
#include <errno.h>
#include <poll.h>
#include <stdint.h>
#include <string.h>
#include <sys/mman.h>
#include <unistd.h>
#include <xf86drm.h>
#include <xf86drmMode.h>

static void store(void* out, uint32_t v)
{
  memcpy(out, &v, sizeof(v));
}

int32_t shim_drm_cap(int fd, uint64_t cap)
{
  uint64_t value = 0;
  if (drmGetCap(fd, cap, &value)) return -1;
  return (int32_t)value;
}

uint32_t shim_drm_resource(uintptr_t handle, uint32_t type, uint32_t index)
{
  drmModeRes* res = (drmModeRes*)handle;
  if (type == DRM_MODE_OBJECT_CONNECTOR && index < (uint32_t)res->count_connectors)
    return res->connectors[index];
  if (type == DRM_MODE_OBJECT_CRTC && index < (uint32_t)res->count_crtcs) return res->crtcs[index];
  return 0;
}

int32_t shim_drm_connector(uintptr_t handle, void* encoder, void* count)
{
  drmModeConnector* c = (drmModeConnector*)handle;
  store(encoder, c->encoder_id);
  store(count, c->count_modes);
  return c->connection;
}

uint32_t shim_drm_encoder(uintptr_t handle, uint32_t index)
{
  drmModeConnector* c = (drmModeConnector*)handle;
  return index < (uint32_t)c->count_encoders ? c->encoders[index] : 0;
}

uint32_t shim_drm_crtcs(int fd, uint32_t id, void* current)
{
  drmModeEncoder* enc = drmModeGetEncoder(fd, id);
  if (!enc) return 0;
  uint32_t mask = enc->possible_crtcs;
  store(current, enc->crtc_id);
  drmModeFreeEncoder(enc);
  return mask;
}

uint32_t shim_drm_mode(uintptr_t handle, uint32_t index, void* timing)
{
  drmModeConnector* c = (drmModeConnector*)handle;
  if (index >= (uint32_t)c->count_modes) return 0;
  drmModeModeInfo* m = &c->modes[index];
  const uint32_t values[] = { m->hdisplay, m->vdisplay, m->clock, m->htotal, m->vtotal };
  memcpy(timing, values, sizeof(values));
  return m->type;
}

int32_t shim_drm_blob(int fd, uintptr_t handle, uint32_t index, void* out)
{
  drmModeConnector* c = (drmModeConnector*)handle;
  if (index >= (uint32_t)c->count_modes) return -EINVAL;
  uint32_t blob = 0;
  int r = drmModeCreatePropertyBlob(fd, &c->modes[index], sizeof(drmModeModeInfo), &blob);
  store(out, blob);
  return r;
}

uint32_t shim_drm_plane(uintptr_t handle, uint32_t index)
{
  drmModePlaneRes* res = (drmModePlaneRes*)handle;
  return index < res->count_planes ? res->planes[index] : 0;
}

uint32_t shim_drm_plane_crtcs(int fd, uint32_t id, uint32_t format)
{
  drmModePlane* p = drmModeGetPlane(fd, id);
  if (!p) return 0;
  uint32_t mask = 0;
  for (unsigned i = 0; i < p->count_formats; i++)
    if (p->formats[i] == format) mask = p->possible_crtcs;
  drmModeFreePlane(p);
  return mask;
}

uint32_t shim_drm_property(int fd, uint32_t id, uint32_t type, const char* name, void* value)
{
  drmModeObjectProperties* props = drmModeObjectGetProperties(fd, id, type);
  if (!props) return 0;
  uint32_t found = 0;
  for (uint32_t i = 0; i < props->count_props; i++) {
    drmModePropertyRes* p = drmModeGetProperty(fd, props->props[i]);
    if (!p) continue;
    if (strcmp(p->name, name) == 0) {
      memcpy(value, &props->prop_values[i], sizeof(uint64_t));
      found = p->prop_id;
    }
    drmModeFreeProperty(p);
    if (found) break;
  }
  drmModeFreeObjectProperties(props);
  return found;
}

int32_t shim_drm_dumb(int fd, uint32_t w, uint32_t h, void* handle, void* pitch, void* bytes)
{
  uint32_t object = 0, stride = 0;
  uint64_t size = 0;
  int r = drmModeCreateDumbBuffer(fd, w, h, 32, 0, &object, &stride, &size);
  store(handle, object);
  store(pitch, stride);
  memcpy(bytes, &size, sizeof(size));
  return r;
}

int32_t shim_drm_fb(int fd, uint32_t w, uint32_t h, uint32_t format, const void* plane, void* out)
{
  uint32_t values[2];
  memcpy(values, plane, sizeof(values));
  uint32_t handles[4] = { values[0] }, pitches[4] = { values[1] }, offsets[4] = { 0 }, fb = 0;
  int r = drmModeAddFB2(fd, w, h, format, handles, pitches, offsets, &fb, 0);
  store(out, fb);
  return r;
}

int32_t shim_drm_fill(int fd, uint32_t object, uint64_t size, uint32_t pixel)
{
  uint64_t off = 0;
  int r = drmModeMapDumbBuffer(fd, object, &off);
  if (r) return r;
  uint32_t* p = mmap(NULL, size, PROT_WRITE, MAP_SHARED, fd, off);
  if (p == MAP_FAILED) return -errno;
  for (uint64_t i = 0; i < size / sizeof(*p); i++) p[i] = pixel;
  return munmap(p, size);
}

int32_t shim_drm_event(int fd, int timeout, void* token, void* crtc, void* sequence, void* stamp)
{
  struct pollfd watch = { .fd = fd, .events = POLLIN };
  int r = poll(&watch, 1, timeout);
  if (r <= 0) return r;
  struct drm_event_vblank ev;
  ssize_t n = read(fd, &ev, sizeof(ev));
  if (n != sizeof(ev) || ev.base.length != sizeof(ev) || ev.base.type != DRM_EVENT_FLIP_COMPLETE)
    return -EINVAL;
  memcpy(token, &ev.user_data, sizeof(ev.user_data));
  store(crtc, ev.crtc_id);
  store(sequence, ev.sequence);
  uint64_t us = (uint64_t)ev.tv_sec * 1000000 + ev.tv_usec;
  memcpy(stamp, &us, sizeof(us));
  return 1;
}

int32_t shim_drm_readable(int fd, int timeout)
{
  struct pollfd watch = { .fd = fd, .events = POLLIN };
  int r = poll(&watch, 1, timeout);
  return r == 1 && (watch.revents & POLLIN);
}
