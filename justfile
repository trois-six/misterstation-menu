# MiSTerStation menu core: checks and release packaging (just 1.40 or
# newer; Debian package `just`). `just` lists the recipes. The CI
# workflow (.github/workflows/ci.yml) calls these same recipes. See
# docs/ci.md.
#
# The core itself (Quartus) is never built here: it is compiled on the
# maintainer's PC (README.md, "Building"); `just release-rbf` only checks and
# packages that build.

set shell := ["bash", "-euo", "pipefail", "-c"]

[doc("List the recipes")]
default:
    @just --list --unsorted

[doc("Documentation conformance (OKF v0.2 frontmatter, index, links)")]
docs:
    python3 scripts/check-docs.py

[doc("Everything CI runs on a pull request that changes more than docs")]
ci: docs model lint arb clear sim sim-stress raster tools

# With AddressSanitizer and UndefinedBehaviorSanitizer, warnings denied.
[doc("C reference model checks")]
model:
    make -C model test BUILD=../build/model-san CFLAGS="-O2 -std=c99 -Wall -Wextra -Werror -fsanitize=address,undefined -fno-sanitize-recover=all"

[doc("Verilator lint of the compositor and the DDR arbiter")]
lint:
    make -C sim lint

# The verdict is read from the output: the testbench prints FAILED or
# PASSED and the make target's status does not follow it.
[doc("DDR port arbiter testbench (Icarus Verilog)")]
arb:
    mkdir -p build
    make -C sim arb | tee build/arb.log
    grep -q '^PASSED' build/arb.log

# Both benches print PASSED or FAILED; the make target fails on FAILED.
[doc("Memory clear testbenches: DDR3 clear through the arbiter, SDRAM probe and clear (Verilator)")]
clear:
    make -C sim clear

[doc("Compositor testbench: the RTL against the C model, under the DDR3 clear (Verilator)")]
sim:
    make -C sim

[doc("Compositor testbench with the DDR under stress (latency, busy, gaps)")]
sim-stress: sim
    MST_BUSY=40 MST_GAP=20 MST_LAT=200 make -C sim run

[doc("Rasterizer testbench: the RTL against the C model, under port waits and primary masters (Verilator)")]
raster:
    make -C sim raster

[doc("Rasterizer testbench: the throughput scenes on a DDR without waits")]
raster-fast: raster
    MST_FAST=1 build/sim/raster/Vtb_raster_top

[doc("Board tools, cross-built for the DE10-Nano with zig (python-zig)")]
tools:
    make -C tools

# --- Release of a core built on the PC ----------------------------------

# Checks the PC's build in output_files/ (newer than every source of the
# core, timing met: no negative slack in any corner of menu.sta.summary,
# the memory clears kept by synthesis: tools/check-kept.sh),
# then writes dist/misterstation-menu.rbf and its .sha256, the files
# MiSTerStation's release workflow downloads.
[doc("Check and package the locally built core (output_files/menu.rbf) in dist/")]
release-rbf:
    #!/usr/bin/env bash
    set -euo pipefail
    rbf=output_files/menu.rbf
    sta=output_files/menu.sta.summary
    for f in "$rbf" "$sta"; do
      [ -s "$f" ] || { echo "no $f: compile the core first (tools/build.sh)" >&2; exit 1; }
    done
    stale=$(find menu.sv menu.qsf files.qip rtl sys -newer "$rbf" -type f | head -5)
    if [ -n "$stale" ]; then
      echo "$rbf is older than:" >&2; echo "$stale" >&2; exit 1
    fi
    if awk '/^Slack/ && $3 < 0 { bad = 1; print prev; print } { prev = $0 } END { exit !bad }' "$sta"; then
      echo "timing not met (negative slack above): not packaged" >&2; exit 1
    fi
    echo "worst slack: $(awk '/^Slack/ { print $3 }' "$sta" | sort -g | head -1) ns"
    tools/check-kept.sh
    mkdir -p dist
    cp "$rbf" dist/misterstation-menu.rbf
    (cd dist && sha256sum misterstation-menu.rbf > misterstation-menu.rbf.sha256)
    ls -l dist/

# A draft release of this repository holding the packaged core (gh CLI,
# logged in); published by hand after a board test. MiSTerStation's
# release workflow takes the latest release's core.
[doc("Draft GitHub release `tag` with the packaged core (after release-rbf)")]
publish-rbf tag: release-rbf
    gh release create {{tag}} --draft --title "{{tag}}" --target "$(git rev-parse HEAD)" --notes "Menu core of MiSTerStation, built from $(git rev-parse --short HEAD)." dist/misterstation-menu.rbf dist/misterstation-menu.rbf.sha256
