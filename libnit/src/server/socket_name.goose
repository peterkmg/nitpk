// Wayland socket names shared by argument parsing and server startup.
namespace server;

const MAX_SOCKET_NAME: i64 = 128;

// Validates that a relative Wayland socket name is bounded and free of path separators or NUL bytes.
//
// **Parameters**
//
// - `name` — Candidate Wayland socket filename under `XDG_RUNTIME_DIR`.
//
// **Returns**
//
// `true` if length is `1..=128` and contains no `'/'` or NUL bytes.
// `false` otherwise.
fn is_valid_socket_name(name: const u8[:]) -> bool {
  guard name.len > 0 && name.len <= MAX_SOCKET_NAME else { return false; }

  for ch in name {
    if ch == '/' || ch == 0 { return false; }
  }

  return true;
}
