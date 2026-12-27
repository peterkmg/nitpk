# Default to Clang for all Goose builds, tests, LLVM coverage, and libFuzzer (override with GOOSE_CC=gcc).
export GOOSE_CC := env("GOOSE_CC", "clang")

default:
    @just --list

# Format Goose and C sources across libnit and nitpk.
fmt:
    goosefmt format libnit nitpk
    find libnit/native nitpk/native -type f \( -name '*.c' -o -name '*.h' \) -exec clang-format -i {} +

lint:
    goosefmt lint libnit/libnit.goose libnit/src/platform/ libnit/src/ds/ libnit/src/geom/ libnit/src/io/ libnit/src/log/ libnit/src/wire/ libnit/src/server/ libnit/src/reactor/ libnit/src/wayland/ libnit/src/scene/ libnit/src/backend/ libnit/src/render/ libnit/native/
    goosefmt lint nitpk/nitpk.goose nitpk/src/ nitpk/native/

lint-tests:
    goosefmt lint libnit/tests/unit/ libnit/tests/protocol/ libnit/tests/linux/ libnit/tests/common/os_fd.goose libnit/tests/common/vulkan.goose libnit/tests/common/submissions.goose libnit/tests/common/upload.goose libnit/tests/common/default_wayland.goose libnit/tests/common/default_reactor.goose libnit/tests/common/default_nested.goose libnit/tests/common/harness/ libnit/tests/common/live/ libnit/tests/probe_client/ libnit/tests/probe/ libnit/tests/kms/ libnit/tests/vulkan/ libnit/tests/fuzz/
    goosefmt lint nitpk/tests/

# Run all Goose linters across libnit, native bindings, nitpk, and tests.
lint-all: lint lint-tests

check: test-suites
    pkg-config --atleast-version=1.4 vulkan
    python3 -B -m unittest discover -s scripts -p 'test_*.py'
    python3 -B -m unittest discover -s libnit/scripts -p 'test_*.py'
    python3 -B libnit/scripts/gen_wayland.py --check
    goosefmt format --check libnit nitpk
    find libnit/native nitpk/native -type f \( -name '*.c' -o -name '*.h' \) -exec clang-format --dry-run --Werror {} +
    goose check libnit/libnit.goose
    goose check nitpk/nitpk.goose
    goose check libnit/tests/probe/probe.goose
    goose check libnit/tests/kms/atomic_probe.goose

# Build only. Running the probe changes the selected output and requires a dedicated session.
build-kms-probe:
    pkg-config --exists libseat libdrm
    mkdir -p build
    goose build libnit/tests/kms/atomic_probe.goose -o build/kms

# Build the nitpk compositor binary.
build: (_build-nitpk "build")

# Run nitpk's self-contained test suite (goosetest across libnit + nitpk + live nitpk process tests).
test: test-suites test-nitpk

# Run live nitpk end-to-end socket, lifecycle, transport, and FD-leak checks.
test-nitpk:
    python3 scripts/run-probe.py nitpk

# Run the offscreen integration suite on a Vulkan 1.4 graphics device.
test-vulkan: _parent-protocol _shaders
    goosetest test --project libnit --target vulkan --no-coverage

# Exercise the optional linear DMA-BUF importer with an independent Vulkan producer.
test-dmabuf: build
    python3 -B scripts/check_dmabuf.py

# Exercise control subscriptions with healthy, stalled and reconnected clients.
test-control: build
    python3 -B scripts/check_control.py build/nitpk

# Compare every shipped registry with the public matrix and check bind and request gates.
test-globals: build
    python3 -B scripts/check_globals.py build/nitpk

# Exercise the Wayland swapchain under an isolated headless labwc output.
test-nested:
    python3 scripts/run-probe.py nested

# Secondary nested regression check under an isolated headless Jay virtual output.
test-nested-jay:
    python3 scripts/run-probe.py nested-jay

# Run the unit, protocol and Linux suites plus fuzz seed replay without requiring a GPU.
test-suites: _parent-protocol _shaders
    goosetest test --project libnit --target libnit --no-coverage
    goosetest test --project nitpk --target nitpk --no-coverage

# Generate goosetest coverage reports separated by owner.
cov: _parent-protocol _shaders
    goosetest test --project libnit --target libnit --coverage-output coverage/libnit/goose.json --coverage-strict
    goosetest test --project nitpk --target nitpk --coverage-output coverage/nitpk/goose.json --coverage-strict

# Run configure and paced SHM probes against isolated Jay, labwc and Hyprland.
test-references:
    python3 scripts/run-probe.py references

# Extra: run the xdg-configure probe against a selected WAYLAND_DISPLAY.
test-display:
    python3 scripts/run-probe.py display

# Run the fixed SHM workload on a selected WAYLAND_DISPLAY.
motion count="8": (_build-probe "build/motion")
    build/motion/probe motion {{ quote(count) }}

# Build the reference probe with debug information.
debug-build: (_build-probe "build/probe" "-g")

# Regenerate Goose Wayland protocol bindings from upstream XML.
gen-proto:
    python3 libnit/scripts/gen_wayland.py

_shaders:
    mkdir -p build
    [ build/quad.vert.spv -nt libnit/src/render/shaders/quad.vert ] || glslc --target-env=vulkan1.3 -O libnit/src/render/shaders/quad.vert -o build/quad.vert.spv
    [ build/effect.frag.spv -nt libnit/src/render/shaders/effect.frag ] || glslc --target-env=vulkan1.3 -O libnit/src/render/shaders/effect.frag -o build/effect.frag.spv
    [ build/quad.frag.spv -nt libnit/src/render/shaders/quad.frag ] || glslc --target-env=vulkan1.3 -O libnit/src/render/shaders/quad.frag -o build/quad.frag.spv

# Validate the parent proxies against the installed scanner and XML even after restoring a build cache.
_parent-protocol:
    #!/bin/sh
    set -eu
    mkdir -p build
    xml=/usr/share/wayland-protocols/stable/xdg-shell/xdg-shell.xml
    tmp=$(mktemp -d build/xdg-shell.XXXXXXXX)
    trap 'rm -rf "$tmp"' EXIT

    wayland-scanner client-header "$xml" "$tmp/xdg-shell-client.h"
    wayland-scanner private-code "$xml" "$tmp/xdg-shell.c"

    for file in xdg-shell-client.h xdg-shell.c; do
        cmp -s "$tmp/$file" "build/$file" || mv "$tmp/$file" "build/$file"
    done

_build-nitpk build *flags: _parent-protocol _shaders
    mkdir -p {{ quote(build) }}
    python3 libnit/scripts/gen_wayland.py
    goose build {{ flags }} nitpk/nitpk.goose -o {{ quote(build) }}/nitpk

_build-probe build *flags:
    mkdir -p {{ quote(build) }}
    goose build {{ flags }} libnit/tests/probe/probe.goose -o {{ quote(build) }}/probe

# CPU-sample a Goose workload. Pass its entry path relative to the repository.
profile entry:
    @mkdir -p build
    goose-pprof record -o build/profile.gsprof {{ quote(entry) }}

# List fuzz targets and their stable IDs across both libnit and nitpk.
fuzz-list:
    goosetest list --project libnit --target libnit --suite fuzz
    goosetest list --project nitpk --target nitpk --suite fuzz

# Run each libFuzzer target for a bounded time, optionally filtering by stable ID.
fuzz seconds="3" filter="": _parent-protocol _shaders
    goosetest fuzz --project libnit --target libnit --fuzz-engine libfuzzer --fuzz-time-seconds {{ quote(seconds) }} --filter {{ quote(filter) }}
    goosetest fuzz --project nitpk --target nitpk --fuzz-engine libfuzzer --fuzz-time-seconds {{ quote(seconds) }} --filter {{ quote(filter) }}

# Run standardized Wayland benchmarks or safety checks (quick, 720p, 4k, nested, contend, safety).
bench preset="quick" *args: build
    python3 -B scripts/bench.py --preset {{ quote(preset) }} {{ args }}

# Run a rotated alternating A/B benchmark comparing two nitpk binaries.
bench-compare base new preset="720p" *args:
    python3 -B scripts/bench.py --preset {{ quote(preset) }} --compare {{ quote(base) }} {{ quote(new) }} {{ args }}
