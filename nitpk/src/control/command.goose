// Independent packet client for the shell's control protocol.
namespace control;

import json;
import os;

import .socket;
import libnit;

fn endpoint(path: u8[>..]&) -> bool {
  if env("NITPK_SOCKET", path) { return path.len > 0 && path[0] == '/'; }

  var dir: u8[>..] = [];
  var display: u8[>..] = [];
  guard env("XDG_RUNTIME_DIR", dir) else { return false; }
  if !env("WAYLAND_DISPLAY", display) { display.append("wayland-nitpk"); }
  return default_path(dir, display, path);
}

fn command(argv: u8[:][:]) -> bool {
  if argv.len == 3 && argv[2] == "schema" {
    write_stdout(embed_file("request.json"));
    return true;
  }
  guard argv.len == 4 && argv[2] == "--json" else {
    write_stderr("usage: nitpk msg schema | --json {capabilities|list|subscribe|JSON}\n");
    return false;
  }

  let arg = argv[3];
  var request: u8[>..] = [];
  if arg == "list" || arg == "subscribe" || arg == "capabilities" {
    request.append("{\"request_id\":1,\"command\":");
    json::format_string(request, arg);
    request.push('}');
  } else {
    guard arg.len > 0 && arg.len <= REQUEST_BYTES else { return false; }
    request.append(arg);
  }

  var path: u8[>..] = [];
  guard endpoint(path) else {
    write_stderr("nitpk msg requires NITPK_SOCKET or a runtime display\n");
    return false;
  }

  let fd = platform::unix_connect(path, true);
  defer platform::close_fd(fd);
  guard fd >= 0 && platform::same_user(fd) else {
    write_stderr("nitpk msg could not connect to a same-user control socket\n");
    return false;
  }

  let req = parse_request(request);
  let empty: i32[0] = [];
  guard platform::socket_send_msg(fd, request, empty) == request.len else { return false; }

  var reply: u8[>..] = [];
  reply.resize(RESPONSE_BYTES + 1, 0);
  loop {
    let n = platform::socket_read(fd, reply);
    guard n > 0 && n <= RESPONSE_BYTES else { return false; }

    let line = reply[..n];
    write_stdout(line);
    write_stdout("\n");

    var nodes: json::Node[>..] = [];
    var decoded: u8[>..] = [];
    let root, _ = json::parse(line, nodes, decoded);
    let ok, valid = json::as_bool(json::member(root, "ok"));
    guard valid else { return false; }
    if req.command != Command.Subscribe || (!ok && !json::member(root, "event")) { return ok; }
  }
}
