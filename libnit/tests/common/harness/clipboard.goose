// Decode server-allocated offers separately from client source objects.
namespace harness;

fn decode_clipboard_event(s: Session&, kind: TrackKind, hdr: wire::Header, reader: binary::Reader&) -> bool {
  if kind == TrackKind.DataDevice {
    let offer, ok = reader.read_u32le();
    guard ok && wire::expect_empty(reader) else { return false; }

    if hdr.opcode == wl::DATA_DEVICE_EVT_DATA_OFFER {
      guard offer > wire::MAX_CLIENT_ID else { return false; }
      s.track(offer, TrackKind.DataOffer);
      s.offers.push(offer);
      return true;
    }

    guard hdr.opcode == wl::DATA_DEVICE_EVT_SELECTION else { return false; }
    s.selection = offer;
    return true;
  }

  if kind == TrackKind.DataSource && hdr.opcode == wl::DATA_SOURCE_EVT_CANCELLED {
    s.cancelled_sources.push(hdr.object_id);
    return wire::expect_empty(reader);
  }

  let mime, ok = wire::read_string(reader);
  guard ok && mime.len > 0 && wire::expect_empty(reader) else { return false; }
  if kind == TrackKind.DataOffer {
    s.offered_formats += 1;
    return hdr.opcode == wl::DATA_OFFER_EVT_OFFER;
  }

  s.sent_formats += 1;
  return hdr.opcode == wl::DATA_SOURCE_EVT_SEND;
}
