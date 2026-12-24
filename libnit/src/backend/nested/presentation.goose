// Blocking presenter. The display owner keeps both proxies live through thread_wait.
namespace nested;

import binary;

import .swapchain;
import src.platform.os;
import src.render.renderer;

// Seqpacket control opcodes and sizes exchanged between the main thread and presentation worker.
const CTRL_REQUEST_TARGET: u8 = 1;
const CTRL_TARGET_READY: u8 = 1;
const CTRL_PRESENT_SUBMIT: u8 = 2;
const CTRL_REDRAW_NEEDED: u8 = 3;
const CTRL_REQUEST_BYTES: i64 = 9;
const CTRL_EXTENT_BYTES: i64 = 12;

struct PresentationResult {
  success: bool,
}

// Explicit shutdown confirmation published by `Output.stop()` before closing the control socket.
struct DeviceRetirement {
  retired: bool = false,
}

// Outcome of retiring/acquiring the next swapchain image for a requested extent.
enum AcquireStatus {
  Ready {
    index: u32,
    suboptimal: bool,
  },
  Closed,
  Failed,
}

// Outcome of publishing a `Lease` to the owner thread and waiting for its submit confirmation.
enum HandoffStatus {
  Submit,
  Closed,
  Failed,
}

thread_fn presentation_worker(display: u64, surface: u64, control: i32, calibrate: bool) {
  let ok = run_presenter(display, surface, control, calibrate);
  let _ = platform::shutdown_write(control);

  qput(PresentationResult { success: ok });
}

// Drains the control socket and checks explicit retirement confirmation published before close.
fn await_device_retirement(control: i32) -> bool {
  let _ = platform::shutdown_write(control);
  var drain = default<u8[1]>();
  while platform::socket_read(control, drain) > 0 {}
  let status, ok = qpoll<DeviceRetirement>();
  return ok && status.retired;
}

fn run_presenter(display: u64, surface: u64, control: i32, calibrate: bool) -> bool {
  var device = render::Device {};
  guard device.open_render_device(true, display, surface, calibrate) else { return false; }

  var device_lent = false;
  var device_retired = false;
  defer {
    if !device_lent || device_retired {
      device.close_device();
      log::debug("nested", "destroyed device and surface");
    } else {
      log::error("nested", "preserving Vulkan device after unconfirmed renderer retirement");
    }
  }

  var presenter = Presenter {};
  guard device.open_presenter(presenter) else { return false; }
  defer if !device_lent || device_retired { device.close_presenter(presenter); }

  let epfd = platform::poll_create();
  guard epfd >= 0 else { return false; }
  defer platform::close_fd(epfd);

  guard platform::poll_add(epfd, control, platform::POLL_IN, 1) else { return false; }

  // the renderer borrows the device until stop() publishes explicit retirement confirmation
  guard qput(device) else { return false; }
  device_lent = true;

  let ok = present_window(control, epfd, device, presenter);
  device_retired = await_device_retirement(control);

  return ok && device_retired;
}

// Acquires a writable swapchain image for `width`x`height`, recreating the swapchain on resize
// or suboptimal/out-of-date states and aborting cleanly if the control socket closes mid-retry.
fn acquire_next_image(
  epfd: i32,
  device: const render::Device&,
  out: Presenter&,
  width: u32,
  height: u32,
  recreate: bool&,
) -> AcquireStatus {
  var index: u32 = 0;
  var suboptimal = false;
  var events = default<platform::PollEvent[1]>();

  loop {
    if recreate || width != out.width || height != out.height {
      guard device.replace_swapchain(out, width, height) else { return AcquireStatus.Failed; }
      recreate = false;
    }

    let result = acquire_swapchain_image(device.handle, out, log::frame_trace_enabled(), index, suboptimal);
    if result == FrameResult.Queued {
      return AcquireStatus.Ready {
        index: index,
        suboptimal: suboptimal,
      };
    }
    if result == FrameResult.Failed { return AcquireStatus.Failed; }

    recreate = result == FrameResult.Recreate;
    let count = platform::poll_wait(epfd, events, RETRY_MS);
    if count != 0 {
      return if count > 0 { AcquireStatus.Closed } else { AcquireStatus.Failed };
    }
  }
}

// Hands the acquired image lease to the owner thread and waits for its submit acknowledgement.
fn handoff_lease(control: i32, out: Presenter&, index: u32) -> HandoffStatus {
  guard index < out.targets.len else { return HandoffStatus.Failed; }

  let lease = Lease {
    target: out.targets[index as i64],
    generation: out.out_gen,
    format: out.format,
    index: index,
    count: out.targets.len,
    signal: out.ready,
    trace: out.trace,
  };
  guard qput(lease) else { return HandoffStatus.Failed; }
  out.trace = render::AcquisitionTrace {};

  guard platform::socket_write(control, [CTRL_TARGET_READY]) else { return HandoffStatus.Closed; }

  var ack = default<u8[2]>();
  let size = platform::socket_read(control, ack);
  if size <= 0 { return HandoffStatus.Closed; }
  guard size == 1 && ack[0] == CTRL_PRESENT_SUBMIT else { return HandoffStatus.Failed; }

  return HandoffStatus.Submit;
}

// Drives the request -> acquire -> lease-handoff -> present loop until shutdown or fatal error.
fn present_window(control: i32, epfd: i32, device: const render::Device&, out: Presenter&) -> bool {
  var recreate = true;
  var packet = default<u8[CTRL_REQUEST_BYTES + 1]>();

  loop {
    let size = platform::socket_read(control, packet);
    if size <= 0 { return true; }
    guard size == CTRL_REQUEST_BYTES && packet[0] == CTRL_REQUEST_TARGET else { return false; }

    let width = binary::u32le(packet, 1);
    let height = binary::u32le(packet, 5);
    guard device.retire_presentation(out) else { return false; }

    let acquired = acquire_next_image(epfd, device, out, width, height, recreate);
    var index: u32 = 0;
    var suboptimal = false;

    match acquired {
      Ready r => {
        index = r.index;
        suboptimal = r.suboptimal;
      },
      Closed => { return true; },
      Failed => { return false; },
    }

    match handoff_lease(control, out, index) {
      Submit => {},
      Closed => { return true; },
      Failed => { return false; },
    }

    match device.present(out, index, suboptimal) {
      Queued => {},
      Recreate => {
        recreate = true;
        guard platform::socket_write(control, [CTRL_REDRAW_NEEDED]) else { return true; }
      },
      _ => { return false; },
    }
  }
}
