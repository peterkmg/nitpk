// One renderer device and one composition tranche, shared by default and surface feedback.
namespace wayland;

import src.platform.os;
import src.proto.dmabuf;

fn bind_dma(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call, req: wl::RegistryBind) {
  guard state.dma_device != 0 else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "DMA-BUF unavailable");
    return;
  }
  let id = req.id;
  let version = req.version;
  guard srv.validate_global_bind(tx, call, req, dma::DMABUF_V1_INTERFACE, dma::DMABUF_V1_VERSION);
  guard srv.bind_object(tx, call.client_slot, id, server::Object.Dmabuf, version);

  if version < 4 {
    dma::send_dmabuf_v1_format(srv.out_buf, id, DRM_ARGB8888);
    if version == 3 { dma::send_dmabuf_v1_modifier(srv.out_buf, id, DRM_ARGB8888, 0, 0); }
    srv.queue_events(tx, call.client_slot);
  }
}

fn send_dma_table(srv: server::Server&, id: u32) -> bool {
  let fd = platform::create_memfd_sealable("nitpk-formats\0");
  guard fd >= 0 else { return false; }

  var table: u8[>..] = [];
  binary::write_u32le(table, DRM_ARGB8888);
  table.resize(16, 0);
  let seals = platform::SEAL_SHRINK | platform::SEAL_GROW | platform::SEAL_WRITE;
  if !platform::write_fd(fd, table) || !platform::add_seals(fd, seals) {
    platform::close_fd(fd);
    return false;
  }

  return dma::send_dmabuf_feedback_v1_format_table(srv.out_buf, srv.out_fds, id, fd, 16);
}

fn create_dma_feedback(srv: server::Server&, tx: slice_pool<u8>&, state: State&, call: Call, id: u32) {
  guard srv.bind_object(tx, call.client_slot, id, server::Object.DmaFeedback, call.version);
  guard srv.send_dma_table(id) else {
    post_error(srv, tx, call, wl::DISPLAY_ERROR_NO_MEMORY, "cannot send format table");
    return;
  }

  var device = default<u8[8]>();
  for i in 8 { device[i] = (state.dma_device >> (i * 8)) as! u8; }
  dma::send_dmabuf_feedback_v1_main_device(srv.out_buf, id, device);
  dma::send_dmabuf_feedback_v1_tranche_target_device(srv.out_buf, id, device);
  dma::send_dmabuf_feedback_v1_tranche_flags(srv.out_buf, id, 0);
  dma::send_dmabuf_feedback_v1_tranche_formats(srv.out_buf, id, [0, 0]);
  dma::send_dmabuf_feedback_v1_tranche_done(srv.out_buf, id);
  dma::send_dmabuf_feedback_v1_done(srv.out_buf, id);
  srv.queue_events(tx, call.client_slot);
}

fn dispatch_dmabuf(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  reader: binary::Reader&,
) -> DispatchResult {
  match call.opcode {
    dma::DMABUF_V1_REQ_DESTROY => {
      guard dma::decode_dmabuf_v1_destroy(reader) else { return DispatchResult.BadArgs; }
      srv.destroy_object(tx, call.client_slot, call.obj_id, true);
    },
    dma::DMABUF_V1_REQ_CREATE_PARAMS => {
      let req, ok = dma::decode_dmabuf_v1_create_params(reader);
      guard ok else { return DispatchResult.BadArgs; }
      let handle = state.dma_params.next_handle();
      let obj = server::Object.DmaParams { slot: handle.slot, gen: handle.gen };
      if srv.bind_object(tx, call.client_slot, req.params_id, obj, call.version) {
        state.dma_params.commit_slot(DmaParams {
          active: true,
          gen: handle.gen,
          client_slot: call.client_slot,
          object_id: req.params_id,
          ..
        });
      }
    },
    dma::DMABUF_V1_REQ_GET_DEFAULT_FEEDBACK => {
      let req, ok = dma::decode_dmabuf_v1_get_default_feedback(reader);
      guard ok else { return DispatchResult.BadArgs; }
      srv.create_dma_feedback(tx, state, call, req.id);
    },
    dma::DMABUF_V1_REQ_GET_SURFACE_FEEDBACK => {
      let req, ok = dma::decode_dmabuf_v1_get_surface_feedback(reader);
      guard ok else { return DispatchResult.BadArgs; }
      let _, live = srv.resolve_object(state, call.client_slot, req.surface, ObjectKind.Surface);
      guard live else {
        post_error(srv, tx, call, wl::DISPLAY_ERROR_INVALID_OBJECT, "unknown feedback surface");
        return DispatchResult.Ok;
      }
      srv.create_dma_feedback(tx, state, call, req.id);
    },
    _ => { return DispatchResult.BadOpcode; },
  }
  return DispatchResult.Ok;
}
