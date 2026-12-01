#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# MiSTerStation menu core: checks on the synthesis report that Quartus
# kept the memory clears and the arbiter's grant to them, and (ABI 1.5)
# the second port's arbiter (ALSA's reads) and the background's fetcher,
# and (ABI 1.6) the sprite fetcher's read requests and the ports' sprite
# arbiters. The simulations
# cannot see this: Verilator applies every register's initial value, while
# Quartus, with the project's ALLOW_POWER_UP_DONT_CARE, may choose another
# power-up value where it ignores one (it ignores those of
# "output reg x = 0" port declarations). A done flag powering up at 1 made
# the 2026-11-28 build drop the whole DDR3 clear: "done" from the start,
# 0 clocks, nothing written.
#
#   tools/check-kept.sh [map report]    (default output_files/menu.map.rpt)
#
# Fails when one of the registers below is listed as removed (stuck at a
# constant or without fanout). tools/build.sh and `just release-rbf` run it.
#
# Copyright (C) 2026 MiSTerStation contributors
set -euo pipefail
cd "$(dirname "$0")/.."
rpt=${1:-output_files/menu.map.rpt}
[ -s "$rpt" ] || { echo "check-kept: no $rpt: compile the core first" >&2; exit 1; }

# the registers that must stay: the DDR3 clear's done, write request and
# length, the SDRAM clear's done and word counter, the arbiter's grant; the
# second port's grant to ALSA and ALSA's ready toggle, the background
# fetcher's read request; the sprite fetcher's read requests and both
# ports' grants to it
regs='mst_ddr_clear:ddr_clear\|(done|done_r|ddr_we|we_r|cycles|cyc_r)|mst_sdram_clear:sdram_clear\|(done|done_r|waddr)|mst_ddr_arb:ddr_arb\|sel_b|mst_ram2_arb:ram2_arb\|(sel|rdy_t)|mst_bg_fetch:bg_fetch\|rd_r|mst_spr_fetch:spr_fetch\|(rd1_r|rd2_r)|mst_spr_arb:arb[12]\|sel_b'
if bad=$(grep -E "^; [^;]*($regs)[][ 0-9.,]*;[^;]*(Stuck at|Lost fanout)" "$rpt"); then
	echo "check-kept: Quartus removed registers of the memory clears ($rpt):" >&2
	echo "$bad" | sed 's/  */ /g' >&2
	exit 1
fi
# and the instances themselves are there
for inst in 'mst_ddr_clear:ddr_clear' 'mst_sdram_clear:sdram_clear' 'mst_ddr_arb:ddr_arb' 'mst_ram2_arb:ram2_arb' \
            'mst_compositor:compositor|mst_bg_fetch:bg_fetch' 'mst_compositor:compositor|mst_spr_fetch:spr_fetch' \
            'mst_compositor:compositor|mst_spr_layer:layer_spr'; do
	grep -q "emu:emu|$inst" "$rpt" || { echo "check-kept: no $inst in $rpt" >&2; exit 1; }
done
echo "check-kept: the memory clears, the second port and the sprite layer are in the netlist"
