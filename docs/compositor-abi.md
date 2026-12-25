---
type: Reference
title: Compositor descriptor ABI
description: "The ABI between MiSTerStation and the menu core's compositor: the descriptor table MiSTerStation writes in DDR (the UI, the background, layer 2 and the video), its sequence lock, the regions the layers must lie in, the status block the core writes back, and the exact pixel formulas of every layer."
tags: [abi, compositor, descriptor, mister, fpga, video, yuv, bilinear, layer2, cross-fade]
status: draft
sources:
  - { id: rtl, resource: ../rtl/mst/mst_compositor.sv, title: "Compositor RTL (descriptor parsing, fetcher, blending)" }
  - { id: bg, resource: ../rtl/mst/mst_bg_layer.sv, title: "A picture layer's pixel path, nearest or bilinear" }
  - { id: ram2, resource: ../rtl/mst/mst_ram2_arb.sv, title: "The second DDR port, shared with ALSA" }
  - { id: clear, resource: ../rtl/mst/mst_ddr_clear.sv, title: "The DDR3 clear at the core's load" }
  - { id: model, resource: ../model/mst_ref.c, title: "Bit-exact reference model" }
  - { id: abi-h, resource: ../model/mst_abi.h, title: "ABI constants (C header)" }
  - { id: main, resource: "https://github.com/MiSTer-devel/Main_MiSTer/blob/7912f7693a2328ef5b53ac83be74d5c99b932a47/video.cpp", title: "Main_MiSTer video.cpp (FB_ADDR, video_fb_enable, fb_cmd)" }
---

# Compositor descriptor ABI (version 1.0)

The menu core composes up to four layers into the HDMI picture, after the
scaler: a background picture, layer 2 (a second picture, the background's
twin right over it), a video (planar YUV 4:2:0) and the UI (by default
Main's Linux framebuffer). MiSTerStation describes them in a 256-byte
table in DDR, which the core reads once per frame, after the HDMI vertical
sync; after each read the core writes a 112-byte status block[^rtl].

The constants are in `model/mst_abi.h`[^abi-h]; the formulas below are the
reference model's (`model/mst_ref.c`), which the RTL matches bit for
bit[^model]. How the core works is in the [design](design.md); the
rasterizer, which shares the table's page and the ABI's version, has its
own control block and command list ([the rasterizer](rasterizer.md)).

## Addresses

| What | Physical address | Size |
|---|---|---|
| Descriptor table | `0x21800000` | 256 bytes |
| Status block (written by the core) | `0x21800100` | 112 bytes |
| The rasterizer's status (written by the core) | `0x21800180` | 64 bytes |
| Layer 2's descriptor (with the header's flag bit 2) | `0x21800200` | 64 bytes |
| The rasterizer's control block | `0x21800400` | 64 bytes |
| Free for MiSTerStation's buffers | `0x21801000` - `0x21FFFFFF` | 8 MiB - 4 KiB |
| Free for MiSTerStation's buffers | `0x237BB000` - `0x23FFFFFF` | 8.27 MiB |
| of which the board tools' region (`MST_TEST_ADDR`) | `0x23C00000` - `0x23FFFFFF` | 4 MiB |

The scaler (`ascal`) uses `0x20000000` - `0x217FFFFF` (three 8 MiB
buffers), Main's three framebuffers `0x22000000` - `0x237BAFFF`
(`FB_ADDR`, three times 1920x1080x4 bytes)[^main], and the cores
`0x24000000` - `0x3FFFFFFF`, which the menu core clears with zeros when it
is loaded[^clear]. The two free regions are touched by nobody else while
the menu core runs. They are reached through `/dev/mem` (`mmap` of the
physical address; the mapping is uncached, `O_SYNC` changes nothing for
addresses outside Linux's RAM).

The board tools (`mstctl`, `devmem_bw`) write their test layers in the
last 4 MiB of the second free region (`MST_BUF1_ADDR`), after
MiSTerStation's video ring (8 x 512 KiB from `0x237BB000`, to
`0x23BBAFFF`): MiSTerStation keeps its buffers out of that region.

## Rules

* Little-endian 32-bit fields. Unknown or reserved bits and fields are
  written as zero.
* **Sequence lock.** `seq` is odd while the table is being written: write
  `seq + 1` (odd), then the fields (layer 2's descriptor at `0x200`
  included), then `seq + 2` (even), with a memory barrier (`dmb`) between
  the three steps. The core reads the table, then `seq` again, and uses
  the table only when both reads of `seq` are equal and even. A torn read
  keeps the previous frame's configuration.
* The core uses the table only while `MAGIC`, version major 1 and `ENABLE`
  are set, **and** Main shows the Linux framebuffer (the menu's status bit
  5, set by `video_fb_enable`), **and** `LFB_GUARD` is zero or matches
  Main's framebuffer size. Otherwise it behaves as the official menu:
  Main's framebuffer, opaque, in Main's window, or the scaler's picture of
  the menu's noise when Main's framebuffer is off.
* A new table applies to a whole frame: the first frame that starts after
  the core read it. The status block tells which `seq` is in use; a buffer
  referenced by an older `seq` can be reused once `applied seq` moved past
  it (page flipping, video frame queues).
* Coordinates and sizes are 12-bit (0 - 4095). The output is `W` x `H` =
  the active size of the HDMI mode (the core composes at the scaler's
  output, in HDMI pixels; Main's framebuffer window is in the same
  pixels). Destination rectangles are in output pixels and may extend past
  the output; a layer cannot start left of or above the output (clip with
  `offs_x` / `offs_y` instead).
* Bases and strides: RGB layers, multiples of the pixel size; video
  planes, any byte. Limits: RGB layer source width 2040 pixels; video luma
  width 2032 (chroma 1016). Wider lines are cut.
* **Regions.** Every enabled layer the core reads from the table (not a
  `FOLLOW_LFB` UI, which reads Main's framebuffer) must lie in
  `0x21801000` - `0x3FFFFFFF`, from `base` to the end of its last line,
  `base + (src_h - 1) * stride + src_w * bytes per pixel` (each video
  plane with its own size and stride), and it must have a source size
  (`src_w` and `src_h` not 0). A layer outside is left out of the frame
  and its state bit is set in the status block (8 the UI, 9 the
  background, 10 the video, 15 layer 2): a corrupt or stale table cannot
  make the core read elsewhere.
* The regions hold the two free ones, Main's framebuffers between them and
  the cores' DDR3 after them. The cores' DDR3 is free while the menu core
  runs (Main maps it for a running core only: save states, files loaded
  into it), but the core clears it with zeros when it is loaded: what is
  written there before the status's state bit 11 is set may be cleared.
* Any vertical and horizontal scale works: a video shrunk 8x vertically is
  fetched one output line ahead of the display (the core keeps the two
  lines of the line on screen and of the next one).
* The compositor never reads more than 4 beats per 5 clocks of each of its
  two DDR ports on average (853 MB/s, 12.6 KB a 1080p line), whatever the
  table asks. The table, the status block, the UI and the video go through
  the first (`ram1`), the background and layer 2 through the second
  (`ram2`), which they share with ALSA, whose reads go first[^ram2].
  Layers that need more on a port than it carries lose lines (underruns,
  below).

**Version.** The table, the compositor's status block and the rasterizer's
status carry one version, major in the high half, minor in the low half:
1.0, `0x00010000`. The core accepts any table of major 1; a reader of the
status blocks checks the major too.

**Detecting the core.** The status block stays in DDR when another menu
core is loaded: its magic and version prove nothing alone. The core runs
when the block's frame counter moves.

## Table layout

### Header (0x000)

| Offset | Field | |
|---|---|---|
| 0x000 | `MAGIC` | `0x4354534D` ("MSTC") |
| 0x004 | `VERSION` | `0x00010000`: major 1 in the high half, minor in the low half (the core accepts any minor) |
| 0x008 | `seq` | sequence lock, see above |
| 0x00C | `flags` | bit 0 `ENABLE`, bit 1 `VIDEO_ABOVE_UI`, bit 2 `LAYER2` (the descriptor at `0x200` is valid) |
| 0x010 | `bg_color` | `0x00RRGGBB`, under every layer |
| 0x014 | `lfb_guard` | 0, or Main's framebuffer `width \| height << 16` |
| 0x018 | reserved | 8 bytes, written 0, ignored |

### RGB layers: UI (0x020) and background (0x060), 64 bytes each

| Offset | Field | |
|---|---|---|
| +0x00 | `ctrl` | bit 0 `EN`; bit 1 `FOLLOW_LFB` (UI only); bits 6:4 `FMT`; bit 8 `SWAP_RB`; bit 9 `BILINEAR` (the picture layers; reserved on the UI); bits 23:16 `OPACITY` |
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
little-endian `u32 0xAARRGGBB` / `u16 RRRRRGGGGGGBBBBB` / `u16
ARRRRRGGGGGBBBBB`; `SWAP_RB` exchanges red and blue.

`BILINEAR` (the background and layer 2): the layer is sampled
bilinearly[^bg], as the video's planes, in every format: a camera position
may be a fraction of a pixel (`offs_x`, `offs_y`) and a zoom is smooth.
Each output line then needs two source lines (the top and the bottom one
of its position), which the core fetches once each, as for the video. With
the bit clear the layer is nearest; with the bit set and whole-pixel
positions (`step` a multiple of `0x10000`, `offs` too) the picture is the
nearest one, bit for bit. Bilinear sampling interpolates every channel
separately, alpha too: a straight-alpha (`FMT` 1, 4) source then bleeds
the colour of transparent pixels into its edges, a premultiplied one
(`FMT` 2) does not. A 1:1 bilinear picture at a fraction of a pixel needs
a source one pixel wider and taller than its destination (1921x1081 for a
1080p screen), its right and bottom neighbours.

`FOLLOW_LFB` (UI): base, stride, size and pixel layout come from Main's
framebuffer registers (`LFB_*`, what Main programmed with `fb_cmd` or for
the console); for a 32 bpp framebuffer `FMT` 0 - 2 still chooses how the
top byte is used (MiSTerStation writes alpha there); a 16 bpp framebuffer
is RGB565 or ARGB1555 as Main set it; an 8 bpp framebuffer (`fb_cmd`
format 8) is shown through its palette, 256 `0x00RRGGBB` entries 4 KiB
below it, opaque, as the official menu's scaler shows it. With `dst_size`
= 0 the UI goes in Main's window (`LFB_HMIN..HMAX`, `LFB_VMIN..VMAX`) with
`step = (src << 16) / dst` and `offs = step / 2`, the core's default.

### Layer 2: at `DESC_ADDR + 0x200`, 64 bytes

Laid out as the background layer above, with the same formats, rules and
pixels, composed right over the background: two pictures under the UI, the
lower in the background layer and the upper in layer 2. A cross-fade is
the outgoing picture in the background and the incoming one over it,
fading or sliding in; at the next step the table swaps the two addresses.

The descriptor lies beside the table, which is full, behind the header's
flag bit 2 (`LAYER2`): with the bit clear, whatever lies at `0x200` is
ignored. The core reads it in the same vertical blank as the table, before
the second read of `seq`: the sequence lock covers it.

Layer 2 reads through the second port behind the background, one pace for
both. Two 1280x720 XRGB8888 pictures stretched to 1920x1080 read about 6.8
KB a 1080p line together (443 MB/s); two 1920x1080 ones would need 15.4
KB, more than the port carries.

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
siting. For a centred scale of `sw` to `dw` (`mst_scale_centered`): `step
= (sw << 16) / dw`, `offs = step / 2 - 0x8000`; chroma `cstep = step / 2`
and `coffs = offs / 2` (MPEG-2 / H.264, left-sited) or `offs / 2 - 0x4000`
(JPEG / MPEG-1, centred) horizontally, `offs / 2 - 0x4000` vertically.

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

## Status block (0x100, written by the core, 112 bytes)

| Offset | Field | |
|---|---|---|
| 0x100 | magic | `0x5354534D` ("MSTS") |
| 0x104 | version | `0x00010000` |
| 0x108 | frame | frames since the core started |
| 0x10C | applied seq | `seq` of the table in use |
| 0x110 | state | the bits below |
| 0x114 | underruns | output lines shown before the data of one of their layers had arrived (that layer is left out of the line, the others are drawn) |
| 0x118 | output size | the HDMI mode's active `W \| H << 16`, as measured |
| 0x11C | Main's framebuffer size | `width \| height << 16` |
| 0x120 | checksum | of the last composed frame (before the OSD): the CRC-32 of zlib / IEEE 802.3 (reflected, polynomial `0xEDB88320`, initial value and result inverted) of its active pixels in raster order as the bytes R, G, B, i.e. zlib's `crc32(0, frame, W * H * 3)` of the frame as packed RGB24 (`mst_frame_checksum`) |
| 0x124 | clear length | the DDR3 clear's length in 133.33 MHz clocks, from its first write; it counts while the clear runs and stays once bit 11 is set (about 73.4 M, 0.55 s, with a free port) |
| 0x128 | event count | underrun events since the core started (see below); written after the events |
| 0x12C | reserved | zero |
| 0x130 | events | the last four underrun events, 16 bytes each, event `n` at `0x130 + 16 * (n % 4)` |

State bits:

| Bit | Set when |
|---|---|
| 0 | the table is in use |
| 1 | Main shows the framebuffer |
| 2 | `LFB_EN` |
| 3 | the last read of the table was torn |
| 4 | the guard does not match Main's framebuffer |
| 5 | bad magic or version |
| 6 | `ENABLE` is clear |
| 7 | the base is the menu's noise |
| 8, 9, 10 | the UI, the background, a video plane outside the regions |
| 11 | the DDR3 from `0x24000000` to `0x3FFFFFFF` is cleared since the core's load |
| 12 | the SDRAM add-on's first 32 MiB is cleared since the core's last reset |
| 13, 14 | reserved, 0 |
| 15 | layer 2 outside the regions |

**Underrun events.** An event is a run of consecutive late lines of one
frame (the lines the counter at 0x114 counts): it ends at the next line on
time or at the frame's end. Each one, in four words:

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
rest of the block: an event is there by the status of the frame after its
last line. A reader that reads the count, then the events since the count
it read last, misses none while there are at most four between two reads;
the frame word tells an event overwritten meanwhile. The core cannot see
the HPS's own accesses (MiSTerStation's uploads): the ports' waits show
how long the memory kept the scanout's data back, whoever held it.

The block is written once per frame, after the table is read, a few
microseconds after the HDMI vertical sync; the checksum is always the
frame's that just ended (at SD pixel clocks the core waits for it).

The checksum lets a tool compare the composed picture with the model's
without a capture: neither the scaler's buffer nor Main's screenshots hold
it. It is a CRC because a cheaper `h = rotl(h, 1) ^ pixel` cancels on
repeated lines (a line of a multiple of 32 pixels returns the rotation to
where it started: a 960x540 framebuffer upscaled 2x sums to 0) and ignores
the order of the lines.

## Pixel formulas

All integer; `>>` is an arithmetic shift (floor).

**Order**, bottom to top: `bg_color` (or, without a table and with Main's
framebuffer off, the scaler's picture of the menu's noise), background
layer, layer 2, video, UI (`VIDEO_ABOVE_UI`: background, layer 2, UI,
video).

**Positions.** For a layer, output pixel `(x, y)` inside its destination
rectangle has `n = x - dst_x`, `m = y - dst_y`,
`ax = offs_x + n * step_x`, `ay = offs_y + m * step_y` (32-bit, wrapping).

* Nearest (RGB layers): `i = clamp(ax >> 16, 0, w - 1)`, 0 when `ax < 0`;
  the same for lines.
* Bilinear (the video, and a picture layer with `BILINEAR`):
  `i0 = clamp(ax >> 16, 0, w - 1)`, `i1 = i0 + 1`, except `i1 = i0` when
  `ax < 0` or `i0 = w - 1`; `f = (ax >> 8) & 255`; the same for lines
  (`j0`, `j1`, `fy` from `ay`). `i0` is the nearest `i`.

**Bilinear sample** of a plane (A, B: top line at `i0`, `i1`; C, D: bottom
line):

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

**Pixel decoding:** 5-bit `v` becomes `v << 3 | v >> 2`, 6-bit `v << 2 | v
>> 4`; XRGB8888 and RGB565 have alpha 255, ARGB1555 255 or 0. The video's
alpha is 255. `FMT` 5 - 7 decode as 0 (transparent black).

**Bilinear picture layers:** the four source pixels `(i0, j0)`, `(i1,
j0)`, `(i0, j1)`, `(i1, j1)` are decoded first (R, G, B, A), then each of
the four channels is the bilinear sample above with `A`, `B`, `C`, `D` the
channel of those pixels in that order. With `fx = fy = 0` the result is
the first pixel.

**Blending**, per channel, source `s` with alpha `a` over destination `d`,
layer opacity `op`:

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
[^bg]: A picture layer's pixel path
[^ram2]: The second DDR port, shared with ALSA
[^clear]: The DDR3 clear at the core's load
[^model]: Bit-exact reference model
[^abi-h]: ABI constants
[^main]: Main_MiSTer video.cpp
