// One JSON object per Unix sequenced packet.
namespace control;

import json;

import libnit;

const REQUEST_BYTES: i64 = 4096;
const RESPONSE_BYTES: i64 = 65536;
const MAX_PEERS: i64 = 16;
const MAX_ID: i64 = 9_007_199_254_740_991;

enum Command {
  Capabilities,
  List,
  Subscribe,
  Focus,
  Invalid,
}

struct Request {
  id: i64 = 0,
  command: Command = Command.Invalid,
  instance: i64 = 0,
  target: ds::Handle = ds::Handle {},
}

// Checking the object size as well as each required key rejects duplicates and unknown fields.
fn parse_request(bytes: u8[:]) -> Request {
  var req = Request {};
  if bytes.len == 0 || bytes.len > REQUEST_BYTES { return req; }

  var nodes: json::Node[>..] = [];
  var decoded: u8[>..] = [];
  let root, _ = json::parse(bytes, nodes, decoded);
  guard root else { return req; }

  let count = match root.val {
    Obj o => o.count,
    _ => 0,
  };
  let id, valid = json::as_i64(json::member(root, "request_id"));
  guard valid && id > 0 && id <= MAX_ID else { return req; }

  req.id = id;
  let name, known = json::as_string(json::member(root, "command"));
  guard known else { return req; }

  if count == 2 {
    if name == "capabilities" { req.command = Command.Capabilities; }
    if name == "list" { req.command = Command.List; }
    if name == "subscribe" { req.command = Command.Subscribe; }
  } else if count == 5 && name == "focus" {
    let instance, has_instance = json::as_i64(json::member(root, "instance_id"));
    let slot, has_slot = json::as_i64(json::member(root, "slot"));
    let gen, has_gen = json::as_i64(json::member(root, "gen"));
    guard has_instance && instance > 0 && instance <= MAX_ID else { return req; }
    guard has_slot && slot >= 0 && slot <= 0x7FFFFFFF else { return req; }
    guard has_gen && gen > 0 && gen <= 0xFFFFFFFF else { return req; }

    req.command = Command.Focus;
    req.instance = instance;
    req.target = ds::Handle { slot: slot as i32, gen: gen as u32 };
  }

  return req;
}

struct Cursor {
  instance: i64 = 0,
  seq: i64 = 0,
  revision: u64 = 0,
  metadata: u64 = 0,
}

fn handle_json(buf: u8[>..]&, handle: ds::Handle) {
  buf.append("\"slot\":");
  json::format_int(buf, handle.slot);
  buf.append(",\"gen\":");
  json::format_int(buf, handle.gen);
}

fn header(buf: u8[>..]&, cursor: Cursor, id: i64, focus: ds::Handle) {
  buf.clear();
  buf.append("{\"request_id\":");
  json::format_int(buf, id);
  buf.append(",\"instance_id\":");
  json::format_int(buf, cursor.instance);
  buf.append(",\"desktop_revision\":");
  json::format_int(buf, cursor.revision as i64);
  buf.append(",\"event_seq\":");
  json::format_int(buf, cursor.seq);
  buf.append(",\"focus\":");
  if focus.is_set() {
    buf.push('{');
    buf.handle_json(focus);
    buf.push('}');
  } else {
    buf.append("null");
  }
}

fn result(buf: u8[>..]&, error: const u8[:]) {
  if error.len == 0 {
    buf.append(",\"ok\":true}");
  } else {
    buf.append(",\"ok\":false,\"error\":\"");
    buf.append(error);
    buf.append("\"}");
  }
}

fn capabilities(buf: u8[>..]&) {
  buf.append(",\"version\":1,\"commands\":[\"capabilities\",\"list\",\"focus\",\"subscribe\"],\"max_request\":");
  json::format_int(buf, REQUEST_BYTES);
  buf.append(",\"max_response\":");
  json::format_int(buf, RESPONSE_BYTES);
}

// Stop walking once even a single additional record cannot fit in a bounded reply.
fn snapshot(buf: u8[>..]&, state: wayland::State&) -> bool {
  let start = buf.len;
  buf.append(",\"windows\":[");
  var first = true;
  var next = state.desktop.stack.last;
  while next.is_set() {
    let surface = state.surfaces.live_slot(next);
    guard surface else { break; }

    next = surface.window.link.prev;
    if surface.role != wayland::SurfaceRole.XdgToplevel { continue; }

    let handle = surface.window.toplevel;
    let top = state.toplevels.live_slot(handle);
    guard top else { continue; }

    if !first { buf.push(','); }
    first = false;
    buf.push('{');
    buf.handle_json(handle);
    buf.append(",\"title\":");
    json::format_string(buf, top.title);
    buf.append(",\"app_id\":");
    json::format_string(buf, top.app_id);
    buf.append(",\"x\":");
    json::format_int(buf, surface.window.visual.x);
    buf.append(",\"y\":");
    json::format_int(buf, surface.window.visual.y);
    buf.append(",\"width\":");
    json::format_int(buf, surface.window.visual.width);
    buf.append(",\"height\":");
    json::format_int(buf, surface.window.visual.height);
    buf.push('}');

    if buf.len + 16 > RESPONSE_BYTES {
      buf.resize(start, 0);
      return false;
    }
  }

  buf.push(']');
  return true;
}
