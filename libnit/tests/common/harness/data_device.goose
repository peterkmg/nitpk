// Helpers for selection and data device manager protocol tests.
namespace harness;

fn has_deleted(s: Session&, id: u32) -> bool {
  for deleted in s.deleted_ids {
    if deleted == id { return true; }
  }
  return false;
}

fn queue_manager_bind(s: Session&, version: u32) -> u32 {
  let mgr = s.alloc_id();
  wl_req::req_registry_bind(
    s.req,
    s.registry,
    wayland::GLOBAL_DATA_DEVICE_MANAGER,
    wl::DATA_DEVICE_MANAGER_INTERFACE,
    version,
    mgr,
  );
  return mgr;
}

fn queue_seat_bind(s: Session&, version: u32) -> u32 {
  let seat = s.alloc_id();
  s.track(seat, harness::TrackKind.Seat);
  wl_req::req_registry_bind(s.req, s.registry, wayland::GLOBAL_SEAT, wl::SEAT_INTERFACE, version, seat);
  return seat;
}
