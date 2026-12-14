// Wayland binary wire framing and argument encoding/decoding.
namespace wire;

import binary;

const HEADER_BYTES: i64 = 8;
const MAX_MSG_BYTES: i64 = 65532;
const DISPLAY_ID: u32 = 1;
const MAX_CLIENT_ID: u32 = 0xFEFFFFFF;

// Decoded 8-byte Wayland wire message header.
struct Header {
  object_id: u32,
  size: u16,
  opcode: u16,
}

// Outcome of inspecting the front of a client receive buffer for a complete frame.
enum PeekResult {
  Incomplete,
  Malformed,
  Complete {
    header: Header
  },
}

// Outcome of decoding a Wayland request's bytes and required ancillary file descriptors.
enum DecodeStatus {
  Ok,
  NeedFds,
  BadPayload,
}

// Generated request signature metadata validated against an object's bound version.
struct RequestSpec {
  valid: bool = false,
  since: u32 = 0,
  fds: i64 = 0,
}

// Distinguishes a Wayland null string (length 0) from an empty string ("" with length 1).
struct OptStr {
  data: const u8[:] = ""[..0],
  present: bool = false,
}

// Rounds a byte length up to a 4-byte Wayland wire word boundary.
//
// **Parameters**
//
// - `len` — Non-negative byte length to align.
//
// **Returns**
//
// Smallest multiple of 4 greater than or equal to `len`.
fn align4(len: i64) -> i64 { (len + 3) & (~3) }

// Appends 0 to 3 zero pad bytes to `out` so a payload of length `len` ends on a 4-byte boundary.
//
// **Parameters**
//
// - `out` — Destination wire message buffer.
// - `len` — Unpadded byte length just appended to `out`.
fn write_pad4(out: u8[>..]&, len: i64) {
  let pad_bytes = align4(len) - len;
  for _ in pad_bytes { out.push(0); }
}

// Validates that `text` is well-formed RFC 3629 UTF-8 and contains no interior NUL bytes.
// Rejects overlong sequences, UTF-16 surrogates (`U+D800..U+DFFF`), and code points above `U+10FFFF`.
//
// **Parameters**
//
// - `text` — Raw string body slice (excluding the Wayland trailing NUL terminator).
//
// **Returns**
//
// `true` if `text` is valid NUL-free UTF-8.
// `false` otherwise.
checkfree fn is_valid_utf8_no_nul(text: const u8[:]) -> bool {
  var i: i64 = 0;
  while i < text.len {
    let b0 = text[i];
    if b0 == 0 {
      return false;
    }

    if b0 < 0x80 {
      i += 1;
    } else if b0 >= 0xC2 && b0 <= 0xDF {
      // if 2-byte sequence is truncated at end of slice, reject
      guard i + 1 < text.len else { return false; }

      let b1 = text[i + 1];

      // if second byte is not a valid 10xxxxxx continuation byte, reject
      guard (b1 & 0xC0) == 0x80 else { return false; }

      i += 2;
    } else if b0 >= 0xE0 && b0 <= 0xEF {
      // if 3-byte sequence is truncated at end of slice, reject
      guard i + 2 < text.len else { return false; }

      let b1 = text[i + 1];
      let b2 = text[i + 2];

      // if continuation bytes do not match 10xxxxxx, reject
      guard (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 else { return false; }

      // if 3-byte sequence is overlong (< U+0800) or a UTF-16 surrogate (U+D800..U+DFFF), reject
      guard (b0 != 0xE0 || b1 >= 0xA0) && (b0 != 0xED || b1 < 0xA0) else { return false; }

      i += 3;
    } else if b0 >= 0xF0 && b0 <= 0xF4 {
      // if 4-byte sequence is truncated at end of slice, reject
      guard i + 3 < text.len else { return false; }

      let b1 = text[i + 1];
      let b2 = text[i + 2];
      let b3 = text[i + 3];

      // if continuation bytes do not match 10xxxxxx, reject
      guard (b1 & 0xC0) == 0x80 && (b2 & 0xC0) == 0x80 && (b3 & 0xC0) == 0x80 else { return false; }

      // if 4-byte sequence is overlong (< U+10000) or exceeds U+10FFFF, reject
      guard (b0 != 0xF0 || b1 >= 0x90) && (b0 != 0xF4 || b1 <= 0x8F) else { return false; }

      i += 4;
    } else {
      return false;
    }
  }

  return true;
}

// Inspects the front of a receive slice and decodes an 8-byte Wayland message header
// once a complete, 4-byte-aligned frame is buffered.
//
// **Parameters**
//
// - `data` — Unread bytes from a client's receive buffer.
//
// **Returns**
//
// `PeekResult.Incomplete` if more bytes are needed.
// `PeekResult.Malformed` if header invariants fail.
// `PeekResult.Complete` with the decoded header if the full frame is buffered.
checkfree fn peek_msg(data: const u8[:]) -> PeekResult {
  // if fewer than 8 header bytes are buffered, wait for more data
  guard data.len >= HEADER_BYTES else { return PeekResult.Incomplete; }

  // length >= 8 is verified above, so direct little-endian reads stay checkfree even in debug builds
  let obj_id = data[0]
    | ((data[1] as u32) << 8)
    | ((data[2] as u32) << 16)
    | ((data[3] as u32) << 24);
  let opcode = data[4] | ((data[5] as u16) << 8);
  let size = data[6] | ((data[7] as u16) << 8);
  let size_i = size as i64;

  // if frame length is smaller than a header or not 4-byte aligned, report malformed
  guard size_i >= HEADER_BYTES && (size_i & 3) == 0 else { return PeekResult.Malformed; }

  // if full frame payload has not arrived yet, wait for more data
  guard data.len >= size_i else { return PeekResult.Incomplete; }

  return PeekResult.Complete {
    header: Header {
      object_id: obj_id,
      size: size,
      opcode: opcode
    }
  };
}

// Reports whether a message payload reader has consumed every byte of the current frame.
//
// **Parameters**
//
// - `reader` — Payload reader positioned after decoding a request's arguments.
//
// **Returns**
//
// `true` if `reader.pos` equals `reader.data.len` (no trailing garbage).
// `false` otherwise.
fn expect_empty(reader: binary::Reader&) -> bool { reader.pos == reader.data.len }

// Decodes a nullable Wayland UTF-8 string (`u32` length including trailing NUL, padded to 4 bytes).
// Distinguishes a null string (wire length 0) from an empty string (`""` with wire length 1).
//
// **Parameters**
//
// - `reader` — Payload reader positioned at the string's `u32` length prefix.
//
// **Returns**
//
// Decoded `OptStr` borrowing from `reader.data` and `true`, or `(OptStr {}, false)` if malformed.
fn read_opt_string(reader: binary::Reader&) -> OptStr, bool {
  let raw_len, ok0 = binary::read_u32le(reader);

  // if string length prefix is truncated, return failure
  guard ok0 else { return OptStr {}, false; }

  if raw_len == 0 {
    return OptStr {
      data: ""[..0],
      present: false
    }, true;
  }

  let len_i = raw_len as i64;
  let padded = align4(len_i);
  let bytes, ok1 = binary::read_bytes(reader, padded);

  // if padded string bytes extend past end of frame, return failure
  guard ok1 else { return OptStr {}, false; }

  // if trailing NUL terminator is missing, return failure
  guard bytes[len_i - 1] == 0 else { return OptStr {}, false; }

  let text = bytes[..len_i - 1];

  // if string body has invalid UTF-8 or embedded NUL, return failure
  guard is_valid_utf8_no_nul(text) else { return OptStr {}, false; }

  return OptStr {
    data: text,
    present: true
  }, true;
}

// Decodes a required non-null Wayland UTF-8 string from a message payload.
//
// **Parameters**
//
// - `reader` — Payload reader positioned at the string's `u32` length prefix.
//
// **Returns**
//
// Decoded UTF-8 slice (without trailing NUL) and `true`, or `("", false)` if null or malformed.
fn read_string(reader: binary::Reader&) -> const u8[:], bool {
  let opt, ok = read_opt_string(reader);

  // if string is malformed or wire-null where non-null is required, return failure
  guard ok && opt.present else { return ""[..0], false; }

  return opt.data, true;
}

// Decodes a Wayland byte array (`u32` byte length without NUL, padded to 4 bytes).
//
// **Parameters**
//
// - `reader` — Payload reader positioned at the array's `u32` byte-length prefix.
//
// **Returns**
//
// Unpadded byte slice borrowing from `reader.data` and `true`, or `("", false)` if truncated.
fn read_array(reader: binary::Reader&) -> const u8[:], bool {
  let raw_len, ok0 = binary::read_u32le(reader);

  // if array length prefix is truncated, return failure
  guard ok0 else { return ""[..0], false; }

  let len_i = raw_len as i64;
  let padded = align4(len_i);
  let bytes, ok1 = binary::read_bytes(reader, padded);

  // if padded array bytes extend past end of frame, return failure
  guard ok1 else { return ""[..0], false; }

  return bytes[..len_i], true;
}

// Begins an outgoing Wayland event by appending its 8-byte header with a zero size placeholder.
//
// **Parameters**
//
// - `out` — Destination staging buffer to append the header to.
// - `obj_id` — Target Wayland object ID for the event.
// - `opcode` — Interface-specific event opcode.
//
// **Returns**
//
// Byte offset of the message header in `out`, passed later to `finish_msg`.
fn begin_msg(out: u8[>..]&, obj_id: u32, opcode: u16) -> i64 {
  let start = out.len;

  binary::write_u32le(out, obj_id);

  // writes opcode into bytes 4..6 and zero size placeholder into bytes 6..8
  binary::write_u32le(out, opcode);

  return start;
}

// Finalizes an outgoing Wayland event by patching its total byte length into the header.
// Rolls back the staged message bytes if the frame violates size or 4-byte alignment bounds.
//
// **Parameters**
//
// - `out` — Staging buffer containing the message started by `begin_msg`.
// - `start` — Header byte offset returned by `begin_msg`.
//
// **Returns**
//
// `true` if the header length was patched.
// `false` if rolled back due to invalid length.
checkfree fn finish_msg(out: u8[>..]&, start: i64) -> bool {
  const assert MAX_MSG_BYTES >= HEADER_BYTES && (MAX_MSG_BYTES & 3) == 0, "MAX_MSG_BYTES must be 4-byte aligned";

  // if start offset is out of range, leave buffer untouched and return false
  guard start >= 0 && start <= out.len else { return false; }

  let msg_len = out.len - start;

  // if frame length is out of bounds or unaligned, roll back staged bytes and return false
  guard start + HEADER_BYTES <= out.len && msg_len <= MAX_MSG_BYTES && (msg_len & 3) == 0 else {
    out.resize(start, 0);
    return false;
  }

  // bytes start+4..start+6 already hold the little-endian opcode; patch size into start+6..start+8
  let size = msg_len as u16;
  out[start + 6] = size as! u8;
  out[start + 7] = (size >> 8) as! u8;

  return true;
}

// Appends a non-null Wayland string (`u32` length including NUL, bytes, NUL, and 4-byte padding).
//
// **Parameters**
//
// - `out` — Destination message staging buffer.
// - `text` — UTF-8 string bytes without a trailing NUL.
fn write_string(out: u8[>..]&, text: const u8[:]) {
  let wire_len = text.len + 1;

  binary::write_u32le(out, wire_len as u32);
  out.append(text);
  out.push(0);
  write_pad4(out, wire_len);
}

// Appends a nullable Wayland string (`u32` 0 when absent, otherwise delegates to `write_string`).
//
// **Parameters**
//
// - `out` — Destination message staging buffer.
// - `opt` — Optional string value to encode.
fn write_opt_string(out: u8[>..]&, opt: OptStr) {
  if !opt.present {
    binary::write_u32le(out, 0);
    return;
  }

  write_string(out, opt.data);
}

// Appends a Wayland byte array (`u32` byte length, raw bytes, and 4-byte alignment padding).
//
// **Parameters**
//
// - `out` — Destination message staging buffer.
// - `bytes` — Raw payload bytes to encode.
fn write_array(out: u8[>..]&, bytes: const u8[:]) {
  binary::write_u32le(out, bytes.len as u32);
  out.append(bytes);
  write_pad4(out, bytes.len);
}
