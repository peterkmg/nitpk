// The server rejects malformed planes before passing any descriptor to Vulkan.
namespace dma_protocol_test;

import slice_pool;

import goosetest;
import src.platform.os;
import src.proto.dmabuf;
import src.server.lifecycle;
import src.wayland.dispatch;
import src.wayland.state;
import tests.common.harness.harness;
import tests.common.proto.dmabuf_client;
import tests.common.proto.wayland_client;

fn add_plane(t: goosetest::Test&, srv: server::Server&, s: harness::Session&, params: u32, index: u32, modifier: u32) {
  let fd = platform::create_memfd_sealable("invalid-plane\0");
  let fds .= srv.clients[s.slot].recv_fds;
  t.assert_true(dma_req::req_buffer_params_v1_add(s.req, fds, params, fd, index, 0, 2560, 0, modifier));
}

fn test_rejected_planes(t: goosetest::Test&) {
  var srv = server::Server {};
  var state = wayland::State {};
  var rx = slice_pool<u8> {};
  var tx = slice_pool<u8> {};
  srv.allow_client_fds = true;
  state.dma_device = 1;

  for i in 7 {
    var s = harness::Session {};
    harness::open_session(t, srv, rx, tx, state, s);
    let manager = s.alloc_id();
    let params = s.alloc_id();
    wl_req::req_registry_bind(s.req, s.registry, wayland::GLOBAL_DMABUF, dma::DMABUF_V1_INTERFACE, 4, manager);
    dma_req::req_dmabuf_v1_create_params(s.req, manager, params);

    var error = dma::BUFFER_PARAMS_V1_ERROR_INVALID_WL_BUFFER;
    if i != 0 { add_plane(t, srv, s, params, if i == 1 { 1 } else { 0 }, if i == 3 { 1 } else { 0 }); }
    match i {
      0 => { error = dma::BUFFER_PARAMS_V1_ERROR_INCOMPLETE; },
      1 => { error = dma::BUFFER_PARAMS_V1_ERROR_PLANE_IDX; },
      2 => {
        add_plane(t, srv, s, params, 0, 0);
        error = dma::BUFFER_PARAMS_V1_ERROR_PLANE_SET;
      },
      3 => { error = dma::BUFFER_PARAMS_V1_ERROR_INVALID_FORMAT; },
      4 => { error = dma::BUFFER_PARAMS_V1_ERROR_INVALID_DIMENSIONS; },
      5 => { error = dma::BUFFER_PARAMS_V1_ERROR_OUT_OF_BOUNDS; },
      _ => {},
    }
    let width: i32 = if i == 4 { 0 } else if i == 5 { 641 } else { 640 };
    let id = s.alloc_id();
    dma_req::req_buffer_params_v1_create_immed(s.req, params, id, width, 360, wayland::DRM_ARGB8888, 0);
    t.assert_true(harness::flush(srv, rx, tx, state, s));
    harness::assert_error(t, srv, s, params, error);
    harness::close_session(t, srv, rx, tx, state, s);
    t.assert_eq(0, state.dma_pending_fds);
    t.assert_eq(0, state.dma_bytes);
  }
}
