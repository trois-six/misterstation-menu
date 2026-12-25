---
type: Architecture
title: The rasterizer
description: "The menu core's textured-quad rasterizer: what it draws (quads and turned triangles, solid or textured, nearest or bilinear, tinted, blended or copied) into a page in DDR, its control block, command list and status, how it draws band by band on chip, how it shares the DDR ports with the scanout, the rules its design follows, its exactness against MiSTerStation's software renderer, its bench and its measured speed."
tags: [architecture, rasterizer, gpu, compositor, mister, fpga, abi, bandwidth, de10-nano]
status: draft
sources:
  - { id: study, resource: "https://github.com/trois-six/misterstation/blob/main/docs/research/mister-fpga-rasterizer.md", title: "MiSTerStation: a textured-quad rasterizer in the MiSTer's FPGA" }
  - { id: sw, resource: "https://github.com/trois-six/misterstation/blob/main/src/core/renderer/software.rs", title: "MiSTerStation's software renderer (mul255, lerp_texel, bilinear, blend_k, Sampler::taps)" }
  - { id: abi, resource: compositor-abi.md, title: "Compositor descriptor ABI (the descriptor's page, the regions)" }
  - { id: rtl, resource: ../rtl/mst/mst_raster.sv, title: "The rasterizer's RTL (mst_raster, mst_rast_pix, mst_rast_fetch, mst_rast_aff, mst_rast_arb)" }
  - { id: model, resource: ../model/mst_raster.c, title: "The rasterizer's reference model and synthetic scenes" }
---

# The rasterizer

The DE10-Nano has no GPU: MiSTerStation's software renderer draws every
pixel of the UI on the CPU. The rasterizer takes that work: MiSTerStation
writes a list of textured quads in DDR, the core draws them into a page,
and the [compositor](design.md) shows the page as the UI layer (usually a
960x540 page magnified 2x while something moves)[^study].

Terms used below: a **page** is the picture drawn into, in DDR; the
**area** is the rectangle of the page a frame repaints; a **texel** is a
texture's pixel; the **scanout** is the compositor reading the layers of
the picture on screen, which must never wait; `ram1` and `ram2` are the
core's two DDR ports ([design](design.md), "The DDR ports").

# 1. What it draws

* Axis-aligned **quads** (up to 256 a frame), solid or textured,
  `GL_NEAREST` or `GL_LINEAR`, at any scale, tinted, blended source-over
  (straight alpha) or copied.
* **Turned textured triangles** (the `AFFINE` operation): each pixel row's
  span and start come from a table MiSTerStation computes.
* Textures and pages are ARGB8888, little-endian `0xAARRGGBB`, straight
  alpha; `XRGB` reads a texture's texels as opaque.
* The area starts from a clear colour, and each output pixel is written to
  DDR **once**, whatever the overdraw.

It does not draw repeated (wrapped) textures, A8 or premultiplied
textures, blend factors other than the two above, or colour gradients.

# 2. The interface

The constants are in `model/mst_raster.h` (`MST_RC_*`, `MST_RQ_*`,
`MST_RS_*`), all fields little-endian. The version is the ABI's, 1.0
([descriptor ABI](compositor-abi.md)).

## Where things live

| What | Address | Written by |
|---|---|---|
| Control block (64 B) | `0x21800400` | MiSTerStation |
| Status (64 B) | `0x21800180` | the core |
| Command list | anywhere in the regions, 8-byte aligned | MiSTerStation |
| Textures | the regions, 4-byte aligned | MiSTerStation |
| `AFFINE` row tables | the regions, 8-byte aligned | MiSTerStation |
| Page | the regions, 8-byte aligned | the core |

The regions are the compositor's: `0x21801000` - `0x3FFFFFFF`[^abi].

## Control block

| Offset | Field | |
|---|---|---|
| +0x00 | `seq` | a value other than the status's `seq` starts a frame |
| +0x04 | `list` | the first descriptor |
| +0x08 | `count` | descriptors (more than 256 taken as 256) |
| +0x0C | `target` | the page's base |
| +0x10 | `stride` | bytes, bits 15:0, a multiple of 8 |
| +0x14 | `area` | `x \| y << 16` (x even) |
| +0x18 | `area_size` | `w \| h << 16` (w even, 2 - 1,024; h >= 1) |
| +0x1C | `flags` | bits 15:8 the rate cap `n` (below); the others reserved (0) |
| +0x20 | `clear` | `0xAARRGGBB`, the area's pixels before the first quad |
| +0x3C | `magic` | `0x5254534D` ("MSTR") |

A frame is **refused** (status state bit 0, nothing written) when the area
or the alignments break these rules, or when the page's rows or the list
leave the regions: `target + (y + h - 1) * stride + (x + w) * 4` past
`0x40000000`.

**Rate cap.** With `n` = 0 the rasterizer takes what the ports' other
masters leave, paced at the core's 853 MB/s a port like them. With `n` >= 1
it moves at most 4 / `n` beats a clock on average on **each port**, that is
**4,267 / `n` MB/s** (`n` <= 5 adds nothing to the core's own pacing). The
cap changes no pixel, only the frame's time. MiSTerStation sets it (12)
while the compositor scans a full-size 1080p page out (498 MB/s on
`ram1`), beside which an uncapped rasterizer can make the scanout miss
lines (section 7).

## Quad descriptor (64 bytes)

| Offset | Field |
|---|---|
| +0x00 | `op`: bits 3:0 the operation (0 nothing, 1 `QUAD`, 2 `AFFINE`; others skipped), bit 4 `TEX`, bit 5 `LINEAR`, bits 7:6 the blend (0 source-over, 1 copy; 2 and 3 refused), bit 8 `KEEP` (source-over keeps the alpha byte), bit 9 `XRGB` (texels opaque) |
| +0x04 | `px0 \| py0 << 16`, the first pixel (page coordinates) |
| +0x08 | `px1 \| py1 << 16`, past the last pixel |
| +0x0C | the texture's base (texel 0, 0) |
| +0x10 | its stride, bytes, bits 15:0 |
| +0x14 | `w \| h << 16`, texels (w 1 - 2,047, up to 4,095 for `AFFINE`; h 1 - 4,095) |
| +0x18 | `QUAD`: reserved (0); `AFFINE`: the row table's address |
| +0x1C, +0x20 | `u0`, `du`: signed 16.16, the texel column of pixel `px0` and its step (bilinear: half a texel taken off, as `mst_scale_centered` does) |
| +0x24, +0x28 | `v0`, `dv`: the same for rows |
| +0x2C | the tint, `0xRRGGBBAA` (EmulationStation's order) |

A quad is **refused** (counted in the status) when it is empty, leaves the
area, has a reserved blend, or (textured) a size or alignment out of
range, or texels past the regions' end.

**`AFFINE`** draws a turned textured triangle, as the software renderer
draws it with its affine stepping. `px0`..`py1` is the triangle's box; the
row table holds 32 bytes for each row of the box: at +0 `x0 | x1 << 16`,
the row's pixels in page coordinates, then at +8 and +16 the texel
coordinates `u` and `v` at `x0`, signed 32.32. The steps per pixel along a
row, `su` and `sv` (signed 32.32), take the places of `u0` / `du` and
`v0` / `dv`, low word then high. Pixel `x` of a row samples at
`(u + (x - x0) su, v + (x - x0) sv)`: bilinear at the 24.8 coordinates
`(t >> 24) - 128` (the taps clamped), or the texel `t >> 32`, clamped;
then the tint and the blend of a `QUAD`. A row with `x0 >= x1` or outside
the box draws nothing.

## Status (64 bytes)

| Offset | Field |
|---|---|
| +0x00 | `0x5352534D` ("MSRS") |
| +0x04 | version, `0x00010000` |
| +0x08 | `seq` of the last frame drawn or refused |
| +0x0C | state: bit 0 the frame refused; bit 1 the frame stopped by the watchdog (section 5: partly written, to be taken as not drawn); bits 31:16 the quads refused |
| +0x10 | quads drawn |
| +0x14 | clocks (133.33 MHz) from the start to the last write |
| +0x18 | clocks the pixel pipeline waited for texture rows |
| +0x1C | CRC-32 (zlib) of the area as written: rows in order, 4 bytes a pixel |
| +0x20 | layer-pixels drawn (each quad's pixels, overdraw included) |
| +0x24 | clocks the pixel pipeline had no row to draw |
| +0x28 | clocks it waited for a band's write-out |
| +0x2C, +0x30 | 8-byte words read (list, texels) and written (the area) |
| +0x34 | frames drawn since the core's load |

## Synchronisation

* MiSTerStation writes the list and the block's other words first, then
  `seq`, with a barrier between; it waits for the status's `seq` before it
  reuses the list, the textures or the page.
* While idle, the core reads the control block every 2^14 clocks (123 us;
  65 KB/s): a frame starts within that of its `seq`. It reads nothing else.
* At the core's load, once the DDR3 clear is done, the core reads the block
  once and takes its `seq` as done without drawing, so that a block left
  in DDR by an earlier session is not drawn again; then it writes the
  status.

# 3. How it draws

The page is far too large for on-chip memory, and blending into DDR would
cost a read and a write per layer and pixel. So the area is cut into
**bands** of 16 rows: each band is drawn completely in an on-chip buffer,
walking the whole list, then written to DDR once. There are two copies of
the buffer: one is written out while the next band is drawn in the
other[^rtl].

| Module | Role |
|---|---|
| `mst_raster` | control (polling, the control block, the list into a 256 x 8-word RAM, the quads' checks, the status, the watchdog); the sequencer; the band buffer (two copies of 1,024 x 16 pixels, even and odd pixels in separate RAMs); the write-out (a word a clock into bursts of up to 64 beats on `ram1`, the clear colour written behind for the next band, the CRC-32) |
| `mst_rast_pix` | the pixel pipeline: a pixel a clock, 14 stages (the column stepped, the taps clamped, the row cache read, the bilinear interpolations, the tint, the blend, the band's read-modify-write) |
| `mst_rast_fetch` | a texture row fetcher, one on each port, `ram2` first: a row into its cache slot, at most 4 bursts of 64 beats in flight |
| `mst_rast_aff` | the turned triangles: row tables, coordinates, a 2D texel cache |
| `mst_rast_arb` | a DDR port shared by its primary masters and the rasterizer (section 4) |

**Quads.** For each band the sequencer takes the quads that touch it, in
order, and queues a job per pixel row: the row's texel rows, their slots
in the **row cache** and their fetches. The cache has four slots of 2,048
texels, each in even and odd banks, so that the four texels of a bilinear
pixel come in one clock.

**Turned triangles.** A turned row crosses many texture rows, so a row
cache does not serve it. `mst_rast_aff` draws one `AFFINE` quad in one
band, once the pixel pipeline's queue is empty:

* its texel cache holds 128 **tiles** of 16 x 8 texels, direct mapped
  (128 texels each way), in four banks by the texels' column and row
  parities: a bilinear pixel reads one texel of each bank in a clock. A
  miss drops the pixels behind it, reads the tile and issues the pixel
  again. A pixel's four tiles lie in four different slots, so its own
  fill never evicts another of them. The tags are cleared at each frame;
* the band is walked in **column chunks** of 64 pixels (32 where a step
  reaches 2 texels a pixel, 16 from 4), so that the rows of a chunk span
  at most about 128 texels, the cache's reach, and reuse the tiles the
  rows above them read. The chunks change no pixel;
* the texels enter the pixel pipeline at the stage where the
  interpolations start, so the arithmetic is the quads'.

The tile size and the chunks come from measurements on large turned
pictures drawn smaller than their textures, where nearly every tile is
read once: with 8 x 8 tiles and whole rows a miss costs 92 clocks and
misses take 73 % of the time (19.6 ms for the bench's `turned-big`); the
chunks alone give 18.9 ms; the 16 x 8 tiles, half the misses at 118
clocks each, 15.0 ms.

# 4. Sharing the DDR ports with the scanout

The rasterizer reads textures on both ports and writes the page on `ram1`,
with the bandwidth the scanout leaves. `menu.sv` puts one `mst_rast_arb` on
each port, after the other arbiters: on `ram1` after the compositor and the
DDR3 clear, on `ram2` after ALSA and the picture layers. Those primary
masters see only their own read beats, as without the rasterizer.

The rasterizer's command goes on a port only when:

* no primary master presents a command, and no write burst of theirs is
  under way;
* the port's pacer allows it: 1.25 clocks per beat after every read burst,
  the 853 MB/s cap;
* the frame's rate cap is paid: each of its bursts adds its beats to a
  debt paid back 4 / `n` a clock;
* **the hold is off**: the port's scanout is at least 2 output lines ahead
  of the display, or has nothing left to fetch;
* the routing FIFO has room (section 5).

A primary master therefore waits for one of the rasterizer's commands at
most. That alone is not enough: a line's fetch is several commands, and
when each of them waits behind a 64-beat burst the fetcher slowly falls
behind, from three lines ahead to one, until a line comes late. That is
what the **hold** prevents: the compositor tells each port's arbiter when
its fetchers are short of lines (`tight1` for `ram1`, `tight2` for `ram2`),
and the rasterizer then gets no new command there. In the bench a port is
short of lines 0.1 to 0.2 % of the time in most scenes, 1 to 4 % with a
video shrunk, 8 to 17 % with a background shrunk 3x: the hold costs the
rasterizer little.

# 5. Design rules

These are the traps this design has to avoid; a change must keep them.

* **Two band ends must not come in a row.** The pixel pipeline ends a band
  (`mark`) when it has drained and the next copy is free; the write-out
  takes the band a clock after its `band_done`. A second `band_done` on
  the very next clock would hide the first: the write-out would take the
  second band only, the first one's copy would stay busy, and the
  pipeline would wait for it forever. It takes an empty band (no pixel to
  wait for) right after a band slower to draw than the one before it was
  to write out: a page whose lower part has no quad, after new textures.
  So a band's end waits for the clock after a `band_done`; it costs a
  clock a band at most.
* **The routing FIFO must never overflow.** Read data comes back in order,
  and `mst_rast_arb` routes it by a FIFO of 16 bursts in flight, the
  primary masters' and the rasterizer's. The rasterizer alone can keep 12
  in flight on `ram2` (its row fetcher and its tiles), the picture layers
  and ALSA 7: an overflow would hand beats to the wrong master. It is
  granted only while its own bursts leave room for one more and for all of
  the primary masters' (`A_MAX`: 8 on `ram1`, 7 on `ram2`).
* **Pixels of one band row are read-modify-write.** A quad's row is drawn
  only once its texels have landed, its band copy is not being written
  out, and no pixel of the same band row is still in the pipeline: a later
  quad must read what an earlier one wrote. Consecutive pixel rows lie on
  different band rows, so they go back to back.
* **A frame always ends.** The watchdog stops a frame that draws no pixel
  and moves no beat for 2^24 clocks (126 ms), with nothing left on the
  port, and reports it (state bit 1): the rasterizer goes back to its
  control block instead of staying lost until the core's next load.
* **No DSP block in the pixel pipeline.** The 23 products of a pixel are
  9 x 4 and 8 x 4 partial products summed in the next stage, in logic
  (`multstyle = "logic"`); the sequencer's products share one
  shift-and-add multiplier (12 clocks). The compositor's filters use most
  of the DSP blocks. The rasterizer uses one, for the tiles' addresses.
* **Register what crosses the ports.** The device is nearly full, and
  `clk_mem` (133.33 MHz) fails first on paths from a port's acceptance or
  read data into a master's counters. `mst_port_reg` on each port
  registers both; the arbiters keep their FIFOs' heads in registers; the
  compositor counts a burst from its request, not its acceptance; the row
  cache's tag compares are registered.

# 6. Exactness

The model (`model/mst_raster.c`) is the reference: the RTL matches it bit
for bit[^model]. Its per-pixel arithmetic is the software
renderer's[^sw], and `make -C model test` checks it against a
transcription of those functions:

* `mst_r_lerp` is `lerp_texel` per channel (every value and weight); two
  steps of it are `bilinear` (llvmpipe's 8-bit filtering, the horizontal
  interpolations first);
* `mst_r_mul255` is `mul255` (every pair);
* `mst_r_blend` is `blend_k` (2,000,000 random pixels, alpha 0 and 255
  included): source-over with and without the kept alpha, and the copy;
* the taps are `Sampler::taps` on 24.8 coordinates: clamped, the second
  tap equal to the first at the edges.

What may differ from the software renderer is a quad's **coordinates**,
stepped in 16.16: nearest columns are the software's own stepping, but
rows and bilinear taps (which it computes in `f32`) may differ by a 1/256
weight step, or by a texel at a rounding edge.

# 7. Speed

Measured on the DE10-Nano at 1920x1080 with `mstraster` (`make -C tools`),
every frame's CRC equal to the model's:

* **bare**: the compositor reads nothing;
* **half page**: the compositor shows the 960x540 page magnified 2x
  (124 MB/s on `ram1`), the usual case;
* **1080p page**: the compositor scans a 1920x1080 page out (498 MB/s on
  `ram1`) and MiSTerStation runs.

| Scene | Layer-pixels | Bare | Half page | 1080p page |
|---|---|---|---|---|
| `bilin-1x`: 4 blended bilinear 960x540 layers, 1:1 | 2.07 M | 15.7 ms | 15.7 ms | 15.8 ms |
| `bilin-up` (1:2), `nearest-1x` | 2.07 M | | 15.7 ms | |
| `bilin-down` (2:1, 33 MB of texels) | 2.07 M | | 26.1 ms | |
| `batocera`: a theme's motion frame (two 1280x720 pictures cross-fading, a 1920x1080 overlay, panels, logos, text; 111 quads) | 1.89 M | 16.0 ms | 17.0 ms | 22.8 ms |
| `batocera-lv`: the same with a half-size overlay | 1.89 M | | 15.1 ms | |
| `turned`: a wheel of 14 turned logos over a picture | | | 9.6 ms | |
| `turned-big`: large turned pictures | | | 15.3 ms | |
| `empty-tail`: eight solid layers over rows 0 - 99, empty bands below | | | 7.85 ms | |

* **Blended bilinear quads draw at 132 Mpx/s**, 99 % of a pixel a clock;
  the per-row and per-band overheads are the last 1 %.
* **Minified textures are bound by bandwidth**: 2:1 draws 80 Mpx/s, for
  about 1.3 GB/s of texels on the two ports. A half-size version of a
  large picture is worth making.
* **The CPU pays for the bandwidth**: its `memcpy`, 219 to 235 MB/s beside
  the half page, falls by 18 to 51 % while the core draws frames back to
  back.

The rate cap, with a 1080p page scanned out and frames back to back:

| Cap `n` (MB/s a port) | `batocera` | `bilin-1x` | Late lines in 6 s | the same with the CPU's `memcpy` |
|---|---|---|---|---|
| none (853) | 22.8 ms | 15.8 ms | 1 - 6 | 811 - 1,075 |
| 8 (533) | 31.5 ms | 17.8 ms | 0 | 48 |
| 12 (356) | 47.9 ms | 29.6 ms | 0 | 0 |
| 16 (267) | 61.7 ms | 38.4 ms | 0 | 0 |
| 24 (178) | 94.9 ms | 58.6 ms | 0 | 0 |

These rates were measured with the hold off. The cap is what protects a
full-size page when the CPU loads the DDR too, since the hold cannot give
back what the DDR3 itself has no room for. Beside a half page no cap is
needed: the synthetic scenes give no late line, with the CPU's `memcpy` on
top.

# 8. Verification

* **The model's tests** (`just model`): the arithmetic above, the
  packing, the rules, whole frames of every synthetic scene.
* **The bench** (`just raster`, Verilator): the rasterizer behind both
  arbiters, a DDR model per port with random waits, latencies and gaps,
  and on each port a primary master whose data is checked. Every pixel is
  compared with the model, with the status words, and every write must
  fall in the area or the status. It draws the synthetic scenes, 40 random
  lists, 12 lists of random turned triangles, refused frames, an empty
  list, a 1,024-wide area, pages with empty bands after full ones, a stale
  control block at the start, and capped frames, whose beats on each port
  must stay under the cap.
* **Its knobs** (environment): `MST_BUSY`, `MST_GAP` (percent) and
  `MST_LAT` (clocks) load the DDR; `MST_STOP` and `MST_STOP_LEN` set the
  hold for random runs; `MST_AIN` the primary masters' bursts in flight;
  `MST_SEED`; `MST_ONLY` the frames whose label starts with it;
  `MST_LIMIT` a frame's clocks. `just raster-fast` (`MST_FAST=1`) runs the
  throughput scenes on a DDR without waits. Under extreme latencies
  (3,000 clocks, the port busy 70 %) turned frames outlast the default
  60 M clocks: slow, not stopped.
* **On the board**, `mstraster run SCENE` checks each frame's CRC against
  the model run on the ARM.

The rasterizer's resources and timing are in the [design](design.md),
"Build".

[^study]: MiSTerStation: a textured-quad rasterizer in the MiSTer's FPGA
[^sw]: MiSTerStation's software renderer
[^abi]: Compositor descriptor ABI
[^rtl]: The rasterizer's RTL
[^model]: The rasterizer's reference model and synthetic scenes
