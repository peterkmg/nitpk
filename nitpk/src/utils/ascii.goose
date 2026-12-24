// General ASCII text comparison and boolean parsing utilities for nitpk.
namespace utils;

// Converts an ASCII uppercase byte (`'A'..'Z'`) to lowercase; leaves all other bytes unchanged.
inline fn to_lower_byte(ch: u8) -> u8 {
  return if ch >= 'A' && ch <= 'Z' { ch + ('a' - 'A') } else { ch };
}

// Compares two byte slices for equality ignoring ASCII case (`'A'..'Z'` vs `'a'..'z'`).
//
// **Parameters**
//
// - `a` — First byte slice.
// - `b` — Second byte slice.
//
// **Returns**
//
// `true` when lengths match and every byte matches after ASCII lowercasing.
fn eq_ignore_ascii_case(a: const u8[:], b: const u8[:]) -> bool {
  guard a.len == b.len else { return false; }

  for i: i64 in a.len {
    if to_lower_byte(a[i]) != to_lower_byte(b[i]) {
      return false;
    }
  }

  return true;
}

// Parses a boolean configuration string (`1`, `true`, `0`, `false`), ASCII case-insensitively.
//
// **Parameters**
//
// - `raw` — Candidate boolean string from environment or configuration.
//
// **Returns**
//
// Parsed boolean and `true` on match, or `(false, false)` if unrecognized.
fn parse_bool(raw: const u8[:]) -> bool, bool {
  if raw == "1" || eq_ignore_ascii_case(raw, "true") { return true, true; }
  if raw == "0" || eq_ignore_ascii_case(raw, "false") { return false, true; }

  return false, false;
}
