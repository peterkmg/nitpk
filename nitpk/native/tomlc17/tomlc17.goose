// Named TOML documents and borrowed nodes. Copy values before freeing the document.
namespace toml;

import std;

const STRING: i32 = 1;
const INTEGER: i32 = 2;
const ARRAY: i32 = 9;
const TABLE: i32 = 10;

struct Node {
  raw: u8[64] = default<u8[64]>(),
  kind: i32 = TABLE,
  line: i32 = 0,
  column: i32 = 0,
  count: i32 = 0,
  key: u8[..64] = [],
}

struct Document {
  owner: u8[320] = default<u8[320]>(),
  root: Node = Node {},
  error: u8[200] = default<u8[200]>(),
}

extern fn parse_named(
  src: const u8&,
  len: i32,
  name: const u8&,
  owner: u8&,
  root: u8&,
  error: u8&
) -> i32 = "shim_toml_parse";

extern fn free(owner: const u8&) = "shim_toml_free";

extern fn read_child(
  container: const u8&,
  index: i32,
  raw: u8&,
  meta: i32&,
  key: u8&,
  cap: i32
) -> i32 = "shim_toml_child";

extern fn read_string(raw: const u8&, dst: u8&, cap: i32) -> i32 = "shim_toml_string";

extern fn integer(raw: const u8&) -> i64 = "shim_toml_integer";

// Reads the node and its key, rejecting an invalid index or oversized key.
fn child(parent: const Node&, index: i64) -> Node {
  var item = Node {};
  var key = default<u8[64]>();
  var fields = default<i32[4]>();
  let n = read_child(parent.raw[0], index as i32, item.raw[0], fields[0], key[0], 64);
  item.kind = fields[0];
  item.line = fields[1];
  item.column = fields[2];
  item.count = fields[3];
  if n > 0 { item.key.append(key[..n]); }
  return item;
}

// Reads a bounded string without allowing a hidden suffix after a NUL.
fn text(item: const Node&, out: u8[:]) -> i64 {
  guard item.kind == STRING && out.len > 0 else { return -1; }
  let n = read_string(item.raw[0], out[0], out.len as i32);
  if n < 0 || position(out[..n], 0) >= 0 { return -1; }
  return n;
}
