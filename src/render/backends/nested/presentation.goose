// Blocking presenter. The display owner keeps both proxies live through thread_wait.
namespace nested;

import binary;

import .swapchain;
import native.linux;
import src.render.renderer;

struct PresentationResult {
  success: bool,
}

thread_fn presentation_worker(display: u64, surface: u64, control: i32) {
  let ok = run_presenter(display, surface, control);
  let _ = linux::shut_write(control);
  qput(PresentationResult {
    success: ok
  });
}

fn run_presenter(display: u64, surface: u64, control: i32) -> bool {
  var device = render::Device {};
  guard render::open_render_device(device, true, display, surface) else { return false; }
  defer {
    render::close_device(device);
    log::debug("nested", "destroyed device and surface");
  }
  var presenter = Presenter {};
  guard open_presenter(device, presenter) else { return false; }
  defer close_presenter(device, presenter);
  let epfd = linux::epoll_create();
  guard epfd >= 0 else { return false; }
  defer linux::close_fd(epfd);
  guard linux::epoll_ctl(epfd, linux::EPOLL_CTL_ADD, control, linux::EPOLLIN, 1) else { return false; }

  // the renderer borrows the device until it closes the endpoint, even after a failure
  guard qput(device) else { return false; }
  defer {
    let _ = linux::shut_write(control);
    var drain: u8[1] = [0];
    while linux::socket_read(control, drain) > 0 {}
  }
  return present_window(control, epfd, device, presenter);
}

fn present_window(control: i32, epfd: i32, device: const render::Device&, out: Presenter&) -> bool {
  var recreate = true;
  var packet: u8[10] = [0; 10];
  loop {
    let size = linux::socket_read(control, packet);
    if size <= 0 { return true; }
    guard size == 9 && packet[0] == 1 else { return false; }
    let width = binary::u32le(packet, 1);
    let height = binary::u32le(packet, 5);
    guard retire_presentation(device, out) else { return false; }
    var index: u32 = 0;
    var suboptimal = false;
    loop {
      if recreate || width != out.width || height != out.height {
        guard replace_swapchain(device, out, width, height) else { return false; }
        recreate = false;
      }
      let result = acquire_swapchain_image(device.handle, out, log::frame_trace_enabled(), index, suboptimal);
      if result == FrameResult.Queued { break; }
      if result == FrameResult.Failed { return false; }
      recreate = result == FrameResult.Recreate;
      var events: linux::PollEvent[1] = [linux::PollEvent {
        tag: 0,
        events: 0
      }];
      let count = linux::epoll_wait(epfd, events, RETRY_MS);
      if count != 0 { return count > 0; }
    }
    guard index < out.targets.len && qput(Lease {
      target: out.targets[index as i64], generation: out.out_gen, format: out.format,
      index: index, count: out.targets.len, signal: out.ready, trace: out.trace,
    }) else { return false; }
    out.trace = render::AcquisitionTrace {};
    guard linux::socket_write(control, [1 as u8]) && linux::socket_read(control, packet) == 1 else { return true; }
    guard packet[0] == 2 else { return false; }
    match present(device, out, index, suboptimal) {
      Queued => {},
      Recreate => {
        recreate = true;
        guard linux::socket_write(control, [3 as u8]) else { return true; }
      },
      _ => { return false; },
    }
  }
}
