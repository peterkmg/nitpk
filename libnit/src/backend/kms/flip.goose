// A flip owns the displaced scanout use until the kernel confirms a replacement.
namespace kms;

struct Scanout {
  generation: u32 = 0,
  current: u32 = 0,
  pending: u64 = 0,
}

struct Flip {
  token: u64 = 0,
  previous: u32 = 0,
  next: u32 = 0,
}

// Only a successful nonblocking commit transfers the displaced use to this record.
fn begin_flip<Submit>(slot: Scanout&, use: Flip&, serial: u32, fb: u32) -> bool {
  guard slot.generation != 0 && slot.current != 0 && slot.pending == 0 else { return false; }
  guard serial != 0 && fb != 0 && use.token == 0 else { return false; }

  let token = ((slot.generation as u64) << 32) | serial;
  guard Submit(token) else { return false; }

  slot.pending = token;
  use.token = slot.pending;
  use.previous = slot.current;
  use.next = fb;
  return true;
}

// The original record owns its retirement even when the slot already names another output.
fn complete(slot: Scanout&, use: Flip&, token: u64) -> u32 {
  guard token != 0 && token == use.token else { return 0; }

  if token == slot.pending && (token >> 32) == slot.generation {
    slot.current = use.next;
    slot.pending = 0;
  }
  let retired = use.previous;
  use = Flip {};
  return retired;
}

// Call only after a blocking disable has confirmed the end of the last submitted use.
fn disabled(slot: Scanout&, use: const Flip&) -> u32 {
  guard slot.pending == 0 || slot.pending == use.token else { return 0; }
  let retired = if slot.pending == 0 { slot.current } else { use.next };
  slot.current = 0;
  slot.pending = 0;
  return retired;
}
