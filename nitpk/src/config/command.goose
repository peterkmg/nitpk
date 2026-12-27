// Configuration subcommands and machine-readable diagnostics.
namespace config;

import json;
import os;

import .read;

fn location_json(buf: u8[>..]&, at: Location&) {
  buf.append("{\"file\":");
  json::format_string(buf, at.path);
  buf.append(",\"line\":");
  json::format_int(buf, at.line);
  buf.append(",\"column\":");
  json::format_int(buf, at.column);
  buf.push('}');
}

fn diagnostic(candidate: Candidate&) -> u8[>..] {
  var buf: u8[>..] = [];
  if candidate.error.len == 0 {
    buf.append("{\"valid\":true,\"bindings\":");
    json::format_int(buf, candidate.settings.bindings.len);
    buf.append(",\"rules\":");
    json::format_int(buf, candidate.settings.rules.len);
  } else {
    buf.append("{\"valid\":false,\"error\":");
    json::format_string(buf, candidate.error);
    buf.append(",\"at\":");
    buf.location_json(candidate.at);
    if candidate.previous.path.len > 0 {
      buf.append(",\"previous\":");
      buf.location_json(candidate.previous);
    }
  }
  buf.append("}\n");
  return buf;
}

fn schema() {
  var buf: u8[>..] = [];
  buf.append("{\"$schema\":\"https://json-schema.org/draft/2020-12/schema\",");
  buf.append("\"type\":\"object\",\"additionalProperties\":false,\"properties\":{");
  buf.append("\"include\":{\"type\":\"array\",\"items\":{\"type\":\"string\",\"minLength\":1,\"pattern\":\"^[^/]\"}},");
  buf.append("\"output\":{\"type\":\"object\",\"additionalProperties\":false,\"required\":[\"scale120\"],");
  buf.append("\"properties\":{\"scale120\":{\"type\":\"integer\",\"minimum\":120,\"maximum\":480,\"default\":120}}},");
  buf.append("\"decoration\":{\"type\":\"object\",\"additionalProperties\":false,\"minProperties\":1,");
  buf.append("\"properties\":{\"icon\":{\"type\":\"string\",\"minLength\":1,\"pattern\":\"^[^/]\"},");
  buf.append("\"border_width\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":");
  json::format_int(buf, MAX_BORDER);
  buf.append(",\"default\":");
  json::format_int(buf, DEFAULT_BORDER);
  buf.append("}}},\"binding\":{\"type\":\"array\",\"maxItems\":");
  json::format_int(buf, MAX_BINDINGS);
  buf.append(",\"items\":{\"type\":\"object\",\"additionalProperties\":false,\"required\":[\"keys\",\"action\"],");
  buf.append("\"properties\":{\"keys\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":256},");
  buf.append("\"action\":{\"enum\":[");
  json::format_string(buf, UNBIND);
  buf.push(',');
  json::format_string(buf, FOCUS_NEXT);
  buf.push(',');
  json::format_string(buf, CLOSE);
  buf.append("]}}}},");
  buf.append("\"window_rule\":{\"type\":\"array\",\"maxItems\":");
  json::format_int(buf, MAX_RULES);
  buf.append(",\"items\":{\"type\":\"object\",\"additionalProperties\":false,");
  buf.append("\"required\":[\"app_id\",\"on\",\"placement\"],\"properties\":{");
  buf.append("\"app_id\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":256},");
  buf.append("\"on\":{\"const\":\"map\"},\"placement\":{\"enum\":[");
  json::format_string(buf, ORIGIN);
  buf.push(',');
  json::format_string(buf, CENTER);
  buf.append("]}}}}}}\n");
  write_stdout(buf);
}

fn command(argv: u8[:][:]) -> bool {
  if argv.len == 3 && argv[2] == "schema" {
    schema();
    return true;
  }
  guard argv.len >= 4 && argv[2] == "validate" && argv[3] == "--json" && argv.len <= 5 else {
    write_stderr("usage: nitpk config schema | validate --json [FILE]\n");
    return false;
  }

  var path: u8[>..] = [];
  if argv.len == 5 { path.append(argv[4]); } else { let _ = env("NITPK_CONFIG", path); }

  var loader = Loader {};
  var result = Candidate {};
  let ok = (argv.len == 4 && path.len == 0) || loader.load(result, path, 0);
  write_stdout(result.diagnostic());
  return ok;
}
