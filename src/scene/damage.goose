// Image-local repair regions in physical output pixels.
namespace scene;

import src.geom.geom;
import src.log.log;

// Zero revision requires a full redraw. Otherwise dirty owns all changes since revision.
struct History {
  revision: u64 = 0,
  dirty: geom::Region = geom::Region {},
}

// Discards pending damage after successful submission or loss of preservation.
//
// **Parameters**
//
// - `history` — One image's owned region.
// - `revision` — Accepted output revision, or zero to invalidate the image.
fn reset_history(history: History&, revision: u64) {
  geom::clear_region(history.dirty);
  history.revision = revision;
}

// Widens damage to a full redraw if a bounded region edit fails.
//
// **Parameters**
//
// - `history` — Destination image, including images still in flight.
// - `extent` — Physical output bounds at the origin.
// - `area` — Changed physical pixels.
// - `Edit` — Region operation with the signature of geom::apply_region_rect.
fn damage_rect<Edit>(history: History&, extent: geom::Rect, area: geom::Rect) {
  // revision 0 already forces a full redraw, so incremental damage is a no-op
  if history.revision == 0 { return; }

  let clipped = geom::intersect(area, extent);
  if clipped.width > 0 && !Edit(history.dirty, geom::RegionOp.Add, clipped) {
    log::debug("scene", "damage region overflow; widening to full redraw") {
      it.uint("rev", history.revision);
    };
    reset_history(history, 0);
  }
}

// Repairs both the exposed background and the new footprint of a layer.
//
// **Parameters**
//
// - `history` — Image awaiting repair.
// - `extent` — Physical output bounds at the origin.
// - `prev` — Prior visual bounds, empty on map.
// - `next` — New visual bounds, empty on unmap.
fn damage_move(history: History&, extent: geom::Rect, prev: geom::Rect, next: geom::Rect) {
  damage_rect(history, extent, prev, geom::apply_region_rect);
  damage_rect(history, extent, next, geom::apply_region_rect);
}
