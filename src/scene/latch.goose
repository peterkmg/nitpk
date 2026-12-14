// One visible surface at the output origin for full offscreen redraws.
namespace scene;

import src.core.dispatch;
import src.core.state;

// Immutable identity and placement. Each successful latch owns one private image reference.
struct Snapshot {
  surface: core::Handle = core::Handle {},
  commit: u64 = 0,
  image: core::Handle = core::Handle {},
  x: i32 = 0,
  y: i32 = 0,
}

// Captures the latest visible revision and pins its pixels independently of the surface.
//
// **Parameters**
//
// - `state` — Committed surfaces and private images.
// - `surface` — Selected generation, never a bare wire ID.
// - `last` — Last successfully submitted revision for this output.
//
// **Returns**
//
// A snapshot whose image the caller must release after the final use.
// An empty snapshot for absent, hidden, unchanged or unavailable content.
fn latch(state: core::State&, surface: core::Handle, last: const Snapshot&) -> Snapshot {
  guard core::is_surface_visible(state, surface) else { return Snapshot {}; }

  let current .= state.surfaces[surface.slot];
  if core::same_handle(last.surface, surface) && last.commit == current.commit_seq {
    return Snapshot {};
  }

  let next = Snapshot {
    surface: surface,
    commit: current.commit_seq,
    image: current.image,
    x: current.offset_x,
    y: current.offset_y,
  };

  guard core::retain_shm_image(state, next.image) else { return Snapshot {}; }
  return next;
}
