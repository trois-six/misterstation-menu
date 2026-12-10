---
type: Architecture
title: The rasterizer (P0 to P3, core 2.2)
description: "The textured-quad rasterizer in the menu core (P0, P2's rate cap, the 2.0 core without the sprite layer, P3's turned triangles): what it draws (axis-aligned quads, solid or textured, nearest or bilinear, tinted, blended source-over or copied) into a 960x540 page from a command list in DDR, band by band on chip, its control block, command descriptor and status (ABI 1.8-draft), its modules, ports and arbitration beside the compositor, the DSP-free arithmetic, the reference model and its exactness against MiSTerStation's software renderer, the bench, the build's resources and timing, the board measurements, how it sits beside layer 2, and the 2.2 core's underrun events and the rasterizer's hold while the scanout is short of lines."
tags: [architecture, rasterizer, gpu, compositor, mister, fpga, abi, bandwidth, de10-nano]
status: draft
generated: { by: claude-code/claude-opus-5-5, at: 2026-12-09T22:00:00Z }
sources:
  - { id: study, resource: "https://github.com/trois-six/misterstation/blob/raster-study/docs/research/mister-fpga-rasterizer.md", title: "MiSTerStation: a textured-quad rasterizer in the MiSTer's FPGA (the feasibility study, phase P0)" }
  - { id: sw, resource: "https://github.com/trois-six/misterstation/blob/main/src/core/renderer/software.rs", title: "MiSTerStation's software renderer (mul255, lerp_texel, bilinear, blend_k, Sampler::taps)" }
  - { id: design, resource: design.md, title: "Compositor menu core design (clocks, ports, the 853 MB/s cap, the build)" }
  - { id: abi, resource: compositor-abi.md, title: "Compositor descriptor ABI (the descriptor's page, the regions)" }
  - { id: rtl, resource: ../rtl/mst/mst_raster.sv, title: "The rasterizer's RTL (mst_raster, mst_rast_pix, mst_rast_fetch, mst_rast_arb)" }
  - { id: model, resource: ../model/mst_raster.c, title: "The rasterizer's reference model and synthetic scenes" }
---

# The rasterizer prototype (P0)

Phase P0 of MiSTerStation's rasterizer study[^study]: a prototype in the
menu core that draws a **synthetic** command list (no MiSTerStation
integration yet) into a page the compositor already scans out, measured
on the DE10-Nano. The owner decided on 2026-12-05 to go for P0, and that
layer 2 (branch `layer2`) will be merged: the rasterizer is budgeted as if
layer 2 were in, about 3 DSP blocks left, so it uses **none**.

Results are in section 7; this section and the next describe what was
built.

# 1. What it draws

* Up to 256 **axis-aligned quads** a frame, in list order, into a
  rectangle (the "area") of a page: up to 1,024 pixels wide, any height,
  page rows of any 8-byte multiple stride.
* Each quad: a solid colour, or a texture (ARGB8888 with straight alpha,
  or its texels read as opaque: XRGB8888) sampled **nearest** or
  **bilinear** (`GL_LINEAR`, the taps clamped to the texture's edges),
  stepped by 16.16 coordinates (`u0`, `du`, `v0`, `dv`); tinted by a
  `0xRRGGBBAA` colour; blended **source-over** (with or without the kept
  alpha byte of the page) or **copied**.
* The area starts from a clear colour; each output pixel is written to
  DDR **once**, whatever the overdraw.
* Not in P0 (the study's later phases): repeat wrapping, A8 and
  premultiplied textures, the other blend factors, gradients, the exact
  row and column tables, turned quads, two pixels a clock, the
  compositor's `PRESENT` switch and a doorbell in the table.

# 2. ABI 1.8-draft

All in `model/mst_raster.h` (the `MST_R*` constants), little-endian.
Layer 2 is 1.7; the rasterizer is the next minor, as the study planned
(its first builds, before layer 2 was merged, said 1.7-draft).

## Where things live

| What | Address | Written by |
|---|---|---|
| Control block (64 B) | `0x21800400` (the descriptor table's page, after layer 2's `0x200`) | MiSTerStation |
| Status (64 B) | `0x21800180` (after the compositor's 40-byte status) | the core |
| Command list | anywhere in the regions, 8-byte aligned (the board tool: `0x21801000`) | MiSTerStation |
| Textures | the regions, 4-byte aligned (the board tool: the cores' DDR3 from `0x38000000`, once the core's clear is done) | MiSTerStation |
| Page | the regions, 8-byte aligned (the board tool: `0x23C00000`, 960x540) | the core |

The regions are the compositor's: `0x21801000` - `0x3FFFFFFF`[^abi].

## Control block

| Offset | Field | |
|---|---|---|
| +0x00 | `seq` | a value other than the status's `seq` starts a frame |
| +0x04 | `list` | the first descriptor |
| +0x08 | `count` | descriptors (more than 256 taken as 256) |
| +0x0C | `target` | the page's base |
| +0x10 | `stride` | bytes, bits 15:0 |
| +0x14 | `area` | `x \| y << 16` (x even) |
| +0x18 | `area_size` | `w \| h << 16` (w even, 2 - 1,024; h >= 1) |
| +0x1C | `flags` | bits 15:8 the rate cap `n` (P2, below); the others reserved (0) |
| +0x20 | `clear` | `0xAARRGGBB`, the area's pixels before the first quad |
| +0x3C | `magic` | `0x5254534D` ("MSTR") |

A frame is **refused** (status state bit 0, nothing written) when the
area or the alignments break these rules, or when the page's rows or the
list leave the regions: `target + (y + h - 1) * stride + (x + w) * 4`
past `0x40000000`.

## Quad descriptor (64 bytes)

| Offset | Field |
|---|---|
| +0x00 | `op`: bits 3:0 the operation (0 nothing, 1 quad; others skipped), bit 4 `TEX`, bit 5 `LINEAR`, bits 7:6 the blend (0 source-over, 1 copy; 2 and 3 refused), bit 8 `KEEP` (source-over keeps the alpha byte), bit 9 `XRGB` (texels opaque) |
| +0x04 | `px0 \| py0 << 16`, the first pixel (page coordinates) |
| +0x08 | `px1 \| py1 << 16`, past the last pixel |
| +0x0C | the texture's base (texel 0, 0) |
| +0x10 | its stride, bytes, bits 15:0 |
| +0x14 | `w \| h << 16`, texels (w 1 - 2,047, h 1 - 4,095) |
| +0x18 | reserved (repeat wrapping, later) |
| +0x1C, +0x20 | `u0`, `du`: signed 16.16, the texel column of pixel `px0` and its step (bilinear: half a texel taken off, as `mst_scale_centered` does) |
| +0x24, +0x28 | `v0`, `dv`: the same for rows |
| +0x2C | the tint, `0xRRGGBBAA` (ES's order) |

A quad is **refused** (counted in the status) when it is empty, leaves
the area, has a reserved blend, or (textured) a size or alignment out of
range, or texels past the regions' end.

## Rate cap (P2)

`flags` bits 15:8 (`MST_RC_PACE(n)`): with `n` = 0 the rasterizer takes
what the port's masters leave, paced at the core's 853 MB/s like them;
with `n` >= 1, on **each port** it moves at most 4 / `n` beats a clock on
average, **4,267 / `n` MB/s** (`n` <= 5 adds nothing to the core's own
pacing; 16: 267 MB/s a port). Each of its bursts (a read's command, a
write's first beat) adds its beats to a debt `mst_rast_arb` pays back
4 / `n` a clock; the rasterizer asks for the port again once it is paid.
The cap changes no pixel, only the frame's time; it is read with the
frame (the polls and the status follow the last frame's).

MiSTerStation sets it while the compositor scans a **full-size page**
out (a motion's first frame is drawn while the still frame before it is
shown: a 1080p page reads 498 MB/s on `ram1`), where the uncapped
rasterizer made the scanout underrun by a few lines (section 7).

## Status (64 bytes)

| Offset | Field |
|---|---|
| +0x00 | `0x5352534D` ("MSRS") |
| +0x04 | version `0x00010008` |
| +0x08 | `seq` of the last frame drawn or refused |
| +0x0C | state: bit 0 the frame refused; bit 1 the frame stopped by the watchdog (no progress for 2^24 clocks, 126 ms: partly written; section 11); bits 31:16 the quads refused |
| +0x10 | quads drawn |
| +0x14 | clocks (133.33 MHz) from the start to the last write |
| +0x18 | clocks the pixel pipeline waited for texture rows |
| +0x1C | CRC-32 (zlib) of the area as written: rows in order, 4 bytes a pixel |
| +0x20 | layer-pixels drawn |
| +0x24 | clocks the pixel pipeline had no row to draw |
| +0x28 | clocks it waited for a band's write-out |
| +0x2C, +0x30 | 8-byte words read (list, texels) and written (the area) |
| +0x34 | frames drawn since the core's load |

## Synchronisation

* The core reads the control block every 2^14 clocks (123 us: 8 beats,
  65 KB/s) while idle; a frame starts within that of its `seq`.
* At the core's load, once the DDR3 clear is done, it reads the block
  once and takes its `seq` as done without drawing (a block left in DDR
  by an earlier session is not drawn again), then writes the status.
* MiSTerStation writes the list and the block's other words first, then
  `seq` (a barrier between); it waits for the status's `seq` before
  reusing the list, the textures or the page.

# 3. Architecture

| Module | Role |
|---|---|
| `mst_raster` | control (polling, the control block, the list into a 256 x 8-word list RAM, the quads' checks, the status), the sequencer (bands of 16 rows; per band, the quads that touch it; per quad, the first row's `v` by a 12-clock multiplier, then each pixel row's texel rows, their slots in the row cache and their fetches; a job per pixel row), the band buffer (two copies of 1,024 x 16 pixels, even and odd pixels in separate RAMs), the write-out (a band's copy read a word a clock into bursts of up to 64 beats on `ram1`, the clear colour written behind, the CRC-32 of its words) |
| `mst_rast_pix` | the pixel pipeline, a pixel a clock, 14 stages: the column stepped, the taps clamped, the row cache's four slots (each even and odd banks of 1,024 x 32 bits, so the four texels of a bilinear pixel come in one clock), the lerps, the tint, the blend, the band's read-modify-write |
| `mst_rast_fetch` | a texture row fetcher: a row into its slot in bursts of up to 64 beats, at most 4 bursts in flight; one on each port, `ram2` first |
| `mst_rast_arb` | a port shared by its existing masters (A) and the rasterizer (B): B only when A presents nothing, outside A's write bursts, paced to the core's 853 MB/s cap and to the frame's rate cap (`flags` 15:8: B's beats a debt paid back 4 / n a clock), and (2.2) not while the port's scanout is short of lines (`b_stop`); read data routed in order |

## Ports

`menu.sv` puts one `mst_rast_arb` on each f2sdram port, after the
existing arbiters: on `ram1` after `mst_ddr_arb` (the compositor and the
DDR3 clear), on `ram2` after `mst_ram2_arb` (ALSA and the background, the
sprites). The existing masters see their own read beats only, exactly as
without the rasterizer, and keep priority: the compositor waits for one of
the rasterizer's commands at most (a 64-beat burst). From the 2.2 core
the rasterizer gets no new command on a port while that port's scanout
is short of lines (`b_stop`: the compositor's fetcher, for `ram1`, or
the background's or layer 2's, for `ram2`, less than 2 output lines
ahead of the display with lines left to fetch): those waits, each
behind one of the rasterizer's bursts, made a fetcher fall behind and a
line come late (section 10). The rasterizer reads
textures on both ports (a row per fetcher, `ram2` first) and writes the
page on `ram1`. Without a frame to draw it reads its control block every
123 us and nothing else.

## Hazards

A quad's pixel row is drawn only once its texel rows have landed, its
band copy is not being written out, and no pixel of the same band row is
still in the pipeline (a later quad's pixel reads what an earlier one
wrote, 14 stages later): consecutive pixel rows of different band rows,
the usual case, go back to back.

## No DSP block

The 23 products of a pixel (12 lerps of 9 x 8 bits, 4 tints and 7 blend
terms of 8 x 8) are written as 9 x 4 and 8 x 4 partial products summed in
the next stage, in logic (`multstyle = "logic"` on `mst_rast_pix`); the
sequencer's and the control's products go through one shift-and-add
multiplier (12 clocks). The rasterizer uses **no DSP block**: with layer 2
the core keeps its 3 free blocks.

# 4. Exactness

The model (`model/mst_raster.c`) is the reference: the RTL matches it bit
for bit (section 5). Its per-pixel arithmetic is MiSTerStation's software
renderer's[^sw], and `make -C model test` checks it against a
transcription of those functions:

* `mst_r_lerp` is `lerp_texel` per channel (every value and weight),
  `a + floor((b - a) * w / 256)` the RTL's form of it, and two steps of
  it are `bilinear` on random texels (llvmpipe's 8-bit filtering, the
  horizontal lerps first);
* `mst_r_mul255` is `mul255` (every pair);
* `mst_r_blend` is `blend_k` (2,000,000 random pixels, alpha 0 and 255
  included): source-over with and without the kept alpha (`K`), the
  pixel left as it was for a transparent source without `K`, and the copy
  (`ONE, ZERO`) as its general factors compute it;
* the taps are `Sampler::taps` on 24.8 coordinates (`u >> 8`): clamped,
  the second tap equal to the first at the edges.

What is not the software's yet is the **coordinates**: the 16.16
steppers are the study's motion mode. Nearest columns are the software's
own stepping (`u_start`, `u_step`); rows (the software's `f32` per row)
and bilinear taps (its `f32` per column) may differ by a 1/256 weight step
or a texel at a rounding edge. P2's row and column tables make those
exact[^study].

# 5. Verification

* `make -C model test` (`just model`): the checks above, the packing,
  the rules, whole frames of every synthetic scene (the status CRC is the
  page's).
* `make -C sim raster` (`just raster`, Verilator): the rasterizer behind
  both `mst_rast_arb`, with a DDR model per port (random waits, latencies
  and gaps) and a primary master on each port (random read bursts, at
  most 3 in flight, their data checked; on `ram1` write bursts as the DDR3
  clear makes them). Every pixel of the area against the model, the
  status words (seq, state, quads, CRC, layer-pixels), and every write of
  the rasterizer inside the area's rows or its status: the arm on a stale
  block, the synthetic scenes, 40 random lists (offset areas, 1 x n and
  n x 1 quads, textures from 1 x 1 to 2,047 wide, odd strides and bases,
  scales from 8:1 to 1:8, negative steps, positions off the texture, every
  blend and flag, refused and skipped quads), refused frames, an empty
  list, a 1,024-wide area. **All match, 0 bad pixels**, under the default
  waits and under `MST_BUSY=40 MST_GAP=20 MST_LAT=200`; the primary
  masters' beats all come back right.
* The rate cap (P2): `batocera`, `bilin-down` and a random list drawn
  at caps 6, 16 and 40: the same pixels, and the rasterizer's beats on
  each port (the port's less the primary master's) within
  `mst_raster_pace_max_beats` (4 / n a clock, plus two bursts); e.g. at
  16, 258 + 216 MB/s for a cap of 267 a port, `batocera` in 42 ms of
  the bench's clocks instead of 18.
* `just raster-fast`: the throughput scenes with a DDR without waits
  (and `batocera` capped at 8, 12 and 16).

# 6. Build

DE10-Nano, Quartus 17.0.2 Lite, 4 processors, the core with layer 2
(`main` at `2e582c5`, ABI 1.7) and the rasterizer (`4f07381`), fitter
seed 3, **timing met** (P2's rate cap below: seed 1):

| | Whole core | Rasterizer | its pixel pipeline | the two arbiters | the two port stages |
|---|---|---|---|---|---|
| ALMs | 21,882 (52 %) | 4,292 | 1,821 | 376 | 134 |
| RAM blocks (M10K) | 510 (92 %) | 182 | 39 | 0 | 0 |
| DSP blocks | 110 (98 %) | **0** | 0 | 0 | 0 |

Of the rasterizer's 182 blocks, the two band copies take 128 and the
row cache 32; the list RAM (256 descriptors) and the FIFOs the rest.

Timing (`clk_mem`, 133.33 MHz, setup; `CLK_VIDEO` and the others meet
with margin in every build), worst slack and total negative slack. The
build to use is `4f07381` at **seed 3** (the qsf's seed, as layer 2's
own build), or seed 1:

| Build | Seed 3 | Seed 1 | Seed 2 | Failing paths |
|---|---|---|---|---|
| P0 before layer 2 (`raster-v2`, measured on 2026-12-05) | | -0.088 / -0.363 | | the control's checks (fixed since) |
| merged, first (`a0b6537`) | -0.206 / -1.911 | -0.227 / -3.624 | -0.619 / -3.338 | the arbiters' FIFOs of bursts (MLABs) into the compositor's counters; the rasterizer's state into the port mux |
| read routing registered (`40a614a`) | -0.604 / -22.6 | | | the sprite arbiter's FIFO into the compositor's slot counters |
| sprite arbiter's head registered (`b1062f5`) | -0.363 / -2.402 | | | inside the sprite fetcher (its FIFO's multiplexers into its pointer) |
| acceptance off the heads and pacer (`f89ac9c`) | **-0.129 / -0.249** | | | the second background fetcher's burst into port 2's stage (2 paths) |
| port stages enabled by a register (`2162210`) | -0.199 / -1.294 | | | the sprite fetcher's head records, through the pop's pointer |
| the pop selects the next head (`4f07381`) | **+0.041 / 0: met** | **+0.061 / 0: met** | -0.164 / -0.296 | none at seeds 3 and 1 (every clock met: setup, hold, recovery, removal, pulse widths); at seed 2 the compositor's burst into `mst_rast_arb`'s grant, a background fetcher's counter |

The rate cap (P2, `1f57d16`: a debt counter in each `mst_rast_arb`, the
cap read with the control block) adds no RAM block: 21,795 ALMs (52 %),
510 RAM blocks, 110 DSP blocks. Seed 3 missed (`clk_mem` -0.043 / -0.073
inside the sprite fetcher, the HDMI clock -0.187 / -2.212 in `sys`);
**seed 1 met every clock** (`clk_mem` +0.129 ns, `CLK_VIDEO` +1.139 ns,
HDMI +0.217 ns, its 148.5 MHz analysis +0.219 ns; holds +0.245 ns and
more): the build to use is `1f57d16` at seed 1. SEED2_TBD

What changed beside the rasterizer to get there (each change keeps the
bench's clocks or adds a clock of latency on a path that has slack in
its protocol; every bench passes, every board scene matches):

* `mst_port_reg` on each f2sdram port (`menu.sv`): the port's busy and
  read data reach the masters through registers, the commands through a
  FIFO of two;
* `mst_rast_arb`: its FIFO of bursts in logic, the head's owner and
  length registered, the read data and its ready a clock later, the
  pacer loaded a clock after the burst; `mst_raster` selects `ram1`'s
  master from a register;
* layer 2's files: `mst_compositor` counts a line burst from its request
  (`sl_cnt`), `mst_spr_arb` registers its head burst as `mst_rast_arb`
  does, `mst_spr_fetch` keeps each FIFO's head record and burst total in
  registers (no clock added).

# 7. Board results (2026-12-05)

DE10-Nano, HDMI 1920x1080, the build of section 6 loaded by MiSTerStation
(main's binary next to the rbf), `mstraster` (`make -C tools`), each
scene's CRC checked against the model run on the ARM for every frame.
Three conditions:

* **bare**: MiSTerStation stopped, Main's framebuffer hidden: the
  compositor reads nothing;
* **half page**: MiSTerStation paused (`SIGSTOP`), the compositor showing
  the 960x540 test page scaled 2x (124 MB/s of scanout on `ram1`), as
  during a half-size motion frame: the P0 target;
* **1080p page**: MiSTerStation idle at 1920x1080, the compositor
  scanning its 1080p page out (498 MB/s on `ram1`), MiSTerStation's own
  process running: a worst case P1 does not reach (motion frames are
  half-size).

| Scene | Layer-pixels | Bare | Half page | 1080p page |
|---|---|---|---|---|
| `bilin-1x`: 4 blended bilinear 960x540 layers, 1:1 at a sub-texel offset | 2.07 M | 15.68 ms, **132.3 Mpx/s** | 15.69 ms, **132.2 Mpx/s** | 15.78 ms, 131.4 Mpx/s |
| `bilin-up` (1:2) | 2.07 M | | 15.69 ms, 132.2 Mpx/s | |
| `nearest-1x` | 2.07 M | | 15.69 ms, 132.2 Mpx/s | |
| `bilin-down` (2:1: 33 MB of texels, bandwidth-bound) | 2.07 M | | 26.08 ms, 79.5 Mpx/s | |
| `batocera`: carbon-batocera's half-size motion frame (two 1280x720 pictures cross-fading, a 1920x1080 mostly transparent overlay, a panel and bars, five logos, 100 glyph quads; 111 quads, 17.9 MB of texels) | 1.89 M | **16.01 ms** | **17.02 ms** | 22.8 ms |
| `batocera-lv`: the same with the overlay's 2x2 level | 1.89 M | | 15.12 ms | |
| 8 random lists (offset areas, every kind of quad) | 0.08 - 6.6 M | | 115 - 132 Mpx/s | |

* **Bit-exact**: every frame of every scene matched the model's CRC
  (thousands of frames). (A first board run flagged the glyph scene: the
  scene addressed cells past its atlas, which reads zeros in the model's
  copy and older textures on the board; the scene was fixed in
  `1eef545`.)
* **Throughput**: 132 Mpx/s for blended bilinear quads, 99 % of the
  clock, in every condition; the per-row and per-band overheads cost 1 %.
  Minified images are bandwidth-bound (2:1: 80 Mpx/s, about 1.3 GB/s of
  texels on the two ports).
* **carbon-batocera's frame**: 16.0 ms bare, 17.0 ms with the half-size
  page scanned out (its texel waits: 0.2 M clocks bare, more with the
  scanout), 15.1 ms with the overlay's 2x2 level.
* **Underruns**: 0 in the bare and half-page conditions, including 8 s of
  frames back to back with the ARM copying memory meanwhile. With the
  1080p page and frames back to back: 10 lines in 6 s of the rasterizer
  alone, about 1,050 to 1,150 with the ARM's `memcpy` on top: the DDR3 is
  saturated (scanout 498 + rasterizer about 1,100 + memcpy about 400
  MB/s). P1 runs the rasterizer during half-size frames only; a runtime
  cap of its rate (the control block's reserved flags, `mst_rast_arb`'s
  pacing) is the fix if a 1080p page must be drawn under load.
* **The ARM's memcpy** (8 MB buffers, cached, one thread): 360 MB/s alone
  with the bare core; with the half page 219 MB/s alone and **169 MB/s
  while the core draws carbon-batocera's frame back to back (-23 %)** or
  `bilin-1x` (-22 %); with the 1080p page and MiSTerStation running 199
  -> 128 MB/s (-36 %).
* **The C model on the ARM** draws the same frames in 0.9 to 1.3 s (the
  model is per pixel and unoptimized: not the software renderer).

## Again on the merged core (2026-12-07)

The core with layer 2 and the rasterizer, `b1062f5` (seed 3: -0.363 ns
on `clk_mem`) then the timing-clean `4f07381` (section 6), the same
`rtest.sh` (no TV on the HDMI output, `video_mode=8` forced: the same
1920x1080 timing), the same results on both:

* every frame of every scene and of the 8 random lists matches the
  model's CRC (bare, half page, 1080p page);
* the same times to 0.1 %: `bilin-1x` 15.68 ms bare, 15.69 ms (132.2
  Mpx/s) with the half page, 15.78 ms under the 1080p page; `batocera`
  16.02, 17.04 and 22.83 ms; `batocera-lv` 15.12 ms; `bilin-down` 26.10
  ms;
* underruns: 0 bare and with the half page (frames back to back, with
  the ARM's `memcpy`); under the 1080p page 0 to 10 lines for the
  rasterizer alone, 1,310 and 1,640 lines with `memcpy` on top (as
  before: the DDR3 saturated);
* the ARM's `memcpy` with the half page: 228 and 235 MB/s alone, 136
  and 115 MB/s while `batocera` is drawn back to back (-41 % and -51 %,
  against -23 % on 2026-12-05; the build of 2026-12-05 loaded the same
  day gives -45 %: the board's conditions, not the build), 192 and 202
  MB/s with `bilin-1x` (-18 % and -22 %; 2026-12-05's build -26 %).

MiSTerStation's motion frames on this core (P1): the study's section 9
in MiSTerStation's repository.

## The rate cap (P2, 2026-12-07)

The rate cap's builds (`1f57d16`, seeds 3 and 1: the same results),
`rtest-pace` (the agents' board script: MiSTerStation idle at
1920x1080, its 1080p page scanned out; `MST_PACE=n mstraster`):

| Cap `n` (MB/s a port) | `batocera` (ms) | `bilin-1x` (ms) | underruns: 6 s of frames back to back | the same with the ARM's `memcpy` |
|---|---|---|---|---|
| none (853) | 22.8 | 15.8 | 6 (seed 3), 1 (seed 1) | 811, 1,075 |
| 8 (533) | 31.5 | 17.8 | 0 | 48 |
| 12 (356) | 47.9 | 29.6 | 0, 0 | 0, 0 |
| 16 (267) | 61.7 | 38.4 | 0 | 0 |
| 24 (178) | 94.9 | 58.6 | 0 | 0 |

Bare (no scanout) `batocera` takes 16.0 ms uncapped and 41.6 ms at 16;
under the half-size page 17.0 and 43.8 ms. Every frame matched the
model's CRC. MiSTerStation uses 12 while it draws under a full-size
page; over 16 runs of MiSTerStation's 8 themes (2026-12-07) the motions'
first frames no longer underrun, but art-book-next's frames under the
half-size page still did in 1 run (30 lines), which caps of 8 and 12
there do not cure (6 to 15 lines at 8, 3 at 12): another pattern of its
accesses than the rate, open (MiSTerStation's study, section 10). Under
the half-size page the synthetic scenes give none with the ARM's
`memcpy` on top, uncapped: `bilin-down` (1.3 GB/s), `batocera`,
`glyphs` (266 frames a second), `random`, `nearest-1x`.

# 8. Beside layer 2

The branch was rebased on `main` after layer 2 was merged (`2e582c5`):

* the rasterizer's RTL, model, bench and tool are new files; `menu.sv`
  gains the two arbiters, the two port stages and the instance;
  `files.qip`, `sim/Makefile`, `model/Makefile`, `tools/Makefile` and
  the justfile gain lines; three of layer 2's files change for timing
  only (section 6): `mst_compositor.sv`, `mst_spr_arb.sv`,
  `mst_spr_fetch.sv`;
* the addresses avoid layer 2's descriptor (`0x21800200`): the control
  block is at `0x400`, the status at `0x180`; the board tool's textures
  (`0x38000000`) and MiSTerStation's (from `0x36000000`) avoid the
  picture layers' 24 slots of 8 MiB from `0x2A000000`;
* the version: 1.8-draft;
* DSP blocks: none used (layer 2 leaves 2 of 112); M10K: 510 of 553 in
  all, the rasterizer's 182 (section 6);
* timing: layer 2 met timing at fitter seed 3 only (`clk_mem` +0.047
  ns), its failing seeds on paths from port 1's acceptance into the main
  fetcher's burst counters; `mst_rast_arb` sits on that acceptance
  (`a_busy` = the port's busy or the rasterizer's grant): section 6 has
  the merged builds' seeds and what was registered.

# 9. Core 2.0 (P4) and turned triangles (P3), 2026-12-07

The owner's decision of 2026-12-07 (MiSTerStation's study, section 10):
the ABI may break; the sprite layer goes (P4), and the rasterizer draws
turned triangles in the space freed (P3).

## P4: no sprite layer (2.0)

The compositor's sprite fetcher and layer (`mst_spr_fetch`,
`mst_spr_layer`) and the ports' two sprite arbiters are removed; the
table's sprite words are ignored (`compositor-abi.md`); the status says
`0x00020000`, the rasterizer's too. The build (`7fcadf3`, seed 1):
17,375 ALMs (41 %), **420 of 553 RAM blocks (76 %)**, 96 of 112 DSP
blocks: 90 RAM blocks and 14 DSP blocks freed. `clk_mem` missed by
0.362 ns at seed 1, on the sequencer's row-cache lookup (the four slots'
tag compare and the free slot's search into the allocation), now
registered (2.1 below); the port 1 grant into the compositor's
acceptance came next (-0.19 ns).

## P3: the AFFINE op (2.1)

An AFFINE quad (op 2) is a turned textured triangle, as MiSTerStation's
software renderer draws it with its affine stepping: its box (the
quad's `px0`..`py1`), a **row table** at `+0x18` (32 bytes a row of
the box: `x0 | x1 << 16` the row's pixels in page coordinates, then the
signed 32.32 texel coordinates `u` and `v` at `x0`), and the steps per
pixel `su` and `sv` (signed 32.32, in the QUAD's `u0`/`du` and `v0`/`dv`
words, low then high). Pixel `x` of a row samples at `(u + (x - x0) su,
v + (x - x0) sv)`: `GL_LINEAR` at the 24.8 coordinates `(t >> 24) - 128`
(the taps clamped), or the texel `t >> 32` clamped; then the tint and
the blend of a QUAD. A row with `x0 >= x1` or outside the box draws
nothing. Its texture may be 4,095 texels wide (the texel cache's
coordinates); the table must lie in the regions, 8-byte aligned. The
model: `mst_raster_sample_affine`, `draw_affine`.

* **`mst_rast_aff`**: for one AFFINE quad in one band, once the pixel
  pipeline's queue is empty: the band's table rows in one burst into a
  small RAM; the band in **column chunks** (64 pixels, 32 where a step
  reaches 2 texels a pixel, 16 from 4: a chunk's rows span at most
  about 128 texels, the cache's reach), each row's pixels inside the
  chunk, its next pixel's column and coordinates written back to the
  small RAM for the next chunk, so that the rows of a band reuse the
  tiles the rows above them read; the coordinates stepped in 64 bits,
  pixel after pixel of a row (the chunks change no pixel), the taps, the
  four texels from a **2D texel cache** (128 tiles of 16 x 8 texels,
  direct mapped by the tile's column's low 3 bits and its row's low 4,
  the tag the quad's number and the high bits; four banks by the texels'
  column and row parities, so that a bilinear pixel reads one texel of
  each in a clock; four copies of the tags; cleared at each frame),
  handed to the pixel pipeline's stage 6 (the lerps, the tint, the
  blend, the band). A miss drops the pixels behind it, reads the tile (a
  burst of 8 or 9 beats a row, the rows and columns past the texture
  left out; its first row's address by a multiply) and issues the pixel
  again; a pixel's four tiles lie in four slots. A row waits until no
  pixel of its band row is in flight. It reads on ram2 behind fetcher 2
  (an `mst_rast_arb` without pacing). 64 RAM blocks for the banks, 4 for
  the tags, 2 for the table.
* **The cache's tiles and walk** (the bench's `turned-big`: Hypermax's
  heaviest triangles, a 640 x 480 card drawn 494 x 368 turned by -4
  degrees, a 512 x 858 panel, a 540 x 123 logo, over a picture): with
  8 x 8 tiles and whole rows, 19.6 ms (15,716 misses, 92 clocks each,
  73 % of the turned triangles' clocks: the textures are larger than
  they are drawn, so nearly every tile is read once, its rows' latency
  and the fill's set-up paid each time); the chunks alone 18.9 ms; the
  16 x 8 tiles (half the misses, 118 clocks each) and the multiply
  **15.0 ms**. The wheel (`turned`): 11.9, 11.4, **9.5 ms**.
* **The bench**: a wheel of 14 turned logos over a picture (Hypermax-like,
  26 AFFINE quads and a picture), and random turned triangles (scales 1:8
  to 8:1, angles, nearest and bilinear, every blend and flag, textures
  from 1 x 1 to 2,600 wide, coordinates off the texture, odd tables) with
  12 seeds, and `turned-big` (above): **every pixel matches the model**,
  with every earlier scene. The wheel took 14.9 ms of the bench's clocks
  in the first build (41 Mpx/s: its 0.52 M pixels of picture at 130, the
  turned logos' misses the rest), 9.5 ms now.
* **Resources and timing**: the first 2.1 build (`1e80ae5`, seed 1)
  missed `clk_mem` by 0.890 ns (TNS -73.3 ns: the tag compare into the
  flush, the taps' clamps, the sequencer's drawn bit, the row cache's
  slot selection into the lerps' products); the compare and a row's span
  checks are registered, the taps compare with the size less one, a
  landed beat is written a clock later (`7ef4a7f`), the row cache's slot
  words selected as they leave the RAMs (`54042bb`). With the chunks
  and the 16 x 8 tiles (`05c9002`): 19,039 ALMs (45 %), **492 of 553 RAM
  blocks (89 %)**, 97 of 112 DSP blocks (the tile address's multiply);
  `54042bb` missed at seed 1 (`clk_mem` -0.025 ns, `yc_out`'s clock
  -0.247 ns) and met at seed 3; **at seed 3 every clock is met**
  (`clk_mem`
  +0.270 ns, the HDMI clock +0.331 ns, `clk_sys` +1.078 ns, holds
  +0.201 ns and up): the qsf says seed 3 (`0991e3b`).
* **The board** (seed 3, the half page, MiSTerStation paused): every
  scene's every frame matches the model's CRC (`turned`, `turned-big`,
  six `turned-random` seeds, `batocera`, `bilin-1x`, `glyphs`, four
  `random`), no underrun; `turned` 9.6 ms (12.2 with the first build's
  8 x 8 tiles and whole rows), `turned-big` 15.3 ms, the random turned
  triangles 29 to 58 ms (73 to 193 ms before); the axis-aligned scenes
  unchanged (`batocera` 17.0 ms, `bilin-1x` 15.7 ms); the ARM's `memcpy`
  while the core draws `turned` back to back not slowed (225 MB/s alone,
  286 MB/s meanwhile).

# 10. Core 2.2: the underrun events and the scanout's hold, 2026-12-09

* **The events** (the ABI's status block from 0x128): each run of late
  lines with the layers it showed and the late ones, the line being
  fetched, the fetch state, each port's longest wait for data, the half
  page and the rasterizer's activity (`rast_busy`, `mst_raster`'s
  `active`); the last four with their count. The 2.2 build without the
  hold met every clock at seed 3 (`clk_mem` +0.037 ns): 19,368 ALMs,
  492 RAM blocks, 97 DSP blocks.
* **What they showed** on the board (MiSTerStation's overlapped frames
  and main's binary, 8 themes): every underrun of the half-size page
  alike, in both binaries: one or two lines (2 to 14 on art-book-next),
  the video or the UI late, the rasterizer drawing, the compositor's
  fetcher one line ahead of the display instead of three, the port
  waiting at most 1 to 6 us for its data, no write of the CPU's around:
  the compositor's commands, each behind one of the rasterizer's
  bursts (section 3's "Ports"), the fetcher falling behind.
* **The hold** (`b_stop`): each port's fetchers report when they are
  less than 2 output lines ahead of the display with lines left to fetch
  (`tight1`: the compositor's on `ram1`; `tight2`: the background's and
  layer 2's, `mst_bg_fetch`'s `tight`, on `ram2`); `mst_rast_arb` gives
  the rasterizer no new command on that port meanwhile. The bench prints
  the share of clocks each port is short of lines: 0.1 to 0.2 % in most
  scenes, 1 to 4 % with a video shrunk, 8 to 17 % with a background
  shrunk 3x. Built at seed 3, every clock met (`clk_mem` +0.158 ns, the
  HDMI clock +0.587 ns, holds +0.139 ns and up): 19,514 ALMs (47 %), 492
  RAM blocks, 97 DSP blocks.
* **On the board** with the hold (MiSTerStation's overlapped frames and
  main's binary, 8 themes, two interleaved rounds, with and without the
  theme resources beside the binary): no underrun line outside
  art-book-next in either binary (before: 1 to 2 lines for main's, 11 to
  13 for the overlap's), art-book-next 0 and 1 line (before: 25 to 73 a
  run in both); the overlap's fps within 4 % of the hold-less core's
  (carbon, carbon-2021 and Hypermax-Plus-PixN unchanged, art-book-next
  -2 %, knulli -4 %), carbon-batocera's runs (20.7 to 27.2 fps either
  way) 8 % lower on average over two runs each, 4 % with two more each.
  The board results are in MiSTerStation's rasterizer study
  (section 12)[^study].

# 11. The hang of two band ends in a row, 2026-12-10

* **On the board**: with MiSTerStation's overlapped frames, about one
  NeoGeo run in four lost the rasterizer for good: a frame never
  reported, the status unchanged seconds later, the same control block
  under a new sequence unanswered, the scanout running (no underrun)
  until the core was loaded again. Always a frame kicked after texture
  uploads, in a held carousel or a view transition.
* **The state caught** (a diagnostic build writing the rasterizer's
  state into the compositor's status block, branch `raster-hang-dbg`):
  the control in `C_DRAW`, the sequencer back in `S_IDLE` after the
  frame's end, the fetchers and the write-out idle with nothing
  pending, the pixel pipeline's queue holding the frame's end and
  waiting for band copy 0, marked busy (`copy_busy` 01).
* **The cause**: the pixel pipeline ends a band (`mark`) once it has
  drained and the next copy is free; the write-out takes a band a clock
  after its `band_done`, and a `band_done` blocks that start. Two band
  ends on consecutive clocks, the second an empty band's (no pixel to
  wait for: the bands below NeoGeo's frames had no quad), gave the
  write-out the second band only; the first band's copy stayed busy and
  the pipeline waited for it forever. It takes the last full band being
  slower to draw than the band before it to write out (the write-out
  idle when the band ends), as after uploads (new texture rows); frames
  covered to their last row (backgrounds) never meet it. The bench,
  given frames with empty bands after full ones (`empty bands after row
  100`, `112`, `463`, with the default DDR and one without waits),
  stopped on every one of them.
* **The fix** (`mst_rast_pix`): a band's end waits for the clock after
  a `band_done`, when the write-out has taken the band. At most a clock
  a band.
* **The routing FIFO** (`mst_rast_arb`, found while looking): its 16
  bursts in flight held both masters' with no bound on the rasterizer's;
  since P3 its fetcher and AFFINE tiles keep up to 12 on `ram2` beside
  the picture layers' and ALSA's 7: under long latencies the FIFO could
  overflow and route beats to the wrong master (no hang traced to it). The rasterizer is now granted only while its own
  bursts in flight leave room for one more and `A_MAX` of the port's
  masters' (8 on `ram1`, 7 on `ram2`: up to 9 of its own there).
* **The watchdog** (`mst_raster`): a frame that draws no pixel and moves
  no beat for 2^24 clocks (126 ms) is stopped with nothing on the port
  and reported (status state bit 1): the rasterizer reads the control
  block again instead of holding a hang until the core's next load.
  MiSTerStation takes such a frame as not drawn.
* **The bench**: the empty bands' frames, the hold (`MST_STOP`,
  `MST_STOP_LEN`: `b_stop` on each port for random runs, tied low until
  now), the primary masters' bursts in flight (`MST_AIN`), `MST_SEED`,
  `MST_ONLY` (the frames whose label starts with it), `MST_LIMIT` (a
  frame's clocks, 60 M by default); the model's `empty-tail` scene (eight
  solid layers over rows 0 - 99) for `mstraster run` on the board. The
  bench passes, and its turned frames pass under each of the hold (30 %
  of the clocks, in runs of 500), 7 bursts of the primary masters, and a
  3,000-clock latency with 7 bursts; with a busy 70 % and gaps 40 % on top
  of that latency, turned frames outlast
  the 60 M clocks (`turned-random 10`: 83.7 M clocks, exact): slow, not
  stopped. The compositor's bench passes.
* **Build** (seed 3, the fixes and the watchdog): every clock met
  (`clk_mem` +0.154 ns, the HDMI clock at 148.5 MHz +0.297 ns, holds
  +0.244 ns and up; the faster HDMI modes as before), 19,388 ALMs (46 %),
  492 of 553 RAM blocks, 97 of 112 DSP blocks.
* **Board** (2026-12-10, `menu.rbf` md5 8271bfab, built from the
  fixes and the watchdog; MiSTerStation's runs in its rasterizer study,
  section 12[^study]): `mstraster run empty-tail` hung the old core on
  its first frame (no status after 3 s) and the fixed one drew 3,000 of
  them (7.85 ms each, every CRC the model's, no underrun), then
  `random` (300 frames), `batocera` (300, 16.0 ms) and `turned-random`
  (200), every CRC the model's, no underrun. NeoGeo's held carousel with
  MiSTerStation's main binary: no frame lost in 8 runs (53.3 to
  59.0 fps; on the old core 2 of 7 runs lost the rasterizer, 17.6 and
  19.6 fps), no underrun; carbon, art-book-next and knulli as on the
  old core.

[^study]: MiSTerStation: a textured-quad rasterizer in the MiSTer's FPGA
[^sw]: MiSTerStation's software renderer
[^abi]: Compositor descriptor ABI
