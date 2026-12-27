// Coalesce title changes while the worker is busy and discard results for obsolete geometry.
namespace titles;

import os;

import .raster;
import libnit;
import src.config.model;

const TAG_TITLE: u64 = server::TAG_USER_BASE + 32;

struct Entry {
  key: Key = Key {},
  stamp: u64 = 0,
}

struct Cache {
  thread: i64 = -1,
  fd: i32 = -1,
  busy: bool = false,
  dirty: bool = false,
  frames: u64 = 0,
  metadata: u64 = 0,
  icon_revision: u64 = 0,
  scale: u32 = 0,
  cursor: i32 = -1,
  builds: u64 = 0,
  stale: u64 = 0,
  entries: Entry[>..] = [],
}

fn start(cache: Cache&, srv: server::Server&) -> bool {
  cache.fd = platform::wakeup_create();
  guard cache.fd >= 0 && reactor::add_user_fd(srv, cache.fd, platform::POLL_IN, TAG_TITLE) else {
    platform::close_fd(cache.fd);
    cache.fd = -1;
    return false;
  }

  qlimit<Job>(2);
  qlimit<Result>(1);
  cache.thread = thread_spawn(worker, cache.fd);
  return true;
}

fn stop(cache: Cache&) {
  if cache.thread < 0 { return; }
  let _ = qput(Job {});
  let _ = thread_wait(cache.thread);
  let _, _ = qpoll<Result>();
  platform::close_fd(cache.fd);
}

fn matches(a: const Key&, b: const Key&) -> bool {
  return a.top.same_handle(b.top)
    && a.scale == b.scale
    && a.width == b.width
    && a.icon_revision == b.icon_revision
    && a.text == b.text;
}

fn current(state: wayland::State&, top: ds::Handle, icon_revision: u64) -> Key {
  let surface = state.live_window_surface(top);
  let role = state.toplevels.live_slot(top);
  guard surface && role && surface.window.frame.outer.width > 0 else { return Key {}; }

  let width = (surface.window.geometry.width as i64) * state.output.scale120 / 120;
  return Key {
    top: top,
    width: min(width, MAX_WIDTH) as i32,
    scale: state.output.scale120 as i32,
    icon_revision: icon_revision,
    text: role.title,
  };
}

fn receive(cache: Cache&, state: wayland::State&, active: const config::Active&) {
  guard platform::wakeup_drain(cache.fd);
  let result, ok = qpoll<Result>();
  guard ok;

  cache.busy = false;
  cache.dirty = true;
  let key .= result.key;
  let wanted = current(state, key.top, active.icon_revision);
  if !matches(key, wanted) {
    cache.stale += 1;
    return;
  }

  let surface = state.live_window_surface(key.top);
  guard surface;
  let entry .= cache.entries[key.top.slot];
  entry.key = key;
  if result.height > 0 && state.set_caption(key.top, key.width, result.height, result.pixels) {
    cache.builds += 1;
    log::debug("titles", "published") {
      it.uint("build", cache.builds).int("bytes", result.pixels.len).int("ns", result.elapsed).flag(
        "ellipsis", result.ellipsis
      );
    };
  } else {
    log::warn("titles", "could not replace title strip");
  }
  entry.stamp = surface.window.frame.caption;
}

// Rotate through slots so a rapidly changing foreground title cannot starve the rest.
fn consider(cache: Cache&, state: wayland::State&, active: const config::Active&, top: ds::Handle, next: Key&) {
  let key = current(state, top, active.icon_revision);
  if !key.top.is_set() { return; }

  let surface = state.live_window_surface(top);
  guard surface;
  if key.width <= 0 || (key.text.len == 0 && active.settings.icon.bytes.len == 0) {
    let _ = state.set_caption(top, 0, 0, []);
    return;
  }

  while cache.entries.len <= top.slot { cache.entries.push(Entry {}); }
  let entry .= cache.entries[top.slot];
  if entry.stamp == surface.window.frame.caption && matches(entry.key, key) { return; }

  let ahead = top.slot > cache.cursor;
  let chosen_ahead = next.top.slot > cache.cursor;
  if !next.top.is_set() || (ahead && !chosen_ahead) || (ahead == chosen_ahead && top.slot < next.top.slot) {
    next = key;
  }
}

fn schedule(cache: Cache&, srv: server::Server&, state: wayland::State&, active: const config::Active&, metadata: u64) {
  if cache.busy { return; }
  if !cache.dirty
    && cache.frames == state.frame_rebuilds
    && cache.metadata == metadata
    && cache.scale == state.output.scale120
    && cache.icon_revision == active.icon_revision {
      return;
  }

  cache.dirty = false;
  cache.frames = state.frame_rebuilds;
  cache.metadata = metadata;
  cache.scale = state.output.scale120;
  cache.icon_revision = active.icon_revision;

  var next = Key {};
  state.visit_toplevels_top_down() {
    top => cache.consider(state, active, top, next)
  };
  if !next.top.is_set() { return; }

  if cache.thread < 0 && !cache.start(srv) {
    log::warn("titles", "could not start title worker");
    return;
  }
  cache.cursor = next.top.slot;
  cache.busy = qput(Job { key: next, icon: active.settings.icon });
}
