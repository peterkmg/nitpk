// Shared Vulkan offscreen readback, layer composition, and event-loop helpers for tests/vulkan/.
namespace vk_harness;

import slice_pool;

import goosetest;
import native.linux;
import native.vulkan;
import src.core.dispatch;
import src.core.state;
import src.geom.geom;
import src.log.log;
import src.render.texture;
import src.runtime.event_loop;
import src.runtime.scheduler;
import src.wire.server;
import tests.common.submissions;

namespace vk = vulkan;

// Existing preserves an already submitted color pass for test-only readback.
enum Control {
  Pattern,
  White,
  Existing,
}

// The two staging buffers retire before the second pass.
struct Layers {
  quads: render::Quad[..6] = [],
  pipeline: render::QuadPipeline = render::QuadPipeline {},
  back: render::Texture = render::Texture {},
  front: render::Texture = render::Texture {},
  back_upload: vk_fixture::Upload = vk_fixture::Upload {},
  front_upload: vk_fixture::Upload = vk_fixture::Upload {},
}

// Test-only holder pairing the runtime loop with concrete offscreen state outside runtime.
struct OffscreenLoop {
  rt: runtime::Loop&? = null,
  device: render::Device&? = null,
  out: vk_fixture::Offscreen = vk_fixture::Offscreen {},
  surface: core::Handle = core::Handle {},
}

// Scales the asymmetric 7 by 5 readback pattern to a full attachment.
//
// **Parameters**
//
// - `cmd` — Recording command buffer.
// - `target` — Acquired or offscreen color attachment.
fn draw_pattern(cmd: vk::CommandBuffer, target: const render::Target&) {
  let black: f32[4] = [0.0, 0.0, 0.0, 1.0];
  let red: f32[4] = [1.0, 0.0, 0.0, 0.0];
  let green: f32[4] = [0.0, 1.0, 0.0, 1.0];
  let blue: f32[4] = [0.0, 0.0, 1.0, 1.0];
  let w = target.width / 7;
  let h = target.height / 5;

  render::begin_redraw(cmd, target, black);

  if w != 0 && h != 0 {
    vk::clear_color_rect(cmd, 0, 0, 3 * w, 2 * h, red);
    vk::clear_color_rect(cmd, (4 * w) as i32, h as i32, 2 * w, 2 * h, green);
    vk::clear_color_rect(cmd, w as i32, (3 * h) as i32, 4 * w, h, blue);
  }

  vk::end_rendering(cmd);
}

// Records a control frame or leaves the completed target untouched.
//
// **Parameters**
//
// - `cmd` — Recording command buffer.
// - `target` — Active test attachment.
// - `control` — Selects a pattern, a white clear or an existing pass.
//
// **Returns**
//
// Zero textured scene coverage.
fn record_frame(cmd: vk::CommandBuffer, target: const render::Target&, control: Control) -> render::Coverage {
  if control == Control.Pattern {
    draw_pattern(cmd, target);
  } else if control == Control.White {
    let white: f32[4] = [1.0, 1.0, 1.0, 1.0];
    render::begin_redraw(cmd, target, white);
    vk::end_rendering(cmd);
  }

  return render::Coverage {};
}

// Uploads both textures on first use and records the ordered scene.
//
// **Parameters**
//
// - `cmd` — Recording command buffer.
// - `target` — Destination RGBA attachment.
// - `layers` — Prepared or previously uploaded textures.
//
// **Returns**
//
// Clear and draw coverage of the recorded scene.
fn record_frame(cmd: vk::CommandBuffer, target: const render::Target&, layers: const Layers&) -> render::Coverage {
  if layers.back_upload.buffer != 0 {
    vk_fixture::record_upload(cmd, layers.back, layers.back_upload);
    vk_fixture::record_upload(cmd, layers.front, layers.front_upload);
  }

  let blue: f32[4] = [0.0, 0.0, 1.0, 1.0];
  return render::composite(cmd, layers.pipeline, target, blue, layers.quads);
}

// Synchronous readback belongs to the test. The renderer only records the color pass.
//
// **Parameters**
//
// - `t` — Test assertions.
// - `device` — Open device and submission queue.
// - `target` — Attachment to render and copy.
// - `scene` — Input to the pass recorder.
// - `pixels` — Tightly packed RGBA readback.
// - `Scene` — Type of the pass input.
//
// **Returns**
//
// Pixel coverage reported by the recorded scene, or zero for control frames.
fn draw_and_read<Scene>(
  t: goosetest::Test&,
  device: const render::Device&,
  target: const render::Target&,
  scene: const Scene&,
  pixels: u8[:],
) -> render::Coverage {
  let handle = device.handle;
  t.assert_eq(target.width * target.height * 4, pixels.len as u32);

  var buffer: vk::Buffer = 0;
  var memory: vk::Memory = 0;
  t.assert_eq(vk::SUCCESS, vk::create_buffer(handle, pixels.len as u64, vk::BUFFER_TRANSFER_DST, buffer));

  defer {
    vk::destroy_buffer(handle, buffer);
    vk::free_memory(handle, memory);
  }

  var size: u64 = 0;
  var bits: u32 = 0;

  vk::buffer_requirements(handle, buffer, size, bits);

  let index = render::find_memory_type(device, bits, vk::MEMORY_HOST_VISIBLE);
  t.assert_true(index >= 0);
  t.assert_eq(vk::SUCCESS, vk::allocate_memory(handle, size, index as u32, memory));
  t.assert_eq(vk::SUCCESS, vk::bind_buffer_memory(handle, buffer, memory));

  var pool: vk::CommandPool = 0;
  t.assert_eq(vk::SUCCESS, vk::create_command_pool(handle, device.family, pool));
  defer vk::destroy_command_pool(handle, pool);

  var cmd: vk::CommandBuffer = 0;
  t.assert_eq(vk::SUCCESS, vk::allocate_command_buffer(handle, pool, cmd));
  t.assert_eq(vk::SUCCESS, vk::begin_commands(cmd));

  let coverage = record_frame(cmd, target, scene);

  let src = vk::LAYOUT_TRANSFER_SRC;
  vk::image_barrier(cmd, target.image, vk::LAYOUT_COLOR_ATTACHMENT, src, vk::COLOR_WRITE, vk::COPY_READ);
  vk::copy_image_to_buffer(cmd, target.image, src, buffer, target.width, target.height);
  // leave the image in the same layout as a normal completed color pass
  vk::image_barrier(cmd, target.image, src, vk::LAYOUT_COLOR_ATTACHMENT, vk::COPY_READ, vk::COLOR_BLEND);
  vk::buffer_barrier(cmd, buffer, vk::COPY_WRITE, vk::HOST_READ);

  t.assert_eq(vk::SUCCESS, vk::end_commands(cmd));

  var fence: vk::Fence = 0;
  t.assert_eq(vk::SUCCESS, vk::create_fence(handle, fence));

  defer vk::destroy_fence(handle, fence);

  t.assert_eq(vk::SUCCESS, vk::submit(device.queue, cmd, fence, 0));
  t.assert_eq(vk::SUCCESS, vk::wait_fence(handle, fence, vk::WAIT_FOREVER));

  var mapped: u64 = 0;
  t.assert_eq(vk::SUCCESS, vk::map_memory(handle, memory, mapped));

  defer vk::unmap_memory(handle, memory);

  if (device.memory_flags[index] & vk::MEMORY_HOST_COHERENT) == 0 {
    t.assert_eq(vk::SUCCESS, vk::invalidate_memory(handle, memory));
  }

  vk::copy_mapped_bytes(mapped, pixels[0], pixels.len as u64);
  return coverage;
}

// Executes one real poll and dispatch turn, including offscreen submission and retirement.
//
// **Parameters**
//
// - `t` — Test assertions.
// - `srv` — Server with live epoll descriptor.
// - `rx` — Receive storage.
// - `tx` — Transmit storage.
// - `state` — Protocol state.
// - `loop_state` — Runtime scheduler and offscreen state owned by the test.
fn step_offscreen(
  t: goosetest::Test&,
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  loop_state: OffscreenLoop&,
) {
  let rt = loop_state.rt;
  let device = loop_state.device;
  guard rt else {
    t.assert_true(false);
    return;
  }
  guard device else {
    t.assert_true(false);
    return;
  }

  var events: linux::PollEvent[8] = [linux::PollEvent {
    tag: 0,
    events: 0
  }; 8];
  let ok = runtime::step_with_output(srv, rx, tx, state, rt, events, core::drain_requests) {
    s,
    st,
    loop_rt => vk_fixture::service_offscreen(
      device,
      st,
      loop_state.out,
      loop_state.surface,
      wire::now_ns(s),
      loop_rt.recheck_ns,
      vk::submit,
    )
  };
  t.assert_true(ok);
}

// Executes one poll and dispatch turn whose offscreen queue submission fails.
//
// **Parameters**
//
// - `srv` — Server with live epoll descriptor.
// - `rx` — Receive storage.
// - `tx` — Transmit storage.
// - `state` — Protocol state.
// - `loop_state` — Runtime scheduler and offscreen state owned by the test.
//
// **Returns**
//
// `false` when the rejected submission propagates out of `runtime::step_with_output`.
fn step_offscreen_rejected(
  srv: wire::Server&,
  rx: slice_pool<u8>&,
  tx: slice_pool<u8>&,
  state: core::State&,
  loop_state: OffscreenLoop&,
) -> bool {
  let rt = loop_state.rt;
  let device = loop_state.device;
  guard rt else { return true; }
  guard device else { return true; }

  var events: linux::PollEvent[8] = [linux::PollEvent {
    tag: 0,
    events: 0
  }; 8];

  let level = log::get_level();
  defer log::set_level(level);
  log::set_level(log::Level.Off);

  return runtime::step_with_output(srv, rx, tx, state, rt, events, core::drain_requests) {
    s,
    st,
    loop_rt => vk_fixture::service_offscreen(
      device,
      st,
      loop_state.out,
      loop_state.surface,
      wire::now_ns(s),
      loop_rt.recheck_ns,
    ) {
      queue,
      cmd,
      fence,
      signal => -1 as i32
    }
  };
}
