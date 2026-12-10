# Directory Update Log

## 2026-12-10
* **Update**: [The rasterizer (P0 to P3, core 2.2)](rasterizer.md) section 11 (new): the hang of two band ends in a row (MiSTerStation's NeoGeo runs on the board, the state a diagnostic build caught, the cause between the pixel pipeline's `mark` and the write-out's start, the bench's frames with empty bands), the fix in `mst_rast_pix`, the routing FIFO's bound in `mst_rast_arb` (`A_MAX`), the watchdog (status state bit 1), the bench's new knobs and the model's `empty-tail` scene, the build and the board; section 2's status table: state bit 1.

## 2026-12-09
* **Update**: [The rasterizer (P0 to P3, core 2.2)](rasterizer.md) section 10 (new): the underrun events (what they record, what they showed on the board: the compositor's commands behind the rasterizer's bursts, a fetcher a line behind), the rasterizer held on a port while that port's scanout is short of lines (`b_stop`, the fetchers' `tight`), the bench's share of such clocks, the build (seed 3, every clock met, 19,514 ALMs) and the board (no underrun line outside art-book-next in either binary, art-book-next's gone too, the overlap's fps within 4 % but carbon-batocera's spread); section 3's ports.
* **Update**: [Compositor descriptor ABI](compositor-abi.md) core 2.2 (`0x00020002`): the status block's underrun events (112 bytes): their count at 0x128 and the last four at 0x130, each a run of late lines (first line, length, the layers shown and late, the frame, the line fetched and the fetch state, both ports' longest wait for data, the half page, the rasterizer drawing); [Compositor menu core design](design.md): the status writes and the events in the frame's steps.

## 2026-12-08
* **Update**: [The rasterizer (P0 to P3)](rasterizer.md) section 9 (new): the 2.0 core without the sprite layer (P4: 90 RAM blocks and 14 DSP blocks freed, 420 of 553 RAM blocks), the AFFINE op and `mst_rast_aff` (P3: turned textured triangles from a row table, a 2D texel cache of 128 tiles of 16 x 8 in four parity banks, the band walked in column chunks; the bench's `turned-big`, Hypermax's large turned pictures, 19.6 -> 15.0 ms; every bench pixel against the model), the build (492 of 553 RAM blocks, seed 3 meets every clock: the qsf's seed now) and the board (every scene's CRC, `turned` 9.6 ms, `turned-big` 15.3 ms); [Compositor descriptor ABI](compositor-abi.md): core 2.0 (no sprite layer, the table's sprite words ignored, status `0x00020000`) and 2.1 (`0x00020001`, the turned triangles).

## 2026-12-07
* **Update**: [The rasterizer prototype (P0)](rasterizer.md): the rate cap (P2): the control block's `flags` bits 15:8 (4,267 / n MB/s a port, a debt in `mst_rast_arb`), the bench's capped frames, the build (seed 1 meets timing, the qsf's seed now), the board's sweep under the 1080p page (uncapped 1 to 6 underrun lines alone and 811 to 1,075 with the ARM's `memcpy`, cap 12 none).
* **Update**: [The rasterizer prototype (P0)](rasterizer.md): up to 256 quads a frame; section 6, the build with layer 2 (resources, the seeds' timing, what was registered on the ports, in the arbiters and in three of layer 2's files); section 7, the board's re-run on the merged core (every frame bit-exact, the same times); section 8, the files the rasterizer changes.
* **Update**: [Compositor menu core design](design.md): a slot's line counter counts a burst from its request, the ports' register stages (`mst_port_reg`).

## 2026-12-05
* **Creation**: [The rasterizer prototype (P0)](rasterizer.md): the textured-quad rasterizer's prototype (ABI 1.8-draft): what it draws, the control block, descriptor and status, the modules and the ports beside the compositor, the arithmetic without DSP blocks, the model's exactness against MiSTerStation's software renderer, the bench, the build, the board's measurements (132 Mpx/s on blended bilinear quads, carbon-batocera's half-size frame in 17 ms, no underrun with a half-size page, bit-exact), and how it sits beside layer 2.
* **Update**: [Compositor descriptor ABI](compositor-abi.md) version 1.7: layer 2, the background's twin composed right over it, its descriptor at `0x200` behind the header's flag bit 2, state bit 15, the order of the layers.
* **Update**: [Compositor menu core design](design.md): section 16, the second picture layer (ABI 1.7): the changes, the choices (the background's twin, a descriptor beside the table behind a flag, the second port behind the background), the bandwidth, the model's and the bench's checks, the build (fitter seed 3) and its timing.

## 2026-12-01
* **Update**: [Compositor menu core design](design.md): stage C, the sprite layer (ABI 1.6, section 15): the choices (spans at scanout, the row cache as the non-blocking texture cache, the sampler shared with the background, burst merging in the fetcher, both ports' spare under one cap, 16-bit and palettized formats), the bandwidth, the bench's scenarios, the build against 1.5, what MiSTerStation must do, what stays for stage D, the board test; the new modules in section 4.
* **Update**: [Compositor descriptor ABI](compositor-abi.md) version 1.6: the sprite block (`spr_list`, `spr_ctrl` at 0x018 and 0x01C), the sprite descriptor, ARGB4444 and palettized formats, the spans and walker rules, the order under the UI, state bits 13 and 14.
* **Update**: [Compositor menu core design](design.md): the ABI 1.5 bitstream (seed 1, 4 processors), its resources and timing against 1.4, all clocks met; what stage B leaves for stage C's sprite layer (section 14).

## 2026-11-29
* **Update**: [Compositor menu core design](design.md): stage B's first part (ABI 1.5): `ram2` handed to the core under `MISTER_COMPOSITOR` (section 3, item 5), the second port's arbiter with ALSA first and the background's fetcher (section 4, "The second port"), the bilinear background's pixel path, the budgets with two ports, the bench's second port, ALSA model and new scenarios, the build, and in section 14 what MiSTerStation must do and what to test on the board.
* **Update**: [Compositor descriptor ABI](compositor-abi.md) version 1.5: `BILINEAR` (bit 9 of the background's `ctrl`), the bilinear background's formulas, the background read through a second port (853 MB/s each).
* **Update**: [Compositor menu core design](design.md) "Build results": the ABI 1.4 bitstream (seed 1), its resources and timing, all clocks met.
* **Update**: [Compositor descriptor ABI](compositor-abi.md) version 1.4: layers may lie in the cores' DDR3 too (`0x21801000` - `0x3FFFFFFF`), for MiSTerStation's camera pages drawn ahead; written there only once the core's clear is done (state bit 11).

## 2026-11-28
* **Update**: [Compositor menu core design](design.md): the first build of the memory clears failed on the board (DDR3 "done" after 0 clocks, nothing cleared: Quartus had removed the clear, a done register powering up at 1 under the project's power-up don't care); the fix (power-up values in the module body, `tools/check-kept.sh` on the synthesis report, a bench run without a reset), the rebuilt core with fitter seed 1 and its resources and timing.
* **Update**: [Compositor menu core design](design.md): the memory clears at the core's load (section 4, "Memory clears"; section 13 with the board tests): the SDRAM's first 32 MiB and the DDR3 from `0x24000000` to `0x3FFFFFFF` cleared once at full speed whatever Main shows, the slow clear and its framebuffer pause removed, the arbiter's write bursts, the benches (DDR3 clear, SDRAM probe and clear, the compositor under the clear), the build's resources and timing.
* **Update**: [Compositor descriptor ABI](compositor-abi.md) version 1.3: state bits 11 (DDR3 cleared) and 12 (SDRAM cleared), the DDR3 clear's length at `0x124`.
* **Update**: [Checks, CI and core releases](ci.md): `just clear`, the benches' times, the budget.

## 2026-11-16
* **Creation**: [Checks, CI and core releases](ci.md): the justfile recipes, the pull-request workflow (no Quartus), its minutes within GitHub Free, the release of a core compiled on the PC (`just release-rbf`, `just publish-rbf`).
* **Update**: [Compositor menu core design](design.md): the fixes of the 2026-11-16 review (section 12, with what to test on the board): line slots found by tag (any vertical shrink), one readiness per layer, the DDR clearing's arbiter, 8 bpp framebuffers, `FB_EN` read back, layers bounded to the regions and line bursts spaced, `seq` re-read after the burst, the checksum of the frame that just ended; the benches added, the build and its HDMI timing at 148.5, 185.2 and 209.3 MHz, the board tools' region.
* **Update**: [Compositor descriptor ABI](compositor-abi.md) version 1.2: layers must lie in `0x21801000` - `0x23FFFFFF` (state bits 8 - 10), 8 bpp framebuffers under `FOLLOW_LFB`, the tools' region, a 40-byte status block, per-layer underruns.
* **Update**: [Following Menu_MiSTer's releases](upstream.md): the merge runs in a temporary worktree (a dry run changes nothing), line endings kept byte for byte.
* **Creation**: [Following Menu_MiSTer's releases](upstream.md): the fork's history continues upstream's, the weekly workflow (issue per release, pull request on a clean merge), the token, the checks before merging.

## 2026-11-15
* **Update**: [Compositor menu core design](design.md) 10.1: the CRC-32 checksum confirmed on the board (MATCH, non-zero, for the cases that gave 0 with ABI 1.0).
* **Update**: [Compositor menu core design](design.md): the frame checksum is a CRC-32 (fixed, 10.1), the model and testbench checks of it (ten scenarios), build results of the rebuilt core (HDMI clock +0.357 ns, `clk_mem` +0.361 ns, all clocks met with seed 1).
* **Update**: [Compositor descriptor ABI](compositor-abi.md) version 1.1: the status checksum at 0x120 is zlib's CRC-32 of the frame as RGB24 (1.0's rotate-xor cancelled on repeated lines).
* **Update**: [Compositor menu core design](design.md) "Board test of the second design": steps 1 - 9 passed on the DE10-Nano (no lines, identical UI at 1920x1080 and 960x540, MATCH, no underrun, no audio drop), the checksum's cancellation on repeated rows, the status block left by the core.

## 2026-11-14
* **Update**: [Compositor menu core design](design.md) rewritten for the second design: composition after the scaler at the HDMI output, the two clocks, measured DDR budgets (compositor and `ascal`), port priorities, the frame checksum, the board test plan.
* **Update**: [Compositor descriptor ABI](compositor-abi.md): output in HDMI pixels, base = the scaler's picture, status after the HDMI vertical sync, status checksum at 0x120.
* **Update**: [Compositor menu core design](design.md) "Board test": what works on the DE10-Nano, the moving lines and audio stutter caused by `ascal`'s input at 1080p, and the options (composing after `ascal` first).
* **Update**: [Compositor menu core design](design.md): 133.33 MHz video clock (2020x1100, output up to 1920x1080), the clock-domain constraints, simulation and build results.
* **Update**: [Compositor descriptor ABI](compositor-abi.md): the output is at most 1920x1080.
* **Creation**: [Compositor descriptor ABI](compositor-abi.md): version 1.0 of the table, the status block, the pixel formulas.
* **Creation**: [Compositor menu core design](design.md): base, the `sys` change, architecture, budgets, verification, answers to the study's open questions, step 3's needs.
