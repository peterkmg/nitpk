// Resolve surface dimensions and damage before copying or publishing content.
namespace wayland;

// A buffer destroyed after attach leaves the previous content in place.
fn resolve_attachment(state: State&, attachment: Attachment&) -> ShmBuffer? {
  guard attachment.kind == AttachmentKind.Replace else { return null; }

  let buffer = state.shm_buffers.live_slot(attachment.buffer);
  if !buffer { attachment.kind = AttachmentKind.Unchanged; }
  return buffer;
}

// A state-only commit can reinterpret the existing private image.
fn commit_pixels(state: State&, surface: Surface&, kind: AttachmentKind, buffer: const ShmBuffer?) -> geom::Size {
  if buffer {
    return geom::Size { width: buffer.width, height: buffer.height };
  }

  if kind == AttachmentKind.Unchanged {
    let image = state.shm_images.live_slot(state.effective_prev_image(surface));
    if image {
      return geom::Size { width: image.width, height: image.height };
    }
  }

  return geom::Size {};
}

// Keep both request spaces intact until validation, offload and callback reservation succeed.
fn collect_damage(surface: Surface&, pixels: geom::Size, size: geom::Size, out: geom::Region&) -> bool {
  let bounds = geom::Rect { width: size.width, height: size.height };
  for i in surface.pending.damage.rect_count {
    let area = surface.pending.damage.region_rect(i).intersect(bounds);
    guard out.apply_region_rect(geom::RegionOp.Add, area) else { return false; }
  }

  for i in surface.buffer_damage.rect_count {
    let area = surface.buffer_damage.region_rect(i);
    let mapped = surface.pending_mapping.buffer_damage_rect(pixels, area);
    guard out.apply_region_rect(geom::RegionOp.Add, mapped) else { return false; }
  }

  return true;
}

// Unchanged explicit geometry stays fixed across commits even if the child tree changes.
fn effective_geometry(
  state: State&,
  shell: const XdgSurface&,
  surface: const Surface&,
  size: geom::Size
) -> geom::Rect {
  let area = shell.pending_geometry;
  if area.width != 0 && surface.image.is_set() && !shell.geometry_changed { return shell.current_geometry; }

  let bounds = if state.subsurfaces.live == 0 {
    geom::Rect { width: size.width, height: size.height }
  } else {
    state.prospective_tree_bounds(surface, size)
  };
  if area.width == 0 { return bounds; }

  let clamped = area.intersect(bounds);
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
// - `surface` is the live target of the commit.
// - `size` gives the logical surface extent, or zero with no content.
//
// **Returns**
//
// Effective geometry and `true` for a valid revision.
// Empty geometry and `false` after a fatal size error.
fn validate_commit(
  srv: server::Server&,
  tx: slice_pool<u8>&,
  state: State&,
  call: Call,
  surface: const Surface&,
  size: geom::Size,
) -> geom::Rect, bool {
  // roleless surfaces have no xdg limits or geometry to violate
  let shell = state.xdg_surfaces.live_slot(surface.xdg_surface);
  if !shell { return geom::Rect {}, true; }

  let top = state.toplevels.live_slot(shell.toplevel);
  if top {
    let limits = top.pending_limits;
    let valid_limits = (limits.maximum.width == 0 || limits.minimum.width <= limits.maximum.width)
      && (limits.maximum.height == 0 || limits.minimum.height <= limits.maximum.height);

    guard valid_limits else {
      srv.post_error(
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

  let popup = state.popups.live_slot(shell.popup);
  if popup {
    let parent = state.xdg_surfaces.live_slot(popup.parent);
    guard parent else { return geom::Rect {}, false; }

    let mapped = state.surfaces.live_slot(parent.surface);
    guard mapped && mapped.window.toplevel.same_handle(popup.root) else {
      srv.post_error(
        tx,
        call.client_slot,
        state.wm_error_target(surface.xdg_surface, shell.object_id),
        xdg::WM_BASE_ERROR_INVALID_POPUP_PARENT,
        "map the parent before its popup"
      );

      return geom::Rect {}, false;
    }
  }

  let geometry = state.effective_geometry(shell, surface, size);
  guard geometry.width > 0 && geometry.height > 0 else {
    srv.post_error(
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
