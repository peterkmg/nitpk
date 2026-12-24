// Backend-neutral input event structures emitted by nested, offscreen, or future native libinput backends.
namespace backend;

// Normalized pointer button event; `value == 1` is pressed, `0` is released.
struct PointerButton {
  time: u32 = 0,
  button: u32 = 0,
  value: u32 = 0,
}

// Normalized keyboard key event; `value == 1` is pressed, `0` is released.
struct KeyEvent {
  time: u32 = 0,
  code: u32 = 0,
  value: u32 = 0,
}

// Unified backend input event delivered to the compositor's compile-time `OnInput` handler.
enum InputEvent {
  PointerMotion {
    x: i32,
    y: i32,
    time: u32,
    enter: bool,
  },
  PointerLeave,
  PointerButton {
    time: u32,
    button: u32,
    value: u32,
  },
  PointerAxis {
    time: u32,
    axis: u32,
    value: i32,
  },
  PointerAxisSource {
    source: u32,
  },
  PointerAxisDiscrete {
    axis: u32,
    steps: i32,
  },
  PointerAxisStop {
    time: u32,
    axis: u32,
  },
  PointerFrame,
  Key {
    time: u32,
    code: u32,
    value: u32,
  },
}

inline fn pressed(ev: KeyEvent) -> bool {
  return ev.value == 1;
}
