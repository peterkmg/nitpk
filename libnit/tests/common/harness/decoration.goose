// Helpers for negotiating a decoration independently of the shell.
namespace harness;

import .harness;
import src.proto.decoration;
import src.wayland.dispatch;
import tests.common.proto.decoration_client;
import tests.common.proto.wayland_client;

fn decorate(s: Session&, role: u32, version: u32) -> u32 {
  let manager = s.alloc_id();
  let decoration = s.alloc_id();
  s.track(decoration, TrackKind.Decoration);
  let iface = decor::DECORATION_MANAGER_V1_INTERFACE;
  wl_req::req_registry_bind(s.req, s.registry, wayland::GLOBAL_DECORATION, iface, version, manager);
  decor_req::req_decoration_manager_v1_get_toplevel_decoration(s.req, manager, decoration, role);
  decor_req::req_decoration_manager_v1_destroy(s.req, manager);
  return decoration;
}
