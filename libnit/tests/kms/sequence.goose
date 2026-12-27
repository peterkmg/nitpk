// Verify state against kernel properties and real event payloads.

import std;

import drm;
import kms;
import seat;

fn read_flip(out: const kms::Output&, token: u64) -> bool {
  var received: u64 = 0;
  var crtc: u32 = 0;
  var sequence: u32 = 0;
  var stamp: u64 = 0;
  guard drm::event(out.fd, 3000, received, crtc, sequence, stamp) == 1 else { return false; }
  print("Flip token=", received, " crtc=", crtc, " sequence=", sequence, " us=", stamp);
  return received == token && crtc == out.crtc && stamp != 0;
}

fn show(out: const kms::Output&, props: const kms::Properties&, fb: u32) -> bool {
  let test = out.apply(props, fb, drm::MODESET | drm::TEST, 0);
  guard test == 0 else {
    print("Atomic validation failed result=", test);
    return false;
  }
  return out.apply(props, fb, drm::MODESET, 0) == 0 && out.current_fb() == fb;
}

fn flips(out: const kms::Output&, props: const kms::Properties&, a: u32, b: u32, gen: u32) -> bool {
  var slot = kms::Scanout { generation: gen, current: a, .. };
  var pending = kms::Flip {};
  let flags = drm::EVENT | drm::NONBLOCK;
  let queued = slot.begin_flip(pending, 1, b) {
    token => out.apply(props, b, flags, token) == 0
  };
  guard queued else { return false; }
  guard slot.current == a && read_flip(out, pending.token) else { return false; }
  guard slot.complete(pending, slot.pending) == a && out.current_fb() == b else { return false; }
  print("Retired A=", a, " after B=", b);

  // a nonzero FB_ID must resolve to a framebuffer owned by the caller
  var result: i32 = 0;
  let accepted = slot.begin_flip(pending, 2, 0xFFFFFFFF) {
    token => {
      result = out.apply(props, 0xFFFFFFFF, flags, token);
      result == 0
    }
  };
  guard !accepted
    && result < 0
    && slot.pending == 0
    && slot.current == b
    && out.current_fb() == b else { return false; }
  print("Rejected FB result=", result, " retained B=", b);

  // leave the second event unread while disabling and recreating the same output slot
  let delayed = slot.begin_flip(pending, 3, a) {
    token => out.apply(props, a, flags, token) == 0
  };
  guard delayed && drm::readable(out.fd, 3000) == 1 else { return false; }
  guard out.current_fb() == a && show(out, props, 0) && slot.disabled(pending) == a else { return false; }
  print("Disabled and retired A=", a);

  guard show(out, props, a) else { return false; }
  slot = kms::Scanout { generation: gen + 1, current: a, .. };
  let late = pending.token;
  guard read_flip(out, late) && slot.complete(pending, late) == b else { return false; }
  guard slot.complete(pending, late) == 0 && slot.generation == gen + 1 && slot.current == a else { return false; }
  print("Late event retired B=", b, " once, generation=", slot.generation, " retained A=", a);
  return out.current_fb() == a;
}

fn exercise(fd: i32, handle: u64, event: u8&, connector: u32, switch_vt: bool) -> bool {
  var out = kms::Output {};
  guard out.open_output(fd, connector) else {
    print("No atomic XRGB8888 primary plane or inactive seat for connector ", connector);
    return false;
  }
  var available = true;
  defer if available { drm::destroy_blob(fd, out.mode); }
  print("Atomic connector=", out.connector, " crtc=", out.crtc, " plane=", out.plane);
  print(
    "Mode ",
    out.timing.width,
    "x",
    out.timing.height,
    " clock_khz=",
    out.timing.clock,
    " totals=",
    out.timing.htotal,
    "x",
    out.timing.vtotal
  );

  var props = kms::Properties {};
  guard out.properties(props) else { return false; }

  var a = kms::Buffer {};
  var b = kms::Buffer {};
  guard out.open_buffer(a, 0x003366cc) else { return false; }
  defer if available && a.object != 0 { out.close_buffer(a); }
  guard out.open_buffer(b, 0x00cc6633) else { return false; }
  defer if available && b.object != 0 { out.close_buffer(b); }
  print("Dumb XRGB8888 pitch=", a.pitch, " bytes=", a.bytes, " A=", a.fb, " B=", b.fb);

  let gen: u32 = if switch_vt { 1 } else { 3 };
  guard show(out, props, a.fb) else { return false; }
  var active = true;
  defer if available && active { out.apply(props, 0, drm::MODESET, 0); }
  guard flips(out, props, a.fb, b.fb, gen) else { return false; }
  if switch_vt {
    print("Waiting for VT switch");
    guard wait_for(handle, event, seat::DISABLED) else { return false; }
    // seatd can revoke master before delivering the disable callback
    available = resume(handle, event, fd);
    guard available else { return false; }
  }

  guard show(out, props, 0) else { return false; }
  active = false;
  return out.close_buffer(b) && out.close_buffer(a);
}
