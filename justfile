# Default to Clang for all Goose builds, tests, LLVM coverage, and libFuzzer (override with GOOSE_CC=gcc).
export GOOSE_CC := env("GOOSE_CC", "clang")

default:
    @just --list

# Format Goose and C sources with the project settings.
fmt:
    goosefmt format .
    find native -type f \( -name '*.c' -o -name '*.h' \) -exec clang-format -i {} +

lint:
    goosefmt lint src/compositor.goose src/cli/ src/geom/ src/io/ src/log/ src/render/ src/runtime/ src/scene/ src/wire/ src/core/ native/

lint-tests:
    goosefmt lint tests/unit/ tests/protocol/ tests/linux/ tests/common/os_fd.goose tests/common/vulkan.goose tests/common/submissions.goose tests/common/upload.goose tests/common/harness/ tests/common/live/ tests/probe_client/ tests/probe/ tests/vulkan/ tests/fuzz/ bench/motion/

# Run all Goose linters across src, native, lib, and tests.
lint-all: lint lint-tests

check: test-suites
    pkg-config --atleast-version=1.4 vulkan
    python3 -B -m unittest discover -s scripts -p 'test_*.py'
    python3 -B scripts/gen_wayland.py --check
    goosefmt format --check .
    find native -type f \( -name '*.c' -o -name '*.h' \) -exec clang-format --dry-run --Werror {} +
    goose check app.goose
    goose check tests/probe/probe.goose

# Build the nitpk compositor binary.
build: (_build-nitpk "build")

# Run nitpk's self-contained test suite (goosetest + live nitpk process tests).
test: test-suites test-nitpk

# Run live nitpk end-to-end socket, lifecycle, transport, and FD-leak checks.
test-nitpk:
    python3 scripts/run-probe.py nitpk

# Run the offscreen integration suite on a Vulkan 1.4 graphics device.
test-vulkan: _parent-protocol _shaders
    goosetest test --project . --target vulkan --no-coverage

# Exercise the Wayland swapchain under an isolated headless labwc output.
test-nested:
    python3 scripts/run-probe.py nested

# Secondary nested regression check under an isolated headless Jay virtual output.
test-nested-jay:
    python3 scripts/run-probe.py nested-jay

# Run the unit, protocol and Linux suites plus fuzz seed replay without requiring a GPU.
test-suites: _parent-protocol _shaders
    goosetest test --project . --target nitpk --no-coverage

# Generate goosetest coverage report at coverage/goose.json.
cov: _parent-protocol _shaders
    goosetest test --project . --target nitpk --coverage-output coverage/goose.json --coverage-strict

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
    python3 scripts/gen_wayland.py

# Embed raw SPIR-V in Goose without a runtime shader compiler.
_shaders:
    mkdir -p build
    glslc --target-env=vulkan1.3 -O src/render/shaders/quad.vert -o build/quad.vert.spv
    glslc --target-env=vulkan1.3 -O src/render/shaders/quad.frag -o build/quad.frag.spv

# Only the parent proxies need libwayland's interface descriptions.
_parent-protocol:
    mkdir -p build
    wayland-scanner client-header /usr/share/wayland-protocols/stable/xdg-shell/xdg-shell.xml build/xdg-shell-client.h
    wayland-scanner private-code /usr/share/wayland-protocols/stable/xdg-shell/xdg-shell.xml build/xdg-shell.c

_build-nitpk build *flags: _parent-protocol _shaders
    mkdir -p {{ quote(build) }}
    python3 scripts/gen_wayland.py
    goose build {{ flags }} app.goose -o {{ quote(build) }}/nitpk

_build-probe build *flags:
    mkdir -p {{ quote(build) }}
    goose build {{ flags }} tests/probe/probe.goose -o {{ quote(build) }}/probe

# CPU-sample a Goose workload. Pass its entry path relative to the repository.
profile entry:
    @mkdir -p build
    goose-pprof record -o build/profile.gsprof {{ quote(entry) }}

# List fuzz targets and their stable IDs.
fuzz-list:
    goosetest list --project . --target nitpk --suite fuzz

# Run each libFuzzer target for a bounded time, optionally filtering by stable ID.
fuzz seconds="3" filter="": _parent-protocol _shaders
    goosetest fuzz --project . --target nitpk --fuzz-engine libfuzzer --fuzz-time-seconds {{ quote(seconds) }} --filter {{ quote(filter) }}

# Run standardized Wayland benchmarks or safety checks (quick, 720p, 4k, nested, contend, safety).
bench preset="quick" *args: build
    python3 -B scripts/bench.py --preset {{ quote(preset) }} {{ args }}

# Run a rotated alternating A/B benchmark comparing two nitpk binaries.
bench-compare base new preset="720p" *args:
    python3 -B scripts/bench.py --preset {{ quote(preset) }} --compare {{ quote(base) }} {{ quote(new) }} {{ args }}
