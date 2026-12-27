// Property IDs are device-specific. Resolve them once for this output generation.
namespace kms;

import drm;

struct Properties {
  connector_crtc: u32 = 0,
  mode: u32 = 0,
  active: u32 = 0,
  framebuffer: u32 = 0,
  plane_crtc: u32 = 0,
  geometry: u32[8] = default<u32[8]>(),
}

fn key(out: const Output&, object: u32, kind: u32, name: const u8[:]) -> u32 {
  var value: u64 = 0;
  return drm::property(out.fd, object, kind, name[0], value);
}

fn properties(out: const Output&, props: Properties&) -> bool {
  props.connector_crtc = out.key(out.connector, drm::CONNECTOR, "CRTC_ID\0");
  props.mode = out.key(out.crtc, drm::CRTC, "MODE_ID\0");
  props.active = out.key(out.crtc, drm::CRTC, "ACTIVE\0");
  props.framebuffer = out.key(out.plane, drm::PLANE, "FB_ID\0");
  props.plane_crtc = out.key(out.plane, drm::PLANE, "CRTC_ID\0");
  guard props.connector_crtc != 0 && props.mode != 0 && props.active != 0 else { return false; }
  guard props.framebuffer != 0 && props.plane_crtc != 0 else { return false; }

  var i: i64 = 0;
  const for <Name> in ["SRC_X\0", "SRC_Y\0", "SRC_W\0", "SRC_H\0", "CRTC_X\0", "CRTC_Y\0", "CRTC_W\0", "CRTC_H\0"] {
    props.geometry[i] = out.key(out.plane, drm::PLANE, Name);
    guard props.geometry[i] != 0 else { return false; }
    i += 1;
  }
  return true;
}

fn set_mode(out: const Output&, p: const Properties&, req: u64, enabled: bool) -> bool {
  let crtc = if enabled { out.crtc } else { 0 };
  let mode = if enabled { out.mode } else { 0 };
  let active: u64 = if enabled { 1 } else { 0 };
  guard drm::add(req, out.connector, p.connector_crtc, crtc) >= 0
    && drm::add(req, out.crtc, p.mode, mode) >= 0
    && drm::add(req, out.crtc, p.active, active) >= 0
    && drm::add(req, out.plane, p.plane_crtc, crtc) >= 0 else { return false; }

  if !enabled { return true; }
  let w = out.timing.width as u64;
  let h = out.timing.height as u64;
  let values: u64[8] = [0, 0, w << 16, h << 16, 0, 0, w, h];
  for value, i in values {
    guard drm::add(req, out.plane, p.geometry[i], value) >= 0 else { return false; }
  }
  return true;
}

fn apply(out: const Output&, p: const Properties&, fb: u32, flags: u32, token: u64) -> i32 {
  let req = drm::request();
  guard req != 0 else { return -1; }
  defer drm::free_request(req);

  if (flags & drm::MODESET) != 0 {
    guard out.set_mode(p, req, fb != 0) else { return -1; }
  }

  guard drm::add(req, out.plane, p.framebuffer, fb) >= 0 else { return -1; }
  return drm::commit(out.fd, req, flags, token);
}

fn current_fb(out: const Output&) -> u64 {
  var value: u64 = 0;
  guard drm::property(out.fd, out.plane, drm::PLANE, "FB_ID\0"[0], value) != 0 else { return 0xFFFFFFFFFFFFFFFF; }
  return value;
}
