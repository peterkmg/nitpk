// Configuration values crossing the reload queue contain no borrowed file or parser data.
namespace config;

import std;

import .icon;
import libnit;
import src.utils.ascii;

const MAX_BINDINGS: i64 = 64;
const MAX_RULES: i64 = 64;
const MAX_FILES: i64 = 32;
const MAX_PATH: i64 = 1024;
const MAX_BORDER: i64 = 64;
const DEFAULT_BORDER: i32 = 4;
const LOGO: u8 = 1;
const CTRL: u8 = 2;
const ALT: u8 = 4;
const SHIFT: u8 = 8;

const FOCUS_NEXT = "focus-next";
const CLOSE = "close";
const UNBIND = "unbind";
const CENTER = "center";
const ORIGIN = "origin";

enum Action {
  Unbind,
  FocusNext,
  Close
}

enum Placement {
  Origin,
  Center
}

struct Chord {
  mods: u8 = 0,
  sym: u32 = 0,
}

struct Binding {
  chord: Chord = Chord {},
  action: Action = Action.Unbind,
}

struct Rule {
  app_id: u8[..wayland::MAX_METADATA_BYTES] = [],
  placement: Placement = Placement.Origin,
}

struct Settings {
  icon: Icon = Icon {},
  scale120: u32 = 120,
  border_width: i32 = DEFAULT_BORDER,
  bindings: Binding[..MAX_BINDINGS] = [],
  rules: Rule[..MAX_RULES] = [],
}

struct Location {
  path: u8[..MAX_PATH] = [],
  line: i32 = 0,
  column: i32 = 0,
}

struct Candidate {
  sequence: u64 = 0,
  settings: Settings = Settings {},
  at: Location = Location {},
  previous: Location = Location {},
  error: u8[..256] = [],
}

struct Active {
  icon_revision: u64 = 0,
  latest: u64 = 0,
  generation: u64 = 0,
  settings: Settings = Settings {},
}

// Reject stale completions even when the most recent request failed.
fn publish(active: Active&, candidate: const Candidate&) -> bool {
  guard candidate.sequence == active.latest
    && candidate.sequence > active.generation
    && candidate.error.len == 0 else { return false; }
  if active.settings.icon.bytes != candidate.settings.icon.bytes { active.icon_revision += 1; }
  active.settings = candidate.settings;
  active.generation = candidate.sequence;
  return true;
}

// The built-in shortcut remains available unless the user overrides this exact chord.
fn resolve(settings: const Settings&, chord: Chord) -> Action {
  for binding in settings.bindings {
    if binding.chord.sym == chord.sym && binding.chord.mods == chord.mods {
      return binding.action;
    }
  }
  if chord.sym == wayland::KEY_TAB && chord.mods == LOGO { return Action.FocusNext; }
  return Action.Unbind;
}

// Last matching rule wins at map time. Existing placements are never replayed on reload.
fn placement(settings: const Settings&, app_id: const u8[:]) -> Placement, bool {
  var i = settings.rules.len;
  while i > 0 {
    i -= 1;
    let rule .= settings.rules[i];
    if rule.app_id == app_id { return rule.placement, true; }
  }
  return Placement.Origin, false;
}

// Split a chord with the key name last. Modifier order and ASCII case are insignificant.
fn parse_chord(keys: const u8[:]) -> Chord, bool {
  var result = Chord {};
  var start: i64 = 0;
  for c, i in keys {
    if c != '+' { continue; }
    let mod_name = keys[start..i];
    let bit = modifier(mod_name);
    guard bit != 0 && (result.mods & bit) == 0 else { return result, false; }
    result.mods |= bit;
    start = i + 1;
  }
  result.sym = wayland::key_from_name(keys[start..]);
  return result, result.sym != 0;
}

// Maps modifier names to independent bits for order-insensitive comparison.
fn modifier(name: const u8[:]) -> u8 {
  if utils::eq_ignore_ascii_case(name, "super") { return LOGO; }
  if utils::eq_ignore_ascii_case(name, "alt") { return ALT; }
  if utils::eq_ignore_ascii_case(name, "ctrl") { return CTRL; }
  if utils::eq_ignore_ascii_case(name, "shift") { return SHIFT; }
  return 0;
}
