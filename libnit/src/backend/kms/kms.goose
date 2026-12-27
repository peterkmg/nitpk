// One atomic CRTC, one connector and its XRGB8888 primary plane.
namespace kms;

import drm from "../../../native/drm";

import .atomic;
import .flip;

struct Output {
  fd: i32 = -1,
  connector: u32 = 0,
  crtc: u32 = 0,
  plane: u32 = 0,
  mode: u32 = 0,
  timing: drm::Timing = drm::Timing {},
}

struct Buffer {
  object: u32 = 0,
  pitch: u32 = 0,
  bytes: u64 = 0,
  fb: u32 = 0,
}

fn primary_plane(fd: i32, mask: u32) -> u32 {
  let planes = drm::planes(fd);
  guard planes != 0 else { return 0; }
  defer drm::free_planes(planes);

  var index: u32 = 0;
  while true {
    let plane = drm::plane(planes, index);
    if plane == 0 { break; }
    index += 1;

    if (drm::plane_crtcs(fd, plane, drm::XRGB) & mask) == 0 { continue; }
    var kind: u64 = 0;
    let key = drm::property(fd, plane, drm::PLANE, "type\0"[0], kind);
    if key != 0 && kind == drm::PRIMARY { return plane; }
  }
  return 0;
}

fn route(out: Output&, res: u64, encoder: u32) -> bool {
  var current: u32 = 0;
  let possible = drm::crtcs(out.fd, encoder, current);
  for i in 32 {
    let mask: u32 = 1 << i;
    if (possible & mask) == 0 { continue; }
    let id = drm::resource(res, drm::CRTC, i as u32);
    if id == 0 || (current != 0 && id != current) { continue; }
    var active: u64 = 0;
    if current == 0 {
      // never displace another output when routing an inactive connector
      let prop = drm::property(out.fd, id, drm::CRTC, "ACTIVE\0"[0], active);
      if prop == 0 || active != 0 { continue; }
    }

    let plane = primary_plane(out.fd, mask);
    if plane == 0 { continue; }
    out.crtc = id;
    out.plane = plane;
    return true;
  }
  return false;
}

fn select_connector(out: Output&, res: u64, id: u32) -> bool {
  let conn = drm::connector(out.fd, id);
  guard conn != 0 else { return false; }
  defer drm::free_connector(conn);

  var encoder: u32 = 0;
  var count: u32 = 0;
  guard drm::connection(conn, encoder, count) == drm::CONNECTED && count > 0 else { return false; }
  if encoder != 0 {
    guard out.route(res, encoder) else { return false; }
  } else {
    var index: u32 = 0;
    while true {
      let next = drm::encoder(conn, index);
      guard next != 0 else { return false; }
      if out.route(res, next) { break; }
      index += 1;
    }
  }

  var selected: u32 = 0;
  for i in count as i64 {
    let flags = drm::mode(conn, i as u32, out.timing);
    if (flags & drm::PREFERRED) != 0 {
      selected = i as u32;
      break;
    }
  }
  let _ = drm::mode(conn, selected, out.timing);
  guard out.timing.width > 0 && out.timing.height > 0 else { return false; }
  out.connector = id;
  return drm::blob(out.fd, conn, selected, out.mode) == 0;
}

fn open_output(out: Output&, fd: i32, connector: u32) -> bool {
  guard drm::is_master(fd) == 1 && drm::cap(fd, drm::DUMB_BUFFER) == 1 else { return false; }
  guard drm::set_client_cap(fd, drm::ATOMIC, 1) == 0 else { return false; }
  let res = drm::resources(fd);
  guard res != 0 else { return false; }
  defer drm::free_resources(res);

  out.fd = fd;
  return out.select_connector(res, connector);
}

fn close_buffer(out: const Output&, buf: Buffer&) -> bool {
  let removed = buf.fb == 0 || drm::remove_fb(out.fd, buf.fb) == 0;
  let freed = buf.object == 0 || drm::destroy_dumb(out.fd, buf.object) == 0;
  buf = Buffer {};
  return removed && freed;
}

fn open_buffer(out: const Output&, buf: Buffer&, color: u32) -> bool {
  let fd = out.fd;
  guard drm::dumb(fd, out.timing.width, out.timing.height, buf.object, buf.pitch, buf.bytes) == 0 else { return false; }
  var ok = false;
  defer if !ok { out.close_buffer(buf); }

  guard buf.pitch >= out.timing.width * 4 && buf.bytes >= (buf.pitch as u64) * out.timing.height else { return false; }
  guard drm::fill(fd, buf.object, buf.bytes, color) == 0 else { return false; }
  let plane = drm::Plane { object: buf.object, pitch: buf.pitch };
  ok = drm::add_fb(fd, out.timing.width, out.timing.height, drm::XRGB, plane, buf.fb) == 0;
  return ok;
}
