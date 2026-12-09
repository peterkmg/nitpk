default:
    @just --list

check:
    goose format --check .
    goose-lit check . --config .litconfig

test:
    goose-lit tests --config .litconfig

test-references:
    python3 scripts/run-probe.py references

# Run the same client against the selected WAYLAND_DISPLAY.
test-display:
    python3 scripts/run-probe.py display

# Keep the generated protocol and debug map available for the debugger.
debug-build: (_build-probe ".lit/cache/xdg-configure" "-g")

_build-probe build *flags:
    mkdir -p {{quote(build)}}
    wayland-scanner client-header "$(pkg-config --variable=pkgdatadir wayland-protocols)/stable/xdg-shell/xdg-shell.xml" {{quote(build)}}/xdg-shell-client.h
    wayland-scanner private-code "$(pkg-config --variable=pkgdatadir wayland-protocols)/stable/xdg-shell/xdg-shell.xml" {{quote(build)}}/xdg-shell-protocol.c
    cp tests/xdg-configure/probe.goose tests/xdg-configure/probe.build tests/xdg-configure/bridge.c {{quote(build)}}/
    goose build {{flags}} {{quote(build)}}/probe.goose -o {{quote(build)}}/probe

# CPU-sample a Goose workload. Pass its entry path relative to the repository.
profile entry:
    @mkdir -p .lit
    goose-pprof record -o .lit/profile.gsprof {{quote(entry)}}
