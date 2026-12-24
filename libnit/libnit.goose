// Root entry point for the libnit Wayland compositor toolkit.
// Exports libnit's domain namespaces directly without an intermediate wrapper layer.
namespace libnit;

import src.backend.backend;
import src.backend.events;
import src.ds.handle;
import src.ds.handle_list;
import src.ds.slot_queue;
import src.geom.geom;
import src.log.level;
import src.log.log;
import src.platform.os;
import src.reactor.event_loop;
import src.reactor.scheduler;
import src.render.renderer;
import src.server.client;
import src.server.lifecycle;
import src.server.socket_name;
import src.wayland.desktop;
import src.wayland.desktop_ops;
import src.wayland.dispatch;
import src.wayland.seat.keyboard;
import src.wayland.seat.pointer;
import src.wayland.state;
import src.wayland.subsurface.scene;
import src.wayland.wl.output;
import src.wayland.xdg.interactive;
import src.wayland.xdg.toplevel;
