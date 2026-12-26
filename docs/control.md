# Controlling a running instance

Each server creates a Unix socket at `$XDG_RUNTIME_DIR/nitpk.<Wayland socket name>` and sets `NITPK_SOCKET` in its own environment. The startup log prints the path. Set the variable in a separate terminal to select the server explicitly. The client otherwise uses the runtime directory and `WAYLAND_DISPLAY`, defaulting to `wayland-nitpk` if that variable is absent.

For example, with `build/nitpk --socket wayland-demo --offscreen 1280x720` running, use these commands.

```sh
export NITPK_SOCKET="$XDG_RUNTIME_DIR/nitpk.wayland-demo"
build/nitpk msg schema
build/nitpk msg --json capabilities
build/nitpk msg --json list
build/nitpk msg --json subscribe
```

The last command prints an initial snapshot and streams one JSON object per line. Stop it with Ctrl+C. To focus the first listed window, use its current identity. The following example requires Python 3 and a mapped toplevel.

```sh
request=$(build/nitpk msg --json list | python3 -c '
import json, sys
snapshot = json.load(sys.stdin)
window = snapshot["windows"][0]
print(json.dumps({"command": "focus", "request_id": 2, "instance_id": snapshot["instance_id"],
                  "slot": window["slot"], "gen": window["gen"]}))')
build/nitpk msg --json "$request"
```

## Wire format v1

Connect with AF_UNIX and SOCK_SEQPACKET. Each packet contains one UTF-8 JSON object. No length prefix or newline is required. Requests permit up to 4,096 bytes and responses up to 65,536. Use positive integer request IDs through 9,007,199,254,740,991. Keys are unique and additional properties are rejected. Use integer literals for numeric fields. The [request schema](../nitpk/src/control/request.json) also ships in the CLI.

| Command | Additional request fields | Result |
|---|---|---|
| `capabilities` | None | Protocol version, supported commands and packet limits |
| `list` | None | Topmost-first mapped toplevels, titles, app IDs and logical surface rectangles |
| `focus` | `instance_id`, `slot`, `gen` | Focus the identified visible window without raising it |
| `subscribe` | None | Initial list and cursor, followed by notifications on this connection |

Every response includes `ok`, `request_id`, `instance_id`, `desktop_revision`, `event_seq` and `focus` (a slot and generation or null). Unparseable requests can have ID zero. A CLI command exits unsuccessfully on an error response. A rejected focus request also emits a focus notification to subscribers.

- `bad_request` and `request_too_large` indicate invalid input.
- `wrong_instance` and `stale_window` require a new snapshot. Never reuse IDs across a restart.
- `grab_active` means a popup, drag or held button prevented a focus command.
- `snapshot_too_large` means the complete list exceeded one packet. No partial list or subscription is installed.

## Ordering and recovery

Use a dedicated connection for subscriptions. The server registers the reader and captures its snapshot in the same dispatch turn. Read the next event at `event_seq + 1`. A `focus` event carries the initiating request ID and outcome even when the revision did not change. A `changed` event with ID zero invalidates the cached list after desktop or metadata changes. Multiple changes in one turn can share a notification. Refresh with `list` over a second connection and disregard events covered by that snapshot's cursor. A new request on a subscribed socket closes it.

The server accepts 16 peers. Both endpoints check the peer's effective user via SO_PEERCRED. The runtime directory must be private. No capture, input injection or unlock operation is exposed. Same-user programs are trusted to read window metadata and change focus. If a reader stops draining its kernel queue, the server disconnects it on the first failed nonblocking send. On EOF or a sequence gap, reconnect and subscribe again. No history is retained for replay.

Linux limits the socket pathname to 107 bytes. A Wayland path that fits without the control prefix can still exceed that limit with the prefix. In that case the server logs a warning and continues without the control endpoint. Choose a shorter socket name to enable control.

Run `just test-control` for the live offscreen regression check.
