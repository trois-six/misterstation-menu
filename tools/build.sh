#!/bin/bash
# SPDX-License-Identifier: GPL-2.0-or-later
#
# MiSTerStation menu core: builds the core (Quartus Prime Lite 17.0.2,
# about 8 minutes) into output_files/menu.rbf, then analyses the HDMI
# clock domain at Main's mode clocks (tools/sta-hdmi.tcl) and keeps the
# timing summary next to the bitstream (output_files/menu.timing.txt,
# with the bitstream's MD5), and checks on the synthesis report that the
# memory clears were kept (tools/check-kept.sh; the script fails if not).
#
#   tools/build.sh            quartus_sh and quartus_sta from PATH, or
#                             from $QUARTUS_ROOTDIR/bin; QUARTUS_THREADS=n
#                             limits Quartus to n processors (menu.qsf
#                             says ALL) for this build only
#
# Quartus Lite rewrites LAST_QUARTUS_VERSION in menu.qsf ("Lite Edition",
# with an LF line end in a CRLF file): the file is restored afterwards so
# that it stays as upstream has it.
#
# Copyright (C) 2026 MiSTerStation contributors
set -euo pipefail
cd "$(dirname "$0")/.."

bin=${QUARTUS_ROOTDIR:+$QUARTUS_ROOTDIR/bin/}
qsf=$(mktemp)
# -p: a restored file keeps its date, or `just release-rbf` would find the
# bitstream older than its sources
cp -p menu.qsf "$qsf"
trap 'cp -p "$qsf" menu.qsf; rm -f "$qsf"' EXIT
if [ -n "${QUARTUS_THREADS:-}" ]; then
	sed -i "s/NUM_PARALLEL_PROCESSORS ALL/NUM_PARALLEL_PROCESSORS $QUARTUS_THREADS/" menu.qsf
fi

"${bin}quartus_sh" --flow compile menu
# back to menu.qsf as committed before the analysis: quartus_sta 17.0.2
# crashes at its exit (segment violation) with NUM_PARALLEL_PROCESSORS 4
cp -p "$qsf" menu.qsf
"${bin}quartus_sta" -t tools/sta-hdmi.tcl | grep '^HDMI clock' > output_files/hdmi.txt

{
	echo "menu.rbf md5 $(md5sum < output_files/menu.rbf | cut -d' ' -f1), built $(date -u +%Y-%m-%dT%H:%M:%SZ) from $(git rev-parse --short HEAD)$(git diff --quiet HEAD -- . ':(exclude)output_files' || echo ' (modified)')"
	echo
	sed -n '/; Fmax Summary/,/^$/p;/; Setup Summary/,/^$/p;/; Hold Summary/,/^$/p;/; Recovery Summary/,/^$/p;/; Removal Summary/,/^$/p' output_files/menu.sta.rpt
	cat output_files/hdmi.txt
	echo
	sed -n '/; Fitter Summary/,/^$/p' output_files/menu.fit.rpt
} > output_files/menu.timing.txt
cat output_files/menu.timing.txt
tools/check-kept.sh
