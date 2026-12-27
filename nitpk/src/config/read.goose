// Reads bounded TOML documents and resolves includes before local overrides.
namespace config;

import os;

import .model;
import libnit;
import native.tomlc17.tomlc17;

const MAX_FILE_BYTES: i64 = 256 * 1024;

struct Loader {
  files: i64 = 0,
  paths: Location[MAX_FILES] = default<Location[MAX_FILES]>(),
  origins: Location[MAX_BINDINGS] = default<Location[MAX_BINDINGS]>(),
}

// Keeps the diagnostic independent of the parsed tree.
fn fail(out: Candidate&, message: const u8[:]) -> bool {
  out.error.append(message);
  return false;
}

fn locate(out: Candidate&, node: const toml::Node&) {
  out.at.line = node.line;
  out.at.column = node.column;
}

fn add_binding(loader: Loader&, out: Candidate&, table: const toml::Node&) -> bool {
  guard table.kind == toml::TABLE && table.count == 2 else { return out.fail("expected keys and action"); }

  var binding = Binding {};
  var origin = out.at;
  for i in table.count {
    let field = table.child(i);
    out.locate(field);
    var buf = default<u8[256]>();
    let n = field.text(buf);
    guard n > 0 else { return out.fail("expected a nonempty string"); }

    if field.key == "keys" {
      let chord, ok = parse_chord(buf[..n]);
      guard ok else { return out.fail("invalid shortcut"); }
      binding.chord = chord;
      origin = out.at;
    } else if field.key == "action" {
      if buf[..n] == FOCUS_NEXT {
        binding.action = Action.FocusNext;
      } else if buf[..n] == CLOSE {
        binding.action = Action.Close;
      } else if buf[..n] != UNBIND {
        return out.fail("unknown binding action");
      }
    } else {
      return out.fail("unknown binding field");
    }
  }

  out.at = origin;
  for other, i in out.settings.bindings {
    if other.chord.mods == binding.chord.mods && other.chord.sym == binding.chord.sym {
      out.previous = loader.origins[i];
      return out.fail("conflicting shortcut");
    }
  }

  guard out.settings.bindings.len < MAX_BINDINGS else { return out.fail("too many bindings"); }
  loader.origins[out.settings.bindings.len] = origin;
  out.settings.bindings.push(binding);
  return true;
}

fn add_rule(out: Candidate&, table: const toml::Node&) -> bool {
  guard table.kind == toml::TABLE && table.count == 3 else { return out.fail("expected app_id, on and placement"); }
  guard out.settings.rules.len < MAX_RULES else { return out.fail("too many rules"); }

  var rule = Rule {};
  for i in table.count {
    let field = table.child(i);
    out.locate(field);
    var buf = default<u8[256]>();
    let n = field.text(buf);
    guard n > 0 else { return out.fail("expected a nonempty string"); }

    if field.key == "app_id" {
      rule.app_id.append(buf[..n]);
    } else if field.key == "on" {
      guard buf[..n] == "map" else { return out.fail("expected map"); }
    } else if field.key == "placement" {
      if buf[..n] == CENTER {
        rule.placement = Placement.Center;
      } else if buf[..n] != ORIGIN {
        return out.fail("unknown placement");
      }
    } else {
      return out.fail("unknown rule field");
    }
  }

  out.settings.rules.push(rule);
  return true;
}

fn apply_field(loader: Loader&, out: Candidate&, field: const toml::Node&) -> bool {
  out.locate(field);
  if field.key == "output" {
    guard field.kind == toml::TABLE && field.count == 1 else { return out.fail("expected scale120"); }

    let scale = field.child(0);
    out.locate(scale);
    guard scale.key == "scale120" && scale.kind == toml::INTEGER else {
      return out.fail("expected integer scale120");
    }

    let value = toml::integer(scale.raw[0]);
    guard value >= 120 && value <= 480 else { return out.fail("scale120 out of range"); }
    out.settings.scale120 = value as u32;
    return true;
  }

  if field.key == "decoration" {
    guard field.kind == toml::TABLE && field.count > 0 else { return out.fail("expected decoration options"); }
    for i in field.count {
      let option = field.child(i);
      out.locate(option);
      if option.key == "icon" {
        var path = default<u8[MAX_PATH]>();
        let n = option.text(path);
        guard n > 0 && read_icon(out.at.path, path[..n], out.settings.icon) else {
          return out.fail("expected a relative 16x16 PNG icon of at most 64 KiB");
        }
      } else {
        guard option.key == "border_width" && option.kind == toml::INTEGER else {
          return out.fail("expected integer border_width or icon");
        }
        let width = toml::integer(option.raw[0]);
        guard width >= 0 && width <= MAX_BORDER else { return out.fail("border_width out of range"); }
        out.settings.border_width = width as i32;
      }
    }
    return true;
  }

  guard field.kind == toml::ARRAY && (field.key == "binding" || field.key == "window_rule") else {
    return out.fail("unknown option or expected table array");
  }
  for i in field.count {
    let table = field.child(i);
    out.locate(table);
    if field.key == "binding" {
      guard loader.add_binding(out, table) else { return false; }
    } else {
      guard out.add_rule(table) else { return false; }
    }
  }
  return true;
}

recursive fn includes(loader: Loader&, out: Candidate&, field: const toml::Node&, depth: i64) -> bool {
  out.locate(field);
  guard field.kind == toml::ARRAY else { return out.fail("include must be an array"); }

  let parent = out.at;
  var prefix = parent.path.len;
  while prefix > 0 && parent.path[prefix - 1] != '/' { prefix -= 1; }

  for i in field.count {
    let entry = field.child(i);
    out.locate(entry);
    var buf = default<u8[MAX_PATH]>();
    let n = entry.text(buf);
    guard n > 0 && buf[0] != '/' && prefix + n < MAX_PATH else { return out.fail("invalid relative include"); }

    var path: u8[..MAX_PATH] = [];
    path.append(parent.path[..prefix]);
    path.append(buf[..n]);
    guard loader.load(out, path, depth + 1) else { return false; }
    out.at = parent;
  }
  return true;
}

// The parser reports syntax errors as "(line N) ...", without a column.
fn syntax_error(out: Candidate&, error: const u8[:]) -> bool {
  let end = position(error, 0);
  guard end > 0 else { return out.fail("invalid TOML"); }
  let close = position(error[..end], ')');
  if close > 6 && error[..6] == "(line " {
    let number, ok = parse_uint(error[6..close]);
    if ok && number <= MAX_FILE_BYTES as u64 { out.at.line = number as i32; }
  }
  return out.fail(error[..end]);
}

recursive fn load(loader: Loader&, out: Candidate&, path: const u8[:], depth: i64) -> bool {
  guard path.len > 0 && path.len < MAX_PATH else { return out.fail("invalid configuration path"); }
  out.at = Location {};
  out.at.path.append(path);
  for i in depth {
    if loader.paths[i].path == path { return out.fail("include cycle"); }
  }
  guard loader.files < MAX_FILES else { return out.fail("too many included files or include cycle"); }
  loader.paths[depth] = out.at;
  loader.files += 1;

  var doc = toml::Document {};
  guard out.read_document(doc, path) else { return false; }
  let count = doc.root.count;
  defer toml::free(doc.owner[0]);

  for i in count {
    let field = doc.root.child(i);
    if field.key == "include" {
      guard loader.includes(out, field, depth) else { return false; }
    }
  }
  for i in count {
    let field = doc.root.child(i);
    if field.key != "include" {
      guard loader.apply_field(out, field) else { return false; }
    }
  }
  return true;
}

fn read_document(out: Candidate&, doc: toml::Document&, path: const u8[:]) -> bool {
  var bytes: u8[>..] = [];
  guard file_exists(path) && read_file(path, 0, MAX_FILE_BYTES + 1, bytes) >= 0 else {
    return out.fail("cannot read file");
  }
  guard bytes.len <= MAX_FILE_BYTES
    && wire::is_valid_utf8_no_nul(bytes) else { return out.fail("oversized file, NUL or invalid UTF-8"); }
  bytes.push(0);
  var name: u8[..MAX_PATH] = [];
  name.append(path);
  name.push(0);

  let count = toml::parse_named(bytes[0], (bytes.len - 1) as i32, name[0], doc.owner[0], doc.root.raw[0], doc.error[0]);
  guard count >= 0 else { return out.syntax_error(doc.error); }
  doc.root.count = count;
  return true;
}
