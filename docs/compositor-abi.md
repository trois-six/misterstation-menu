---
type: Reference
title: Compositor descriptor ABI
description: "The descriptor table MiSTerStation writes in DDR to drive the menu core's compositor (version 1.7; the 2.0 core without the sprite layer), layer 2's descriptor beside it (the background's twin), the sprite block it points to (up to 64 sprites, 8 a line, with their palettes), the regions its layers must lie in, the status block the core writes back (with the memory clears' status and, from the 2.2 core, the last underrun events), the two DDR ports it reads through, and the exact pixel formulas of every layer, the bilinear background's and the sprites' included."
tags: [abi, compositor, descriptor, mister, fpga, video, yuv, bilinear, sprites, layer2, cross-fade]
status: draft
generated: { by: claude-code/claude-opus-5-5, at: 2026-12-09T18:00:00Z }
sources:
  - { id: rtl, resource: ../rtl/mst/mst_compositor.sv, title: "Compositor RTL (descriptor parsing, fetcher, blending)" }
  - { id: bg, resource: ../rtl/mst/mst_bg_layer.sv, title: "The background layer's pixel path, nearest or bilinear (1.5)" }
  - { id: ram2, resource: ../rtl/mst/mst_ram2_arb.sv, title: "The second DDR port, shared with ALSA (1.5)" }
  - { id: spr, resource: ../rtl/mst/mst_spr_fetch.sv, title: "The sprite layer's memory side: list, spans, row cache, fetching on both ports (1.6)" }
  - { id: sprl, resource: ../rtl/mst/mst_spr_layer.sv, title: "The sprite layer's pixel side: span walker, row cache data, sampler (1.6)" }
  - { id: clear, resource: ../rtl/mst/mst_ddr_clear.sv, title: "The DDR3 clear at the core's load" }
  - { id: model, resource: ../model/mst_ref.c, title: "Bit-exact reference model" }
  - { id: abi-h, resource: ../model/mst_abi.h, title: "ABI constants (C header)" }
  - { id: main, resource: "https://github.com/MiSTer-devel/Main_MiSTer/blob/7912f7693a2328ef5b53ac83be74d5c99b932a47/video.cpp", title: "Main_MiSTer video.cpp (FB_ADDR, video_fb_enable, fb_cmd)" }
---

# Compositor descriptor ABI (version 1.7, core 2.2)

> **Core 2.0** (the rasterizer's phase P4, 2026-12-07): the sprite layer
> (1.6) is removed, the rasterizer (`rasterizer.md`) drawing what it
> showed. The table keeps its layout and version (1.7: the core accepts
> any table of major version 1); a 2.0 core ignores the sprite block's
> words (`0x018`, `0x01C`: no sprite drawn, no source read, state bits 13
> and 14 never set), and its status reports version `0x00020000`. A
> reader tells a 2.0 core by the status's major version: everything of
> 1.7 and of the rasterizer (1.8-draft) is there, the sprites are not.
> The sections on the sprite block and the sprites' formulas below
> describe the 1.6 and 1.7 cores. **Core 2.1** (P3) adds the
> rasterizer's turned triangles (the AFFINE op, `rasterizer.md` section
> 9) and reports `0x00020001`; the compositor's table and layers are
> 2.0's.

The menu core composes up to five layers into the HDMI picture, after
the scaler: a background image, layer 2 (1.7: a second picture, the
background's twin right over it), a video (planar YUV 4:2:0), sprites
(1.6) and the UI (by default Main's Linux framebuffer). MiSTerStation
describes them in a 256-byte table in DDR, which the core reads once per
frame, after the HDMI vertical sync, with the sprite block the table
points to; after each read the core writes a status block (40 bytes,
112 from the 2.2 core)[^rtl]. The constants are in
`model/mst_abi.h`[^abi-h]; the formulas below are the reference model's
(`model/mst_ref.c`), which the RTL matches bit for bit[^model].

## Addresses

| What | Physical address | Size |
|---|---|---|
| Descriptor table | `0x21800000` | 256 bytes |
| Status block (written by the core) | `0x21800100` | 40 bytes (2.2: 112) |
| Layer 2's descriptor (1.7, with the header's flag bit 2) | `0x21800200` | 64 bytes |
| Free for MiSTerStation's buffers | `0x21801000` - `0x21FFFFFF` | 8 MiB - 4 KiB |
| Free for MiSTerStation's buffers | `0x237BB000` - `0x23FFFFFF` | 8.27 MiB |
| of which the board tools' region (`MST_TEST_ADDR`) | `0x23C00000` - `0x23FFFFFF` | 4 MiB |

The scaler (`ascal`) uses `0x20000000` - `0x217FFFFF` (three 8 MiB
buffers), Main's three framebuffers `0x22000000` - `0x237BAFFF`
(`FB_ADDR`, three times 1920x1080x4 bytes)[^main], and the cores
`0x24000000` - `0x3FFFFFFF`, which the menu core clears with zeros when it
is loaded (1.3; the official menu core clears it while Main hides its
framebuffer)[^clear]. The two free regions are touched by nobody else
while the menu core runs. They are reached through
`/dev/mem` (`mmap` of the physical address; the mapping is uncached,
`O_SYNC` changes nothing for addresses outside Linux's RAM).

The board tools (`mstctl`, `devmem_bw`) write their test layers in the
last 4 MiB of BUF1, after MiSTerStation's video ring (8 x 512 KiB from
`0x237BB000`, to `0x23BBAFFF`): MiSTerStation keeps its buffers out of
that region.

## Rules

* Little-endian 32-bit fields. Unknown or reserved bits and fields are
  written as zero.
* **Sequence lock.** `seq` is odd while the table is being written:
  write `seq + 1` (odd), then the fields (layer 2's descriptor at `0x200`
  included, 1.7), then `seq + 2` (even), with a
  memory barrier (`dmb`) between the three steps. The core reads the table,
  then `seq` again, and uses the table only when both reads of `seq` are
  equal and even. A torn read keeps the previous frame's configuration.
* The core uses the table only while `MAGIC`, version major 1 and
  `ENABLE` are set, **and** Main shows the Linux framebuffer (the menu's
  status bit 5, set by `video_fb_enable`), **and** `LFB_GUARD` is zero or
  matches Main's framebuffer size. Otherwise it behaves as the official
  menu: Main's framebuffer, opaque, in Main's window, or the scaler's
  picture of the menu's noise
  when Main's framebuffer is off.
* A new table applies to a whole frame: the first frame that starts after
  the core read it. The status block tells which `seq` is in use; a buffer
  referenced by an older `seq` can be reused once `applied seq` moved past
  it (page flipping, video frame queues).
* Coordinates and sizes are 12-bit (0 - 4095). The output is
  `W` x `H` = the active size of the HDMI mode (the core composes at the
  scaler's output, in HDMI pixels; Main's framebuffer window is in the
  same pixels). Destination rectangles are in
  output pixels and may extend past the output; a layer cannot start left
  of or above the output (clip with `offs_x` / `offs_y` instead).
* Bases and strides: RGB layers, multiples of the pixel size; video
  planes, any byte. Limits: RGB layer source width 2040 pixels; video
  luma width 2032 (chroma 1016). Wider lines are cut.
* **Regions (1.2, extended in 1.4).** Every enabled layer the core reads
  from the table (not a `FOLLOW_LFB` UI, which reads Main's framebuffer)
  must lie in `0x21801000` - `0x3FFFFFFF`: the two free regions, Main's
  framebuffers between them and, from 1.4, the cores' DDR3 after them
  (1.2 and 1.3: up to `0x23FFFFFF`). The cores' DDR3 is free while the
  menu core runs (Main maps it for a running core only: save states,
  files loaded into it), and the core clears it with zeros when it is
  loaded: what MiSTerStation writes there before state bit 11 is set
  may be cleared: from `base` to the end of its last line,
  `base + (src_h - 1) * stride + src_w * bytes per pixel` (each video
  plane with its own size and stride), and it must have a source size
  (`src_w` and `src_h` not 0). A layer outside is left out of the frame
  and the status block's state bit 8 (UI), 9 (background) or 10 (video)
  is set: a corrupt or stale table cannot make the core read elsewhere.
* Any vertical and horizontal scale works: a video shrunk 8x vertically
  is fetched one output line ahead of the display (the core keeps the
  two lines of the line on screen and of the next one).
* The core never reads more than 4 beats per 5 clocks of each of its
  ports on average (853 MB/s), whatever the table asks. From 1.5 it
  reads through two ports: the table, the status block, the UI and the
  video through the core's own (`ram1`), the background through the
  second (`ram2`), which it shares with ALSA, whose reads go first[^ram2].
  So the background no longer takes the UI's bandwidth: a full-width
  XRGB8888 background (7,680 bytes a line at 1080p) fits under a 1:1
  1080p UI and a video, which together would need about 18.4 KB a line
  from one port (12.6 KB at most). From 1.6 the sprites read through both
  ports, with what the UI and video (port 1) and the background (port 2)
  leave: each sprite burst waits until the port's primary master presents
  nothing and its pacing allows, and the primary master then waits as
  long; the cap holds for both together[^spr].

## Table layout

### Header (0x000)

| Offset | Field | |
|---|---|---|
| 0x000 | `MAGIC` | `0x4354534D` ("MSTC") |
| 0x004 | `VERSION` | major 1 in the high half, minor in the low half (`0x00010005`; the core accepts any minor) |
| 0x008 | `seq` | sequence lock, see above |
| 0x00C | `flags` | bit 0 `ENABLE`, bit 1 `VIDEO_ABOVE_UI`, bit 2 `LAYER2` (1.7: the descriptor at `0x200` is valid; reserved, written as zero, before) |
| 0x010 | `bg_color` | `0x00RRGGBB`, under every layer |
| 0x014 | `lfb_guard` | 0, or Main's framebuffer `width \| height << 16` |
| 0x018 | `spr_list` | 1.6: physical address of the sprite block (8-byte aligned; bits 2:0 ignored); reserved (0) before |
| 0x01C | `spr_ctrl` | 1.6: bits 6:0 the sprites (0 - 64, more taken as 64; 0: no sprite layer), bits 10:8 the palettes (0 - 4, more taken as 4); reserved (0) before |

### RGB layers: UI (0x020) and background (0x060), 64 bytes each

| Offset | Field | |
|---|---|---|
| +0x00 | `ctrl` | bit 0 `EN`; bit 1 `FOLLOW_LFB` (UI only); bits 6:4 `FMT`; bit 8 `SWAP_RB`; bit 9 `BILINEAR` (background only, 1.5; reserved on the UI); bits 23:16 `OPACITY` |
| +0x04 | `base` | physical byte address |
| +0x08 | `stride` | bytes, bits 15:0 |
| +0x0C | `src` | `width \| height << 16` |
| +0x10 | `dst_pos` | `x \| y << 16` |
| +0x14 | `dst_size` | `w \| h << 16` |
| +0x18 | `step_x` | unsigned 16.16, source pixels per output pixel |
| +0x1C | `step_y` | |
| +0x20 | `offs_x` | signed 16.16, source position of the first output pixel |
| +0x24 | `offs_y` | |
| +0x28 | reserved | 24 bytes |

`FMT`: 0 XRGB8888 (opaque), 1 ARGB8888 (straight alpha), 2 ARGB8888
premultiplied, 3 RGB565 (opaque), 4 ARGB1555 (1-bit alpha). Pixels are
little-endian `u32 0xAARRGGBB` / `u16 RRRRRGGGGGGBBBBB` /
`u16 ARRRRRGGGGGBBBBB`; `SWAP_RB` exchanges red and blue.

### Layer 2 (1.7): at `DESC_ADDR + 0x200`, 64 bytes

Laid out as the background layer above (`ctrl` with `EN`, `FMT`,
`SWAP_RB`, `BILINEAR`, `OPACITY`; `base`, `stride`, `src`, `dst_pos`,
`dst_size`, steps and offsets), the same formats, rules and pixels,
composed right over the background: two pictures under the UI, the lower
in the background layer and the upper in layer 2 (a cross-fade: the
outgoing picture fading out, the incoming one over it fading or sliding
in; at the next step the table swaps the two addresses). The core reads
it in the same vertical blank as the table, one burst of 8 beats after
the table's 32 and before the second read of `seq` (the sequence lock
covers it), and uses it only while the header's flag bit 2 (`LAYER2`) is
set: a writer of 1.6 or earlier writes that bit as zero, so whatever lies
at `0x200` is ignored. It must lie in the regions (state bit 15 when it
does not), as every layer. It reads through the second port behind the
background: the background's fetcher first, layer 2's with what it
leaves, one pace for both (853 MB/s at most for the port), the sprites
after both. Two 1280x720 XRGB8888 pictures stretched to 1920x1080 read
about 6.8 KB a 1080p line together (443 MB/s), two 1920x1080 ones 15.4 KB:
more than the port carries (12.6 KB), so lines would be left without
them (underruns).

`BILINEAR` (1.5, the background layer; 1.7, layer 2 too): the layer is sampled bilinearly[^bg],
as the video's planes, in every format: a camera position may be a
fraction of a pixel (`offs_x`, `offs_y`) and a zoom is smooth. Each
output line then needs two source lines (the top and the bottom one of
its position), which the core fetches once each, as for the video. With
the bit clear the layer is nearest, exactly as in 1.4 and earlier; with
the bit set and whole-pixel positions (`step` a multiple of `0x10000`,
`offs` too) the picture is the nearest one, bit for bit. Bilinear sampling
interpolates every channel separately, alpha too: a straight-alpha
(`FMT` 1, 4) source then bleeds the colour of transparent pixels into
its edges, a premultiplied one (`FMT` 2) does not.

`FOLLOW_LFB` (UI): base, stride, size and pixel layout come from Main's
framebuffer registers (`LFB_*`, what Main programmed with `fb_cmd` or for
the console); for a 32 bpp framebuffer `FMT` 0 - 2 still chooses how the
top byte is used (MiSTerStation writes alpha there); a 16 bpp framebuffer
is RGB565 or ARGB1555 as Main set it; an 8 bpp framebuffer (`fb_cmd`
format 8) is shown through its palette, 256 `0x00RRGGBB` entries 4 KiB
below it, opaque, as the official menu's scaler shows it. With `dst_size` = 0 the UI goes in
Main's window (`LFB_HMIN..HMAX`, `LFB_VMIN..VMAX`) with
`step = (src << 16) / dst` and `offs = step / 2`, the core's default.

### Video layer (0x0A0), 64 bytes

| Offset | Field | |
|---|---|---|
| +0x00 | `ctrl` | bit 0 `EN`; bits 6:4 `FMT` (0 = I420, others disable the layer); bits 23:16 `OPACITY` |
| +0x04 | `base_y` | |
| +0x08 | `base_u` | |
| +0x0C | `base_v` | |
| +0x10 | `strides` | luma bits 15:0, chroma bits 31:16 |
| +0x14 | `src` | luma `width \| height << 16`; chroma is `(w + 1) / 2` x `(h + 1) / 2` |
| +0x18 | `dst_pos` | |
| +0x1C | `dst_size` | |
| +0x20 | `step_x` | luma, unsigned 16.16 |
| +0x24 | `step_y` | |
| +0x28 | `offs_x` | luma, signed 16.16, pixel centres at integers |
| +0x2C | `offs_y` | |
| +0x30 | `cstep_x` | chroma |
| +0x34 | `cstep_y` | |
| +0x38 | `coffs_x` | |
| +0x3C | `coffs_y` | |

Chroma has its own steps and offsets so that MiSTerStation chooses the
siting. For a centred scale of `sw` to `dw` (`mst_scale_centered`):
`step = (sw << 16) / dw`, `offs = step / 2 - 0x8000`; chroma
`cstep = step / 2` and `coffs = offs / 2` (MPEG-2 / H.264, left-sited) or
`offs / 2 - 0x4000` (JPEG / MPEG-1, centred) horizontally,
`offs / 2 - 0x4000` vertically.

### Sprite block (1.6)

At `spr_list`: 64 sprite descriptors of 64 bytes (4 KiB; the first
`spr_count` are read), then at `spr_list + 0x1000` the palettes, 1 KiB
each (256 little-endian `u32 0xAARRGGBB`). The core reads the
descriptors and the palettes in the same vertical blank as the table,
every frame: the block is part of the table's state. Write a new block
elsewhere and point the table at it (double buffering), as for the
layers' buffers; a block referenced by the `applied seq` must not
change. The whole block, `0x1000 + spr_npal * 0x400` bytes, must lie in
the regions (`0x21801000` - `0x3FFFFFFF`); otherwise there is no sprite
layer that frame and state bit 13 is set.

A sprite descriptor is laid out as an RGB layer (64 bytes)[^spr]:

| Offset | Field | |
|---|---|---|
| +0x00 | `ctrl` | bit 0 `EN`; bits 6:4 `FMT`; bit 8 `SWAP_RB`; bit 9 `BILINEAR`; bits 11:10 `PAL` (palette 0 - 3, `FMT` 6 and 7); bits 23:16 `OPACITY` |
| +0x04 | `base` | physical byte address of the source |
| +0x08 | `stride` | bytes, bits 15:0 |
| +0x0C | `src` | `width \| height << 16` |
| +0x10 | `dst_pos` | `x \| y << 16` |
| +0x14 | `dst_size` | `w \| h << 16` |
| +0x18 | `step_x` | unsigned 16.16 |
| +0x1C | `step_y` | |
| +0x20 | `offs_x` | signed 16.16 |
| +0x24 | `offs_y` | |
| +0x28 | reserved | 24 bytes |

`FMT`: 0 - 4 as the RGB layers (XRGB8888, ARGB8888, premultiplied
ARGB8888, RGB565, ARGB1555), and

* 5 ARGB4444: little-endian `u16 AAAARRRRGGGGBBBB`, straight alpha, a
  4-bit `v` decoded as `v << 4 | v`;
* 6 PAL8: an 8-bit index into palette `PAL`, its entries straight alpha;
* 7 PAL8 premultiplied: the same, its entries premultiplied.

`SWAP_RB` exchanges red and blue in every format, palette entries
included. The 16-bit and 8-bit formats are the sprites' bandwidth: a
480-pixel row is 480 bytes in PAL8, 960 in ARGB4444, 1,920 in ARGB8888
(two sprites side by side: a row is at most 1 KiB, below).

**Rules.**

* A sprite is drawn when `EN` is set, its source has a size, it lies in
  the regions (from `base` to the end of its last row, as a layer), its
  rows fit the core's row cache (`width` x bytes per pixel, plus
  `base & 7` when `stride` is a multiple of 8, else plus 7, at most
  1,024 bytes: 256 pixels of 32 bits, 509 of 16, 1,017 of 8 in the worst
  case; 256, 512 and 1,024 with 8-byte aligned rows), and, for `FMT` 6
  and 7, its palette is loaded (`PAL < spr_npal`). An enabled sprite that
  is not drawn sets state bit 14.
* **Spans.** The spans of output line `y` are the first 8 drawn sprites,
  in list order, whose rows `dst_y` - `dst_y + dst_h - 1` hold `y`; the
  others are left out of that line. A walker goes along the line: at
  pixel `x` it starts the next span when that span's `dst_x <= x` (one
  span a pixel), which then draws its pixel `n` at `x + n`, from `x` until
  `dst_x + dst_w`. A span that starts cuts the one before it, which does
  not come back. **List the sprites by increasing `dst_x`**: each span
  then starts at its `dst_x`; two spans starting at the same `x` make the
  second start a pixel later (at its own pixel 0). Sprites of one line
  that overlap need not be sorted otherwise: the later one in the list
  covers the earlier one from its start to the earlier one's end. A
  sprite cannot start left of or above the output: clip with `offs_x`,
  `offs_y`, as a layer.
* **Order.** The sprite layer lies right under the UI: background,
  video, sprites, UI; with `VIDEO_ABOVE_UI` background, sprites, UI,
  video.
* **Late rows.** The core keeps the sprites' rows in a row cache and
  fetches them ahead of the display. A span whose rows have not arrived
  in time is left out of its line and counts as an underrun line, the
  other spans and layers are drawn[^sprl].

**Pixels.** A sprite's pixel `n` of line `y` takes the background's
positions with `ax = offs_x + n * step_x`, `ay = offs_y + (y - dst_y) *
step_y`, its source `width`, `height` and `stride`: nearest, or bilinear
with `BILINEAR` (the four neighbours decoded, then each channel
interpolated, alpha too); with whole-pixel positions the bilinear sprite
is the nearest one, bit for bit. It is blended with the sprite's
`OPACITY`, as premultiplied for `FMT` 2 and 7.

### Colour matrix (0x0E0), 32 bytes

| Offset | Field |
|---|---|
| 0x0E0 | `c_ry \| c_ru << 16` |
| 0x0E4 | `c_rv \| c_gy << 16` |
| 0x0E8 | `c_gu \| c_gv << 16` |
| 0x0EC | `c_by \| c_bu << 16` |
| 0x0F0 | `c_bv \| y_off << 16` (`y_off` bits 23:16) |
| 0x0F4 | reserved, 12 bytes |

Signed Q13 coefficients (8192 = 1.0). Presets in `mst_ref.c`:

| Matrix | `y` | `rv` | `gu` | `gv` | `bu` | `y_off` |
|---|---|---|---|---|---|---|
| BT.601 limited | 9539 | 13075 | -3209 | -6660 | 16525 | 16 |
| BT.709 limited | 9539 | 14686 | -1747 | -4366 | 17305 | 16 |
| BT.601 full (JPEG) | 8192 | 11485 | -2819 | -5850 | 14516 | 0 |

(`c_ry = c_gy = c_by = y`, `c_ru = c_bv = 0`.)

## Status block (0x100, written by the core, 40 bytes; 2.2: 112)

| Offset | Field | |
|---|---|---|
| 0x100 | magic | `0x5354534D` ("MSTS") |
| 0x104 | version | `0x00010007` (the core's ABI version), `0x00020000` from the 2.0 core (no sprite layer), `0x00020001` from 2.1 (the rasterizer's turned triangles), `0x00020002` from 2.2 (the underrun events) |
| 0x108 | frame | frames since the core started |
| 0x10C | applied seq | `seq` of the table in use |
| 0x110 | state | bit 0 table in use, 1 Main shows the framebuffer, 2 `LFB_EN`, 3 last read torn, 4 guard mismatch, 5 bad magic or version, 6 `ENABLE` clear, 7 noise background, 8 UI layer outside the regions, 9 background layer outside the regions, 10 video plane outside the regions (bits 8 - 10: 1.2), 11 the DDR3 from `0x24000000` to `0x3FFFFFFF` cleared since the core's load, 12 the SDRAM add-on's first 32 MiB cleared since the core's last reset (bits 11 - 12: 1.3), 13 the sprite block outside the regions (no sprites), 14 a sprite left out (outside the regions, rows too long, palette not loaded) (bits 13 - 14: 1.6), 15 layer 2 outside the regions (1.7) |
| 0x114 | underruns | output lines shown before the data of one of their layers had arrived (that layer is left out of the line, the others are drawn; 1.6: a sprite span whose rows were late, or a line whose spans were not prepared in time) |
| 0x118 | output size | the HDMI mode's active `W \| H << 16`, as measured |
| 0x11C | Main's framebuffer size | `width \| height << 16` |
| 0x120 | checksum | of the last composed frame (before the OSD): the CRC-32 of zlib / IEEE 802.3 (reflected, polynomial `0xEDB88320`, initial value and result inverted) of its active pixels in raster order as the bytes R, G, B, i.e. zlib's `crc32(0, frame, W * H * 3)` of the frame as packed RGB24 (`mst_frame_checksum`) |
| 0x124 | clear length | 1.3: the DDR3 clear's length in 133.33 MHz clocks, from its first write; it counts while the clear runs and stays once bit 11 is set (about 73.4 M, 0.55 s, with a free port) |
| 0x128 | event count | 2.2: underrun events since the core started (see below); written after the events |
| 0x12C | reserved | zero |
| 0x130 | events | 2.2: the last four underrun events, 16 bytes each, event `n` at `0x130 + 16 * (n % 4)` |

**Underrun events (2.2).** An event is a run of consecutive late lines
of one frame (the lines the counter at 0x114 counts): it ends at the
next line on time or at the frame's end. Each one, in four words:

| Offset | Bits | Field |
|---|---|---|
| +0x0 | 0 - 11 | its first line |
| | 12 - 23 | its length in lines (saturated at 4095) |
| | 24 - 27 | the layers late on one of its lines: bit 0 the UI, 1 the background, 2 layer 2, 3 the video |
| | 28 - 31 | the layers one of its lines shows, likewise |
| +0x4 | | the frame (as at 0x108) of its first line |
| +0x8 | 0 - 15 | the core's port: the longest wait for read data since the last line on time, in 133.33 MHz clocks (saturated): clocks with read data owed (or a read command waiting) and none arriving |
| | 16 - 31 | the second port's, likewise |
| +0xC | 0 - 11 | the line being fetched at its first line |
| | 12 - 16 | the fetch state machine's state then (`st` of `mst_compositor.sv`) |
| | 17 | the UI layer magnified (a half-size page) |
| | 18 | the rasterizer drew since the last line on time |

The core writes the events and then their count once per frame, with the
rest of the block: an event is there by the status of the frame after
its last line. A reader that reads the count, then the events since the
count it read last, misses none while there are at most four between
two reads; the frame word tells an event overwritten meanwhile. The
core cannot see the HPS's own accesses (MiSTerStation's uploads): the
ports' waits show how long the memory kept the scanout's data back,
whoever held it.

The block is written once per frame, after the table is read, a few
microseconds after the HDMI vertical sync; the checksum is always the
frame's that just ended (at SD pixel clocks the core waits for it).

**Versions.** 1.1 changed only the checksum: 1.0's
`h = rotl(h, 1) ^ 0x00RRGGBB` (from 0) cancelled on repeated lines,
since a line of a multiple of 32 pixels returns the rotation to where it
started (a 960x540 framebuffer upscaled 2x, or a uniform frame,
checksummed to 0), and ignored the order of the lines[^rtl]. A tool
compares checksums only with a core of version 1.1 or later. 1.2 leaves
out the layers outside the regions (state bits 8 - 10) and composes
Main's 8 bpp framebuffers; a table that kept to the rules is shown as
by 1.1. 1.3 changes only the status block: state bits 11 and 12 and the
word at 0x124 report the memory clears the core makes when it is loaded
(the design notes, "Memory clears"); a reader of 1.2 ignores them, and
nothing has to wait for them (a game's launch does not, as with the
official menu core). 1.4 lets layers lie in the cores' DDR3 too
(`0x24000000` - `0x3FFFFFFF`, see "Regions"): MiSTerStation's camera
pages, drawn ahead there. A table that kept to the 1.2 regions is shown
as by 1.3. 1.5 reads the background layer through a second port
(`ram2`, shared with ALSA) and adds `BILINEAR` to its `ctrl` (bit 9,
reserved and written as zero before): a table of 1.4 or earlier is shown
as by 1.4, with more bandwidth left for the UI and the video. 1.6 adds
the sprite layer: `spr_list` and `spr_ctrl` at 0x018 and 0x01C,
reserved and written as zero before, so a table of 1.5 or earlier has no
sprites and is shown as by 1.5; state bits 13 and 14. 1.7 adds layer 2,
its descriptor at `0x200` and the header's flag bit 2, reserved and
written as zero before, so a table of 1.6 or earlier has no layer 2 and is
shown as by 1.6; state bit 15. The table's layout
is unchanged, and the core accepts any table of major version 1. The 2.0
core (status version `0x00020000`) removes the sprite layer: the
sprite block's words are ignored, and a table of 1.6 or 1.7 is shown as
by 1.7 without its sprites. 2.2 changes only the status block: the
underrun events from 0x128 (zero before), for a diagnosis of the
scanout's late lines.

## Pixel formulas

All integer; `>>` is an arithmetic shift (floor).

**Order**, bottom to top: `bg_color` (or, without a table and with
Main's framebuffer off, the scaler's picture of the menu's noise),
background layer, layer 2 (1.7),
video, sprites (1.6), UI (`VIDEO_ABOVE_UI`: background, layer 2, sprites,
UI, video).

**Positions.** For a layer, output pixel `(x, y)` inside its destination
rectangle has `n = x - dst_x`, `m = y - dst_y`,
`ax = offs_x + n * step_x`, `ay = offs_y + m * step_y` (32-bit,
wrapping).

* Nearest (RGB layers): `i = clamp(ax >> 16, 0, w - 1)`, 0 when
  `ax < 0`; the same for lines.
* Bilinear (video, and the background with `BILINEAR`):
  `i0 = clamp(ax >> 16, 0, w - 1)`, `i1 = i0 + 1`, except `i1 = i0`
  when `ax < 0` or `i0 = w - 1`; `f = (ax >> 8) & 255`; the same for
  lines (`j0`, `j1`, `fy` from `ay`). `i0` is the nearest `i`.

**Bilinear sample** of a plane (A, B: top line at `i0`, `i1`; C, D:
bottom line):

```
ht  = A * 256 + (B - A) * fx
hb  = C * 256 + (D - C) * fx
out = (ht * 256 + (hb - ht) * fy + 32768) >> 16
```

**YUV to RGB:**

```
y' = Y - y_off;  u' = U - 128;  v' = V - 128
R  = clamp((c_ry * y' + c_ru * u' + c_rv * v' + 4096) >> 13, 0, 255)
G, B likewise
```

**Pixel decoding:** 5-bit `v` becomes `v << 3 | v >> 2`, 6-bit
`v << 2 | v >> 4`, 4-bit (ARGB4444 sprites) `v << 4 | v`; XRGB8888 and
RGB565 have alpha 255, ARGB1555 255 or 0. The video's alpha is 255. The
RGB layers decode `FMT` 5 - 7 as 0 (transparent black), as before 1.6.

**Bilinear background** (1.5) and **bilinear sprites** (1.6): the four source pixels `(i0, j0)`,
`(i1, j0)`, `(i0, j1)`, `(i1, j1)` are decoded first (R, G, B, A), then
each of the four channels is the bilinear sample above with `A`, `B`,
`C`, `D` the channel of those pixels in that order. With `fx = fy = 0`
the result is the first pixel.

**Blending**, per channel, source `s` with alpha `a` over destination
`d`, layer opacity `op`:

```
op9   = op + (op >> 7)                 0..256
a_eff = (a * op9 + 128) >> 8           0..255
a9    = a_eff + (a_eff >> 7)           0..256
ws    = premultiplied ? op9 : a9
wd    = 256 - a9
out   = min(255, (s * ws + d * wd + 128) >> 8)
```

`a = 255` with `op = 255` gives `s`, `a = 0` gives `d` exactly
(premultiplied pixels with `a = 0` must have `s = 0`).

[^rtl]: Compositor RTL
[^bg]: The background layer's pixel path
[^ram2]: The second DDR port, shared with ALSA
[^spr]: The sprite layer's memory side
[^sprl]: The sprite layer's pixel side
[^clear]: The DDR3 clear at the core's load
[^model]: Bit-exact reference model
[^abi-h]: ABI constants
[^main]: Main_MiSTer video.cpp
