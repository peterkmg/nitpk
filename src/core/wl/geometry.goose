// Resolve surface dimensions and damage before copying or publishing content.
namespace core;

// A state-only commit can reinterpret the existing private image.
fn commit_pixels(state: State&, surface: Surface&, kind: AttachmentKind) -> geom::Size {
  if kind == AttachmentKind.Replace {
    let buffer = live_slot(state.shm_buffers, surface.attachment.buffer);
    if buffer {
      return geom::Size {
        width: buffer.width,
        height: buffer.height
      };
    }
  } else if kind == AttachmentKind.Unchanged {
    let image = live_slot(state.shm_images, effective_prev_image(state, surface));
    if image {
      return geom::Size {
        width: image.width,
        height: image.height
      };
    }
  }

  return geom::Size {};
}

// Keep both request spaces intact until validation, offload and callback reservation succeed.
fn collect_damage(surface: Surface&, pixels: geom::Size, size: geom::Size, out: geom::Region&) -> bool {
  let bounds = geom::rect(0, 0, size.width, size.height);
  for i in surface.pending.damage.rect_count {
    let area = geom::intersect(geom::region_rect(surface.pending.damage, i), bounds);
    guard geom::apply_region_rect(out, geom::RegionOp.Add, area) else { return false; }
  }

  for i in surface.buffer_damage.rect_count {
    let area = geom::region_rect(surface.buffer_damage, i);
    let mapped = geom::buffer_damage_rect(surface.pending_mapping, pixels, area);
    guard geom::apply_region_rect(out, geom::RegionOp.Add, mapped) else { return false; }
  }

  return true;
}

// Computes the effective xdg geometry before publication against the combined surface-tree bounds.
//
// **Parameters**
//
// - `shell` - Role state with pending geometry.
// - `bounds` - Prospective combined bounding box of the root surface and its subsurfaces.
// - `first` - Whether this commit supplies the first image since role creation or unmap.
//
// **Returns**
//
// Effective geometry, with zero extent if the requested rectangle misses the combined surface tree.
fn effective_geometry(shell: XdgSurface&, bounds: geom::Rect, first: bool) -> geom::Rect {
  let area = shell.pending_geometry;
  if area.width == 0 {
    return bounds;
  }

  if !first && !shell.geometry_changed {
    return shell.current_geometry;
  }

  let clamped = geom::intersect(area, bounds);
  if clamped.width <= 0 || clamped.height <= 0 { return geom::Rect {}; }
  return clamped;
}

// Validates the final limits and geometry together before any callbacks or state are published.
//
// **Parameters**
//
// - `srv` — Server receiving protocol errors.
// - `tx` — Shared transmit byte pool.
// - `state` — Owner of the surface and role pools.
// - `call` — Commit request.
// - `size` gives the logical surface extent, or zero with no content.
//
// **Returns**
//
// Effective geometry and `true` for a valid revision.
// Empty geometry and `false` after a fatal size error.
fn validate_commit(
  srv: wire::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  size: geom::Size,
) -> geom::Rect, bool {
  // stale or roleless surfaces have no xdg limits or geometry to violate
  let surface = live_slot(state.surfaces, call.handle);
  guard surface else { return geom::Rect {}, true; }

  let shell = live_slot(state.xdg_surfaces, surface.xdg_surface);
  if !shell { return geom::Rect {}, true; }

  let top = live_slot(state.toplevels, shell.toplevel);
  if top {
    let limits = top.pending_limits;
    let valid_limits = (limits.maximum.width == 0 || limits.minimum.width <= limits.maximum.width)
      && (limits.maximum.height == 0 || limits.minimum.height <= limits.maximum.height);

    guard valid_limits else {
      wire::post_error(
        srv,
        tx,
        call.client_slot,
        top.object_id,
        xdg::TOPLEVEL_ERROR_INVALID_SIZE,
        "minimum size exceeds maximum size",
      );

      return geom::Rect {}, false;
    }
  }

  if size.width == 0 { return shell.pending_geometry, true; }

  let popup = live_slot(state.popups, shell.popup);
  if popup {
    let parent = live_slot(state.xdg_surfaces, popup.parent);
    guard parent else { return geom::Rect {}, false; }
    let mapped = live_slot(state.surfaces, parent.surface);
    guard mapped && same_handle(mapped.window.toplevel, popup.root) else {
      wire::post_error(srv, tx, call.client_slot, wm_error_target(state, surface.xdg_surface, shell.object_id),
        xdg::WM_BASE_ERROR_INVALID_POPUP_PARENT, "map the parent before its popup");
      return geom::Rect {}, false;
    }
  }

  let bounds = prospective_tree_bounds(state, call.handle, size);
  let geometry = effective_geometry(shell, bounds, !is_set(surface.image));
  guard geometry.width > 0 && geometry.height > 0 else {
    wire::post_error(
      srv,
      tx,
      call.client_slot,
      shell.object_id,
      xdg::SURFACE_ERROR_INVALID_SIZE,
      "window geometry outside surface",
    );

    return geom::Rect {}, false;
  }

  return geometry, true;
}
