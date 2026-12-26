// One selection per logical seat. The source and receiver exchange data directly through the supplied FD.
namespace wayland;

import src.io.fd_queue;

const SERIAL_HISTORY: i64 = 16;

struct Clipboard {
  enabled: bool = false,
  source: ds::Handle = ds::Handle {},
  serials: u32[..SERIAL_HISTORY] = [],
}

// Keep a short history because a client may dispatch a press after its release has already been sent.
fn record_serial(clipboard: Clipboard&, serial: u32) {
  guard clipboard.enabled && serial != 0;

  let recent .= clipboard.serials;
  if recent.len == SERIAL_HISTORY {
    for i in 1..SERIAL_HISTORY { recent[i - 1] = recent[i]; }
    let _ = recent.pop();
  }

  recent.push(serial);
}

// A selection consumes its serial and all earlier grants in this focus interval.
fn consume_serial(clipboard: Clipboard&, serial: u32) -> bool {
  let recent .= clipboard.serials;
  for value, i in recent {
    if serial != value { continue; }

    let remaining = recent.len - i - 1;
    for j in remaining { recent[j] = recent[i + 1 + j]; }
    recent.resize(remaining, 0);
    return true;
  }
  return false;
}

fn has_format(source: const DataSource&, mime: const u8[:]) -> bool {
  var start: i64 = 0;
  for byte, i in source.formats {
    if byte == 0 {
      if source.formats[start..i] == mime { return true; }
      start = i + 1;
    }
  }
  return false;
}

// Only the most recent offer of a live device grants access. Older objects remain destroyable.
fn offer_selection(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  handle: ds::Handle,
  device: DataDevice&,
) {
  let slot = device.client_slot;
  let source = state.data_sources.live_slot(state.seat.clipboard.source);
  device.offer = 0;

  if source {
    let obj = server::Object.DataOffer { slot: handle.slot, gen: handle.gen };
    let id = srv.bind_server_object(tx, slot, obj, device.version);
    guard id != 0;

    device.offer = id;
    wl::send_data_device_data_offer(srv.out_buf, device.object_id, id);
    var start: i64 = 0;
    for byte, i in source.formats {
      if byte == 0 {
        wl::send_data_offer_offer(srv.out_buf, id, source.formats[start..i]);
        start = i + 1;
      }
    }
  }

  wl::send_data_device_selection(srv.out_buf, device.object_id, device.offer);
  srv.queue_events(tx, slot);
}

// Snapshot the object count because every live binding can create a server-owned object.
fn publish_selection(srv: server::Server&, tx: slice_pool<u8>&, state: State&) {
  guard state.seat.clipboard.enabled && state.data_devices.live > 0;
  let focus = state.seat.keyboard;
  let slot = focus.client.slot;
  guard focus.owned_by(srv, slot) && !srv.clients[slot].closing;

  let count = srv.clients[slot].owned_ids.len;
  for i in count {
    let entry = srv.lookup_object(slot, srv.clients[slot].owned_ids[i]);
    guard entry else { continue; }

    match entry.obj {
      DataDevice obj => {
        let handle = ds::Handle { slot: obj.slot, gen: obj.gen };
        let device = state.data_devices.live_slot(handle);
        if device { srv.offer_selection(tx, state, handle, device); }
        if srv.clients[slot].closing { return; }
      },
      _ => {},
    }
  }
}

fn handle_data_device_set_selection(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: wl::DataDeviceSetSelection,
) {
  guard state.data_devices.is_live(call.handle);
  let slot = call.client_slot;
  let clipboard .= state.seat.clipboard;

  var next = ds::Handle {};
  if req.source != 0 {
    next = srv.resolve_unused_source(tx, state, call, req.source);
    guard next.is_set() else { return; }
  }

  let source = state.data_sources.live_slot(next);
  if !clipboard.enabled || !state.seat.keyboard.owned_by(srv, slot) || !clipboard.consume_serial(req.serial) {
    if source { srv.consume_and_cancel_source(tx, slot, source); }
    return;
  }

  let old = state.data_sources.live_slot(clipboard.source);
  if old { srv.consume_and_cancel_source(tx, old.client_slot, old); }

  clipboard.source = next;
  if source { source.used = true; }
  srv.publish_selection(tx, state);
}

fn drop_data_source(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  handle: ds::Handle,
  disconnecting: bool,
) {
  let source = state.data_sources.live_slot(handle);
  guard source;
  let owner = source.client_slot;
  state.data_sources.release_slot(handle);
  guard state.seat.clipboard.source.same_handle(handle);

  state.seat.clipboard.source = ds::Handle {};
  if !disconnecting || state.seat.keyboard.client.slot != owner {
    srv.publish_selection(tx, state);
  }
}

// The encoder takes ownership of the FD even on failure. Rejected transfers close it here.
fn receive_selection(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  req: wl::DataOfferReceive,
) {
  let device = state.data_devices.live_slot(call.handle);
  let src = state.data_sources.live_slot(state.seat.clipboard.source);
  guard device
    && device.offer == call.obj_id
    && state.seat.keyboard.owned_by(srv, call.client_slot)
    && src
    && src.has_format(req.mime_type) else {
      io::close_fds([req.fd]);
      return;
  }

  if wl::send_data_source_send(srv.out_buf, srv.out_fds, src.object_id, req.mime_type, req.fd) {
    srv.queue_events(tx, src.client_slot);
  }
}

fn dispatch_data_offer(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    wl::DATA_OFFER_REQ_ACCEPT => {
      let _, ok = wl::decode_data_offer_accept(reader);
      guard ok else { return DispatchResult.BadArgs; }
    },
    wl::DATA_OFFER_REQ_RECEIVE => {
      let req, status = wl::decode_data_offer_receive(reader, srv.clients[call.client_slot].recv_fds);
      match status {
        NeedFds => { return DispatchResult.NeedFds; },
        BadPayload => { return DispatchResult.BadArgs; },
        Ok => { srv.receive_selection(tx, state, call, req); },
      }
    },
    wl::DATA_OFFER_REQ_DESTROY => {
      guard wl::decode_data_offer_destroy(reader) else { return DispatchResult.BadArgs; }
      let device = state.data_devices.live_slot(call.handle);
      if device && device.offer == call.obj_id { device.offer = 0; }

      srv.destroy_object(tx, call.client_slot, call.obj_id, false);
    },
    _ => { return DispatchResult.BadOpcode; },
  }
  return DispatchResult.Ok;
}
