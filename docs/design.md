---
type: Architecture
title: Compositor menu core design
description: "How the MiSTerStation menu core composes Main's framebuffer, a YUV video and a background into the HDMI picture after the Template's scaler, the change to the Template's sys, clocks, DDR bandwidth and memory budgets, the memory clears at the core's load, how it is verified and built, what the first design taught on the board, the second design's board test, the fixes of the 2026-11-16 review and the fast clear still to test on the board, stage B's second port and bilinear background (ABI 1.5), stage C's sprite layer (ABI 1.6), the second picture layer (ABI 1.7), and the answers to the FPGA study's open questions."
tags: [architecture, compositor, mister, fpga, sys_top, ascal, bandwidth, de10-nano, sprites]
status: draft
generated: { by: claude-code/claude-opus-5-5, at: 2026-12-09T20:00:00Z }
sources:
  - { id: menu, resource: "https://github.com/MiSTer-devel/Menu_MiSTer/tree/fa83dc15b9545b58021f62738f0d69bba71ab187", title: "Menu_MiSTer at fa83dc1 (menu.sv, rtl/console_out.sv, sys/)" }
  - { id: template, resource: "https://github.com/MiSTer-devel/Template_MiSTer/tree/e901a9fa6548f4eb024619357b89d48be94fd9f8", title: "Template_MiSTer at e901a9f (sys/sys_top.v, sys/ascal.vhd, sys/sysmem.sv)" }
  - { id: main, resource: "https://github.com/MiSTer-devel/Main_MiSTer/tree/7912f7693a2328ef5b53ac83be74d5c99b932a47", title: "Main_MiSTer at 7912f76 (video.cpp video_fb_enable, fb_cmd; scaler.cpp screenshots)" }
  - { id: kernel-fb, resource: "https://github.com/MiSTer-devel/Linux-Kernel_MiSTer/blob/MiSTer-v6.18/drivers/video/fbdev/MiSTer_fb.c", title: "MiSTer_fb kernel framebuffer driver" }
  - { id: abi, resource: compositor-abi.md, title: "Compositor descriptor ABI" }
  - { id: study, resource: "https://github.com/trois-six/misterstation/blob/main/docs/research/mister-fpga-acceleration.md", title: "MiSTerStation FPGA acceleration study" }
  - { id: clearing, resource: "https://github.com/trois-six/misterstation/blob/main/docs/research/mister-core-memory-clearing.md", title: "MiSTerStation: clearing the cores' memory under MiSTerStation (study, and the owner's decision of 2026-11-28)" }
  - { id: terminator, resource: ../sys/f2sdram_safe_terminator.sv, title: "The framework's f2sdram_safe_terminator (bursts completed on the port during a reset)" }
  - { id: layers, resource: "https://github.com/trois-six/misterstation/blob/main/docs/research/mister-fpga-layered-composition.md", title: "MiSTerStation: a layered composition in the MiSTer's FPGA (stage B: the second port, the bilinear background; stage C: the sprite layer; the Voodoo FPGA's inputs)" }
---

# Compositor menu core design

Step 2 of MiSTerStation's FPGA plan[^study]: a fork of the menu core that
composes layers read from DDR into the HDMI picture, so that the CPU no
longer draws full-screen backgrounds, converts and scales video, or (later)
copies whole frames. The table that drives it is the
[descriptor ABI](compositor-abi.md)[^abi].

This is the second design. The first composed into the core's own 1080p
video and let the scaler (`ascal`) show it; it failed on the board
because `ascal`'s input cannot take a 1080p60 stream (section 8).

# 1. Base

* Menu_MiSTer `fa83dc1` built the official `menu_20261010.rbf`, which is
  the `/media/fat/menu.rbf` on the test board (same MD5); the fork starts
  from it, `sys/` included[^menu].
* Template_MiSTer's latest `sys` (`e901a9f`) differs from the menu's copy
  in `hps_io.sv` (analog RT/LT), `sys_top.v` (registered analog audio
  outputs), `yc_out.sv`, `mcp23009.sv`, `sys_analog.tcl`; `ascal.vhd`,
  `sysmem.sv` and the framebuffer logic are identical[^template]. The fork
  keeps the menu's copy.

# 2. What Main sees

Nothing changes for Main: the configuration string is still `MENU;...`,
so `is_menu()` holds, `/tmp/CORENAME` reads `MENU`, F9 / F12 and the OSD
work, and `video_fb_enable` programs the framebuffer (`UIO_SET_FBUF`) and
ungrabs the input exactly as with the official menu[^main] (checked on the
board with the first design). The OSD is drawn after the compositor, over
the composed picture.

# 3. The `sys` change (`MISTER_COMPOSITOR`, in `menu.qsf`)

1. **The scaler keeps scaling the core's video.** In the Template,
   `sys_top` switches `ascal` to Main's framebuffer when Main sets
   `LFB_EN`[^template]; under the macro `lfb_scaler` = 0 replaces `LFB_EN`
   in the three places that steer the scaler (the `FB_EN`/`FB_*` source,
   the output window, the filter). The core's video is the official
   menu's 640-column noise, so `ascal` moves little data. Main's registers
   and state (input ungrab included) are untouched.
2. **The core composes into the scaler's output.** `emu` gets `ascal`'s
   output (`HDMI_I_DATA`, `_DE`, `_HS`, `_VS`, `_BRD`, in the HDMI pixel
   clock `HDMI_CLK`) and returns the composed picture (`HDMI_O_*`), which
   goes on to the shadow mask and the OSD in place of `ascal`'s.
3. `emu` also gets `LFB_EN` and Main's window (`LFB_HMIN..VMAX`).

4. Command `0x40` (Main's `get_video_info`) reports Main's framebuffer
   while `LFB_EN` (`FB_EN` set, its format, size, base and stride), as the
   official menu's `FB_*` registers do; `ascal` still takes `FB_*`.
5. **The second DDR port goes to the core** (ABI 1.5). The Template gives
   the f2sdram port `ram2` to its `ddr_svc`, at the audio clock
   (24.576 MHz), for ALSA's ring buffer and `ascal`'s 8 bpp palette. Under
   the macro `ascal` never shows Main's framebuffer (`FB_EN` stays 0), so
   the palette is never read: `ddr_svc` is left out, the port runs at the
   core's `DDRAM_CLK` (133.33 MHz) and goes to `emu` (`DDRAM2_*`, reads
   only), with ALSA's read requests (`ALSA_*`, in the audio clock, the
   protocol of `sys/alsa.sv`). The core serves ALSA first and reads its
   background layer with the rest (section 4, "The second port").

About 130 changed lines in `sys_top.v` and `emu_ports.vh`, all behind
the macro; without it `sys` is the Template's.

# 4. Architecture

## Clocks

| Clock | Frequency | Runs |
|---|---|---|
| `clk_sys` | 100 MHz | `hps_io`, the SDRAM size probe and clear, LEDs (as the official menu) |
| `CLK_VIDEO` | 100 MHz | the menu's noise generator (as the official menu) |
| `clk_mem` | 133.33 MHz | the compositor's memory side and the DDRAM port, the DDR3 clear |
| HDMI clock | the HDMI mode's (148.5 MHz at 1080p) | the compositor's pixel side |

`clk_mem` is a third output of the menu's PLL (800 MHz VCO). The pixel
side runs on whatever the HDMI mode is: the composition is in HDMI pixels,
at any mode up to the line memories' limits.

## Modules (`rtl/mst/`)

| Module | Role |
|---|---|
| `mst_compositor` | both sides: timing extraction, events and line-state exchange, descriptor read and status write, configuration, fetcher and DDR read master, blending chain, frame checksum |
| `mst_rgb_layer` | UI pixel path: 4 source-line slots of 1024 x 64 bits, nearest sampling, pixel decoding, the UI's 8 bpp palette (latency 7) |
| `mst_bg_layer` | background pixel path (1.5): 4 source-line slots of 1024 x 64 bits in even / odd word banks, two copies (top / bottom line), the four neighbours to `mst_sampler` (latency 15) |
| `mst_sampler` | (1.6) the four texels decoded and interpolated, every channel, nearest = bilinear without fractions; with the sprites' formats (ARGB4444, palettes) two clocks more (the palette's address registered on its own) |
| `mst_bg_fetch` | the background's line fetcher on the second port (1.5): its own slots, line, vertical DDAs, read FIFO and pace |
| `mst_spr_fetch` | (1.6) the sprite list, each line's spans, the row cache's tags, the rows' fetching on both ports with merged bursts, each line's readiness |
| `mst_spr_layer` | (1.6) the sprites' pixel path: span table, span walker, row cache data (32 x 128 words, even / odd banks, two copies), `mst_sampler` (latency 17) |
| `mst_spr_arb` | (1.6) a port's primary master and the sprite fetcher: the sprites with what the primary leaves, one pace for both, data routed by order; (1.7) chained (`pace_in`): the background's and layer 2's fetchers, together the second port's primary master |
| `mst_ram2_arb` | the second port (`ram2`) shared by ALSA's reads (first, across the audio clock) and `mst_bg_fetch` (1.5) |
| `mst_yuv_layer` | video pixel path: luma and chroma DDAs, three `mst_bilin_plane`, colour matrix (latency 15) |
| `mst_bilin_plane` | one 8-bit plane: 4 source-line slots in even / odd word banks, two copies (top / bottom line), bilinear interpolation |
| `mst_blend` | source over destination with opacity, straight or premultiplied (latency 5) |
| `mst_div` | sequential divider for the default UI placement |
| `mst_ddr_arb` | the compositor and the DDR3 clear on the one DDRAM port: the clear only in the compositor's idle time, a write burst never split |
| `mst_ddr_clear` | the DDR3 clear at the core's load: zeros over `0x24000000` - `0x3FFFFFFF` in paced 32-beat write bursts |
| `mst_sdram_clear` | the official menu's SDRAM size probe (unchanged) and the clear of the SDRAM's first 32 MiB after it |
| `mst_ram` | inferred simple dual-port M10K, separate write and read clocks |

## Pixel side (HDMI clock)

* Stage 0 is `ascal`'s output, registered. The side counts the pixel
  index from `DE`, the line index from `DE`'s falling edges, resets it at
  the vertical sync, and measures the active size.
* It reports two events to the memory side with toggles: the end of each
  active line (8 clocks after `DE` falls, when the last pixels have read
  their slots) and the vertical sync.
* Before each line starts (detected on the raw `DE`, one clock ahead) it
  takes the line's state, a bundle the memory side sent with a toggle:
  which layers draw it, whether each layer's lines have landed, their
  slots and offsets, the vertical fractions. A layer whose lines are late
  is left out of that line (the others are drawn); a bundle for another
  line leaves the line without layers.
* Layers, blending: background over the base, then the lower and upper
  of video / UI. The UI comes out of its path at stage 7 and is delayed;
  the background (1.5) and the video come out at stage 15, where the
  blends start. The base is `ascal`'s pixel when Main's framebuffer is
  off and no table is in use (the menu's noise, as on the official menu),
  else the table's colour (black by default). Output at stage 31; the
  syncs are delayed alike.
* A checksum of each composed frame (zlib's CRC-32 of the active pixels
  as R, G, B bytes, 24 bits per pixel clock) goes to the status block:
  neither `ascal`'s buffer nor Main's screenshots hold the composed
  picture any more.

## Memory side (`clk_mem`)

1. On the vertical sync event (the previous frame is displayed), the
   fetcher drains, reads the 256-byte table (one 32-beat burst) and, once
   that burst has landed, its `seq` word again (one beat): the second
   read is executed after the first whatever order the SDRAM controller
   gives the commands.
2. It snapshots Main's framebuffer registers (sampled twice about a
   microsecond apart, kept only when equal) and the "framebuffer shown"
   status bit, validates the table (magic, version, sequence lock,
   `ENABLE`, framebuffer shown, guard) and parses it, or builds the
   default configuration (Main's framebuffer, opaque, Main's window; the
   scaler's picture when the framebuffer is off), or keeps the previous
   one (torn read).
3. It checks that every enabled layer of the table lies in the regions
   (`base` to the end of its last line inside `0x21801000` -
   `0x23FFFFFF`, a source size): one multiplication and two comparisons
   per layer and video plane; a layer outside is left out (state bits
   8 - 10). Default placement: two divisions (`step = (src << 16) / dst`).
4. It resets the vertical DDAs and slots, writes the status block (five
   single-beat writes; the checksum word waits for the checksum of the
   frame that just ended, which arrives after the other words at SD
   pixel clocks; 2.2: nine more, the last four underrun events and their
   count), reads the palette of an 8 bpp framebuffer (two 64-beat
   bursts at `LFB_BASE - 4096`, as `sys_top` does for `ascal`) and
   starts fetching; the bundle of line 0 is sent
   once line 0 is ready (or after 490 us). All this happens in the
   vertical blank: at 1080p 41 lines (600 us) separate the vertical sync
   from the first active line.
5. On each line event it advances the display's vertical DDAs and sends
   the next line's bundle (readiness counted as an underrun if missing;
   2.2: consecutive late lines make an underrun event, with the layers
   they show and the late ones, the line fetched, the fetch state, both
   ports' longest wait for data and whether the rasterizer drew, see
   the ABI's status block).

## Line fetching

* Every layer has four line slots (UI, background, luma, chroma with U
  and V together) and fetches each source line once, even when several
  output lines show it (upscaling). Slots are found by their tag (the
  source line they hold). A missing line goes into a free slot: one that
  no output line from the displayed one onwards needs any more (each
  slot remembers the last output line that needed it). The displayed
  line holds at most two slots of a group, so the next line always finds
  room for its two: any vertical scale works.
* Up to 3 output lines ahead of the display when the source lines are
  shared (upscaling), one line ahead when each output line needs new
  ones (a shrink of 2x or more), which a line time covers: the 1080p
  case of a 1920x1080 video shrunk 4x by 8x reads 187 MB/s.
* A fetcher behind the display skips the lines already shown; a fetcher
  waiting for a slot gives the frame up at the vertical sync, so no
  table can hold it.
* One 64-bit Avalon read master, bursts of up to 64 beats, **at most 3
  bursts in flight** (`INFLIGHT`): the port is never flooded, whatever
  the other masters do; each burst's destination is queued in an 8-entry
  FIFO, the data lands in order, per-slot counters tell when a line has
  landed. (Since the rasterizer's branch, a slot's counter counts a burst
  from its request, not from the port's acceptance: a request is never
  withdrawn, and the counters left the port's busy path, which failed
  timing; the ports' busy and read data also reach the masters through
  a register stage, `mst_port_reg`: see [the rasterizer](rasterizer.md),
  section 8.)
* Line bursts are spaced by at least 1.25 clocks per beat: whatever a
  table asks, the compositor reads at most 853 MB/s (80 % of its
  port's peak) on average, on each of its two ports.

## The second port (ABI 1.5)

* **Why.** One port gives at most 853 MB/s, 12.6 KB a 1080p line: a
  1:1 1080p ARGB UI (7.7 KB) and a full-width XRGB8888 background
  (7.7 KB) need 15.4 KB, and the board underran every line at 996 MB/s
  (the background study's step 0). The background now has a port of its
  own: the Template's `ram2` (section 3, item 5), which ALSA uses at
  about 0.2 MB/s.
* **`mst_bg_fetch`**: the main fetcher's algorithm for one layer, on
  `ram2`: four slots found by tag, each source line fetched once, up to
  3 lines ahead (one line ahead when each output line needs new lines),
  at most 3 bursts of 64 beats in flight, 853 MB/s at most. A bilinear
  layer needs the top and the bottom source line of each output line;
  at 1:1 consecutive lines share one, so it reads one new line per
  output line, as the nearest layer. The compositor starts it with the
  frame's configuration and stops it at the vertical sync; it reads the
  next table once both fetchers are idle. The main fetcher keeps the
  table, the status block, the palette, the UI and the video.
* **`mst_ram2_arb`**: ALSA's request (a toggle and an address in the
  audio clock) is synchronized (three registers) and put on the port as
  soon as the background's fetcher presents no command or its command
  is accepted; the fetcher then waits. ALSA's data comes after the beats
  of the bursts already accepted, which the arbiter counts (at most 192
  beats, about 1.5 us); it is latched and a ready toggle crosses back.
  A command presented to the port is never withdrawn before it is
  accepted. A read whose data never comes (a port reset) is forgotten
  after 30 us without data.
* **Power-up values.** The fetcher's read request and every other output
  register get their power-up values in the module bodies (section 4,
  "Power-up values in the module body"); `tools/check-kept.sh` also
  checks that the second port's grant, ALSA's ready toggle and the
  fetcher's read request are in the netlist.

## Memory clears (at the core's load)

The official menu clears what cores may expect to find clean, with
zeros: the SDRAM add-on's first 32 MiB and the DDR3 from `0x24000000` to
`0x3FFFFFFF`. It does so slowly (one write every 32 clocks, forever) and,
since Menu_MiSTer #39, only while Main does not show framebuffer 0, which
MiSTerStation shows whenever it owns the screen: under MiSTerStation the
DDR3 was in practice never cleared[^clearing]. The owner decided on
2026-11-28: the same ranges, cleared once at full speed when the core is
loaded, whatever Main shows; the slow clear and its framebuffer pause are
gone; nothing waits for the clear (a game's launch does not, as with the
official menu core), and the status block reports it (ABI 1.3). When
MiSTerStation falls back to the official menu core, that core behaves as
it always did.

* **DDR3** (`mst_ddr_clear`, `clk_mem`): 32-beat write bursts of zeros
  (256 bytes, every byte enabled) on master B of `mst_ddr_arb`. A burst
  starts at least 40 clocks after the previous one: at most 80 % of the
  port (853 MB/s), the compositor's own cap; and only when the compositor
  presents no command and waits for no read data (the arbiter counts its
  read beats still to come): the clear only fills the compositor's idle
  time, the vertical blank and the lines it has fetched ahead. The
  arbiter keeps the grant through a burst, so a command of the
  compositor waits for one burst at most (32 beats, 0.24 us plus the
  port's waits), at a time when it had nothing in flight. The range is
  1,835,008 bursts: 73.4 M clocks, **0.55 s** with a free port, more
  when the CPU or the compositor load the DDR.
* **When.** The DDR3 clear starts when the core's reset is released after
  its configuration: Main holds the core in reset from the configuration
  until it has restarted, and the framework's `f2sdram_safe_terminator`
  passes commands through from then on[^terminator]. A reset before the
  clear is done stops it starting bursts, lets the burst under way finish
  (the terminator completes it on the port with no byte enabled: a burst
  is never cut), and makes it start over from the first word once the
  reset is released. A reset after it is done changes nothing (Main
  asserts it again only to load another core). The reset is synchronized
  as the terminator synchronizes it (two registers); for the clock of
  skew between the two, no burst starts within 40 clocks of a reset and
  done waits 4 clocks after the last burst.
* **SDRAM** (`mst_sdram_clear`, `clk_sys`): the official size probe,
  unchanged (`status_menumask`, which Main stores at `0x1FFFFF00`), then
  the same 32 MiB as the official menu (`addr[24:0]`), each 16-bit word
  written once (the official menu writes each byte address, so each word
  twice), a new request as soon as the controller is ready: 9 clocks a
  word, plus the controller's refreshes. Its 14-bit refresh counter wraps
  below zero after each pair of refreshes, so it refreshes far more often
  than needed (one command every 35 clocks while it writes): 10.15 clocks
  a word, **1.70 s**. Never paused: the SDRAM is the menu core's alone.
  It runs after each probe, so after each reset of the core, as the
  probe; the probe's values at 0 and `0x1000000` are cleared with the
  rest, those at `0x2000000` and `0x4000000` stay, as with the official
  menu.
* **Status** (ABI 1.3): state bit 11 (DDR3 cleared), bit 12 (SDRAM
  cleared) and, at `0x124`, the DDR3 clear's length in `clk_mem` clocks.
  For board tests: MiSTerStation does not wait on them.
* **Removed**: both slow counters, the framebuffer pause, the instance of
  the official `rtl/ddram.sv` (the file stays, unused, as upstream has
  it).
* **Power-up values in the module body.** The project allows power-up
  don't care (`ALLOW_POWER_UP_DONT_CARE` in `menu.qsf`), and Quartus 17
  ignores the initial value of an `output reg x = 0` port declaration.
  The first build declared the DDR3 clear's done that way: Quartus chose
  it at 1, which never changes, so the clear was done from the start and
  synthesis removed all of it (board test of 2026-11-28, section 13).
  Every register of the clears gets its value in the body, as everywhere
  else in the core, and `tools/check-kept.sh` fails the build when the
  synthesis report lists the clears' registers as removed.

The clear writes while Main restarts after the core's load and before
MiSTerStation's UI is back on screen: the compositor then shows the
menu's noise or Main's framebuffer without a table and reads little.

# 5. Budgets

## DDR

The f2sdram ports: 0 = `ascal` (`vbuf`, 128 bits at 100 MHz), 1 = the
core's `ram1` (compositor + clearing, 64 bits at 133.33 MHz, 1.07 GB/s
peak), 2 = `ram2` (ALSA ring buffer and the 8 bpp palette), plus the
CPU's own ports, all on one 400 MHz 32-bit DDR3 (3.2 GB/s peak).

Measured (Verilator testbench, bytes the compositor reads per frame;
GHDL for `ascal`, see section 6), 1080p60 output:

| Case | Compositor | `ascal` | Total |
|---|---|---|---|
| Official menu, Main's 1920x1080 framebuffer | - | 530 MB/s | 530 |
| Official menu, Main's 960x540 framebuffer | - | 132 MB/s | 132 |
| This core, no table, Main's 640x360 console x3 | 55 MB/s | noise: under 30 (estimate) | ~85 |
| This core, 960x540 ARGB UI x2 + 640x360 video window (MiSTerStation's default today) | 145 MB/s | ~30 | ~175 |
| This core, 1920x1080 ARGB UI + full-screen 720p video | 581 MB/s | ~30 | ~610 |
| ABI 1.5, the same + a 1921x1081 XRGB8888 bilinear background on `ram2` | 581 + 499 MB/s | ~30 | ~1,110 |
| ABI 1.5, 1920x1080 ARGB UI + the same background | 498 + 499 MB/s | ~30 | ~1,030 |
| First design, 1080p UI + 720p video (for reference) | 581 | 746 | 1,327 |

So the composed 1080p UI costs about what showing the same framebuffer
costs today (+80 MB/s with a full-screen 720p video), and MiSTerStation's
current 960x540 UI with a video window costs about what the official menu
costs for the framebuffer alone. A 960x540 ARGB background x2 adds
124 MB/s; RGB565 halves it.

The DDR3 clear adds at most 853 MB/s of writes on the core's port for
about 0.55 s after each load of the core, behind the compositor's reads
(section 4, "Memory clears").

From 1.5 the core reads through two ports, each capped at 853 MB/s
(12.6 KB a 1080p line): `ram1` (the table, the status block, the UI, the
video, and the DDR3 clear's writes) and `ram2` (the background, and
ALSA's 8-byte reads, about 0.2 MB/s). The ceiling of the composition is
then the DDR3 itself, shared with the CPU: about 1.3 GB/s for the FPGA
with the CPU running (estimate of the layered composition study), and
every 100 MB/s the FPGA reads slows the renderer by about 3.7 % (its
step 0).

**Port priorities.** The HPS SDRAM controller arbitrates its ports by
priority and weight registers (`mppriority`, `mpweight_*` in the
controller's control group at `0xFFC25000`), set by the boot loader's
handoff, not by the FPGA design; port 2 (ALSA) gets whatever the boot
configuration gives it. The compositor does not rely on them: it never
has more than 3 bursts (192 beats) in flight, and its average share of
the controller is that of the official menu showing the same picture.
To do on the board: read the registers (`devmem 0xFFC250AC` and
`0xFFC250B0`-`0xFFC250BC`, read only) and, if port 2 has no priority over
port 1, propose a value to set from Main or MiSTerStation.

## Memory and logic

See section 6 for the build's figures. Line memories: UI and background
4 x 1024 x 64 bits each; luma 2 copies x 2 banks x 4 x 128 x 64; U and V
2 copies x 2 banks x 4 x 64 x 64 each; the UI's palette 128 x 48 bits.

# 6. Verification and build

* **Reference model** (`model/`): C, integer only; `make -C model test`
  checks the identities the design relies on, that the frame checksum
  is zlib's CRC-32 and does not cancel on repeated lines or columns
  (where 1.0's rotate-xor gave 0), and the regions rule (layers up to
  the regions' end kept, one byte past it, below them, of no line or
  column, or a video plane past the end left out; `FOLLOW_LFB` and
  disabled layers not checked), and since 1.3 the clear's constants (the
  official ranges, whole bursts, below none of the regions, the state
  bits). Passes.
* **Verilator testbench** (`make -C sim`): the compositor with its two
  clocks (133.33 MHz memory, 148.5 or 74.25 MHz pixel clock) fed CEA
  1080p / 720p timings and a synthetic "scaler picture", a DDR model with
  random wait states, latency and gaps; every output pixel of a frame is
  compared with the model, plus the status block and the frame checksum
  (bit-exact with the model's, never 0).
  Scenarios (no underrun allowed in any): default (Main's 640x360
  console x3), Main's framebuffer off (the scaler's picture as base), all
  layers (UI straight alpha 200, I420 160x120 to 400x300 BT.601
  centre-sited, RGB565 background x4, colour), video above a
  premultiplied UI with odd strides and bases, 1.5x video downscale,
  ARGB1555 background with R/B swap and negative offsets, a torn table,
  a guard mismatch, a switch to 720p with an RGB565 framebuffer and a 2x
  video, 1080p ARGB 1:1 with a 720p video full screen, a 960x540 UI x2
  with a 640x360 video, and the same UI alone (every line and column
  twice: 1.0's checksum was 0 there); since the 2026-11-16 review: video
  shrunk 2.5x, 3x, 4x, 6x and 8x vertically and a 1080p video 4x by 8x
  (the core before the review drops 96 of 192 lines at 2.5x, 159 of 160
  at 3x), a background shrunk 8x, late video lines under port stalls
  (every row is the model's, or the model's without its late layers,
  and some rows keep their UI without their video), a table with
  `ENABLE` cleared and Main's window off the origin, the UI in that
  window, a `seq` changed between the core's two reads (torn), the
  framebuffer turned off under an enabled table, 20 corrupt tables (no
  read outside the regions, the frame counter never stops, the state
  bits as the model's) and a good table after them, 640x480 at
  25.175 MHz (the status checksum is the frame's that just ended), an
  8 bpp framebuffer without a table and followed by a table's UI. The
  bench fails on any read outside the descriptor's page and the
  regions. **All pass with 0 mismatching pixels.**
  Since the memory clears (`sim/tb_top.sv`: the compositor, the DDR3
  clear and the arbiter as `menu.sv` wires them), the DDR model takes
  write bursts and the clear is released at the 1080p ARGB UI + 720p
  video scenario, the heaviest, then runs under it and the eleven
  scenarios after it, with one reset (2,000 clocks) 1.5 M clocks in that
  makes it start over. Every scenario still matches the model with no
  underrun in any checked frame; the compositor never waits for more than
  one of the clear's bursts (32 beats); after the restart every 8-byte
  word of `0x24000000` - `0x3FFFFFFF` is written exactly once with zeros
  and nothing is written anywhere else but the status block, whose state
  ends at `0x1807` (bits 11 and 12) and whose `0x124` holds the clear's
  length: 94.2 M clocks, 0.706 s, the restart included (the clear only
  uses the compositor's idle time).
* **ABI 1.5** (2026-11-29): the bench gives the second port its own
  random waits, latency and gaps, and runs an ALSA model in the audio
  clock (24.576 MHz) all along: a read of its ring every 200 to 1,100
  audio clocks, as `sys/alsa.sv` asks (address, toggle; data and a ready
  pulse back). New scenarios, under the DDR3 clear: the 1:1 1080p ARGB
  UI with the full-screen 720p video over a 1921x1081 XRGB8888 bilinear
  page in the cores' DDR3 at a sub-pixel position (581 MB/s on `ram1`,
  499 MB/s on `ram2`), the same without the video (498 + 499), a
  premultiplied page scaled 1.5x with R/B swapped and partly off the
  left and top edges at opacity 200, RGB565 and ARGB1555 pages shrunk 3x
  vertically and 1.7x horizontally with odd bases and strides, and the
  nearest page (`BILINEAR` clear) at 498 + 498 MB/s. **All match the
  model with 0 mismatching pixels and no underrun**, every earlier
  scenario still does (their backgrounds are nearest: 1.4's pixels),
  and ALSA's 84,149 reads all return the ring's words, at most 1.22 us
  after the request (its samples are 20.8 us apart). The whole bench
  takes about 4 minutes. Under `just sim-stress` (both ports 40 % busy,
  20 % gaps, latencies up to 200 clocks) every scenario passes too, 1.5's
  included, and ALSA's reads take at most 2.24 us.
* **DDR stress** (`MST_BUSY`, `MST_GAP`, `MST_LAT`), the 1:1 1080p UI +
  720p video case: no underrun up to 50 % wait states, 25 % read gaps and
  300 clocks (2.3 us) of latency; with 400 clocks the 3-burst limit no
  longer covers the latency and lines go missing (counted). Real f2sdram
  latencies are in the tens of clocks; the limit is a deliberate
  trade-off for the other masters. With the DDR3 clear running under
  every scenario from the 1080p one: `just sim-stress` (40 %, 20 %, 200
  clocks) passes, the clear taking 0.941 s; at 50 %, 25 % and 300 clocks
  the 1080p UI + 720p video case passes too (it did not while the clear
  could take the port with reads in flight, which is why the arbiter
  waits for them), the clear taking 1.123 s, and only the 1080p video
  shrunk 4x by 8x and the background shrunk 8x lose lines, as many as
  without the clear (133 and 132 lines in their checked frames, against
  132 and 133 on the core before it): the fetcher's one-line lead at
  those shrinks, not the clear.
* **Arbiter** (`make -C sim arb`, Icarus Verilog): random Avalon
  masters, A reading 64-beat bursts (at most 3 in flight, its data
  returned 70 % of the clocks, idle a quarter of the time) and writing
  single words, B writing bursts of 1 to 32 beats with gaps between
  beats, the port busy 40 % of the time: every command and beat accepted
  once, in order, commands held until accepted, no burst split, B granted
  only after a clock where A presented nothing and waited for no data.
  Three mutations of the arbiter (releasing the grant inside a burst,
  granting B while A requests, granting B while A waits for data) fail
  it. Passes.
* **Memory clears** (`make -C sim clear`, Verilator):
  * `sim/tb_ddr_clear.sv`, the DDR3 clear through the arbiter: the real
    range with a free port, every word written exactly once with zeros
    in 1,835,008 bursts of 32 beats, 73,400,317 clocks (0.5505 s); 4 MiB
    with master A reading as the compositor (at most 3 bursts in flight,
    idle a quarter of the time) and the port busy 30 %, the clear's
    bursts granted only while A waits for no data, A never waiting for
    more than one of them (32 beats, 54 clocks at most); 4 MiB with 12
    resets at random times, during bursts too:
    no burst cut, none started during a reset or within 40 clocks of
    one, the clear starting over at the first word after each, the whole
    range after the last, nothing after done; 4 MiB with the core's
    reset never asserted (run 0 has it held from power-up and released):
    the clear starts by itself and covers the range in 655,357 clocks
    (16,384 bursts of 40). Passes. Verilator applies every initial value,
    so it cannot see a power-up value Quartus ignores: that is checked on
    the synthesis report (`tools/check-kept.sh`, run by `tools/build.sh`
    and `just release-rbf`), which rejects the first build.
  * `sim/tb_sdram_clear.sv`, the size probe and the clear on the
    official `rtl/sdram.sv` against a model of the module (commands on
    the SDRAM clock's edge, CAS latency 2, byte masks; 32, 64 and 128 MB
    modules wired as MiSTer's boards, every word starting non-zero): the
    probe reports `0x8001`, `0x8003` and `0x8007` as the official menu,
    then the clear writes zeros; on the 128 MB module the whole clear:
    the 16,777,216 words of the official range written once with 0,
    every other word unchanged but the probe's values at `0x2000000` and
    `0x4000000`, done after 170,308,213 clocks (1.703 s; 4,828,322
    refresh commands), nothing written after. Verilator does not resolve
    `sdram.sv`'s procedural `'Z` on `SDRAM_DQ` against a second driver,
    so the model forces the read data on it. Passes.
* **`ascal`'s load** (`make -C sim ascal`, `sim/tb_ascal_load.vhd`, GHDL 6): `ascal` in
  framebuffer mode, nearest, 1080p60 timing, Avalon slave counting the
  bytes read: 8,192 bytes per output line for a 1920x1080 framebuffer
  (7,680 rounded to 2 KB bursts: 530 MB/s), 2,048 per output line for
  960x540 (each source line once for two output lines: 132 MB/s). A
  simulation-only copy (`sim/ascal-sim.patch` applied to
  `sys/ascal.vhd`) wraps two expressions that GHDL's range checks reject
  at reset.
* Lint: `make -C sim lint` is clean (unused bit slices aside).
* Every `make` target fails when its bench fails. A CI runs
  `make -C model test`, `make -C sim lint`, `make -C sim run`,
  `make -C sim arb`, `make -C sim clear` and `make -C tools` (`just ci`,
  [ci.md](ci.md)); the core itself needs Quartus (`tools/build.sh`).

## Build results

Quartus Prime Lite 17.0.2, `tools/build.sh` (`quartus_sh --flow compile
menu`, fitter seed 1 in `menu.qsf`, about 8 minutes on an idle machine),
`output_files/menu.rbf`; the script keeps the timing summary of each
bitstream with its MD5 in `output_files/menu.timing.txt` and analyses
the HDMI clock at Main's mode clocks (`tools/sta-hdmi.tcl`).

Build of ABI 1.5 (stage B's second port and bilinear background,
2026-12-01, commit `eb17695`, fitter seed 1, Quartus limited to 4
processors (`QUARTUS_THREADS=4`), `menu.rbf` MD5
`4a82b906cb4a5e64852d95872bd344d6`, not tested on the board), against
the ABI 1.4 build below:

| | Whole core | 1.4 | Compositor | `mst_bg_layer` | `mst_bg_fetch` | `mst_ram2_arb` |
|---|---|---|---|---|---|---|
| ALMs | 11,866 / 41,910 (28 %) | 11,072 | 4,551 (3,720) | 588 | 588 | 62 |
| M10K blocks | 184 / 553 (33 %) | 163 | 124 (103) | 53 | 0 | 0 |
| DSP blocks | 75 / 112 (67 %) | 62 | 42 (29) | 12 | 1 | 0 |
| Registers | 20,798 | 19,622 | 9,244 | 940 | 752 | 135 |

The UI's `mst_rgb_layer` is 165 ALMs and 34 M10K as before; the
background's nearest `mst_rgb_layer` (143 ALMs, 34 M10K) is gone, its
place taken by `mst_bg_layer` (bilinear: two copies of its lines, 12 DSP
blocks for the four channels' interpolation). `tools/check-kept.sh`
passes. Timing, slow 1100 mV 100 C model, all clocks met: worst setup
slack +0.178 ns on the 100 MHz clock (`CLK_VIDEO`: the Template's
`yc_out`, untouched; +1.115 ns in 1.4: the fit's variation), +0.371 ns on
the HDMI clock (148.5 MHz; `ascal`'s output divider, the compositor's own
paths +1.011 ns), +0.701 ns on `clk_mem` (the main fetcher's slot
counters, as in 1.4), +1.623 ns on `clk_sys`, +1.819 ns on the HPS
clock; worst hold +0.245 ns, recovery +3.471 ns, removal +1.044 ns. At
Main's other modes: 185.203 MHz -0.962 ns (compositor -0.324 ns),
209.318 MHz -1.584 ns (compositor -0.946 ns), both better than 1.4's.
A first build of the same design (`ee54625`, all processors) met timing
with +0.128 ns on the HDMI clock, its worst path the background layer's
column plus line offset into the M10K blocks' address registers (5.9 ns
of 6.7): that sum has its own pipeline stage since `538bd18`.

Build of ABI 1.4 (layers in the cores' DDR3 too, 2026-11-29, commit
`7ec6845`, fitter seed 1, `menu.rbf` MD5
`b1bc72d0ea5cce9a8a53683787d630ae`, not tested on the board), against
the build below: 11,072 ALMs of 41,910 (26 %; 11,050 before), the
compositor 3,720 (3,719: the region check's end is a constant), the
clears and the arbiter unchanged (62, 75, 66), 163 M10K and 62 DSP
blocks as before, 19,622 registers. `tools/check-kept.sh` passes.
Timing, slow 1100 mV 100 C model, all clocks met: worst setup slack
+0.275 ns on the HDMI clock (148.5 MHz; the compositor's own paths
+0.642 ns), +0.565 ns on `clk_mem`, +1.115 ns on the 100 MHz clock,
+3.901 ns on the HPS clock; worst hold +0.244 ns, recovery +3.443 ns,
removal +0.929 ns. At Main's other modes: 185.203 MHz -1.058 ns
(compositor -0.693 ns), 209.318 MHz -1.680 ns (compositor -1.315 ns),
within the four seeds' range below (the fit's own variation: the
change is two constants).

Build of the memory clears with the DDR3 clear kept (ABI 1.3,
2026-11-28, branch `fast-clear`, fitter seed 1, `menu.rbf` MD5
`769fd88cfd684032249c40d943195295`, not tested on the board), against
the build below:

| | Whole core | Before | Compositor | `mst_ddr_clear` | `mst_ddr_arb` | `mst_sdram_clear` |
|---|---|---|---|---|---|---|
| ALMs | 11,050 / 41,910 (26 %) | 10,996 | 3,719 | 63 | 75 | 65 |
| M10K blocks | 163 / 553 (29 %) | 163 | 103 | 0 | 0 | 0 |
| DSP blocks | 62 / 112 (55 %) | 62 | 29 | 0 | 0 | 0 |
| Registers | 19,741 | 19,570 | | | | |

About 55 ALMs more for the whole core: the clears and the arbiter's
counters (about 200) against the official clear's two counters and the
`rtl/ddram.sv` instance, which are gone, and the fit's own variation. No
M10K or DSP block changed. `tools/check-kept.sh` passes on its
synthesis report.

Timing, slow 1100 mV 100 C model, all clocks met: worst setup slack
+0.565 ns on `clk_mem`, +0.665 ns on the HDMI clock (148.5 MHz; the
compositor's own paths +0.787 ns), +1.145 ns on the 100 MHz clock,
+4.288 ns on the HPS clock; worst hold +0.209 ns, recovery +3.951 ns,
removal +0.865 ns. At Main's other modes: 185.203 MHz -0.668 ns
(compositor -0.548 ns), 209.318 MHz -1.290 ns (compositor -1.170 ns),
both better than the build below. Four seeds of the same sources (the
HDMI columns from `tools/sta-hdmi.tcl`):

| Seed | HDMI 148.5 MHz | its compositor paths | Worst other setup | 185.2 MHz | 209.3 MHz |
|---|---|---|---|---|---|
| 1 | +0.667 ns | +0.787 ns | +0.565 ns (`clk_mem`) | -0.668 ns | -1.290 ns |
| 2 | -0.040 ns | +0.662 ns | +0.191 ns (`CLK_VIDEO`) | -1.375 ns | -1.997 ns |
| 3 | +0.351 ns | +0.420 ns | +0.399 ns (`clk_mem`) | -0.984 ns | -1.606 ns |
| 4 | +0.068 ns | +0.627 ns | +0.643 ns (`clk_mem`) | -1.267 ns | -1.889 ns |

The first build of the memory clears (`926d107`, seed 4, MD5
`6daca66dc1e94180a911fed73fee7797`) had no DDR3 clear: synthesis had
removed it (section 4, "Power-up values in the module body"), so its
10,878 ALMs and its timing say nothing about this design.

Build of the 2026-11-16 review fixes (ABI 1.2, commit `f81dcd2`,
`menu.rbf` MD5 `6a9c41cf914b2330130374bffbaad093`, not tested on the
board):

| | Whole core | Compositor |
|---|---|---|
| ALMs | 10,996 / 41,910 (26 %) | 3,724 |
| M10K blocks | 163 / 553 (29 %) | 103 |
| DSP blocks | 62 / 112 (55 %) | 29 |
| Registers | 19,570 | 8,057 |

The compositor grew by about 500 ALMs (tag search, bounds check,
palette, the pipelining below) and lost 9 M10K blocks (its blend
delays are registers now, no RAM-based shift registers).

Timing, slow 1100 mV 100 C model, all clocks met at the build's
frequencies: worst setup slack +0.099 ns on the HDMI clock (148.5 MHz;
`ascal`'s output counter, framework code; the compositor's own paths
+0.816 ns), +0.415 ns on `clk_mem` (133.33 MHz), +1.094 ns on the
100 MHz clock, +4.396 ns on the HPS clock; worst hold +0.199 ns,
recovery +3.942 ns, removal +1.035 ns. The first build of the review
fixes missed `clk_mem` by 2.98 ns (the bounds check's multiplier, the
slot search, the fetch state machine's comparisons) and had a RAM-based
delay line feeding a blend; they are pipelined (`f81dcd2`).

The HDMI clock at Main's other mode clocks, on the same netlist
(`tools/sta-hdmi.tcl`: the project's constraints with the HDMI clock
generated at that frequency):

| HDMI clock | Worst setup slack | Compositor's paths | Worst path |
|---|---|---|---|
| 148.5 MHz (1080p60, the build's) | +0.101 ns | +0.816 ns | `ascal` |
| 185.203 MHz (mode 12, 1920x1440@60) | -1.234 ns | -0.519 ns | `ascal` (`o_vcpt_pre3`) |
| 209.318 MHz (mode 13, 2048x1536@60) | -1.856 ns | -1.141 ns | `ascal`; compositor: UI layer's line address into its 32 M10K blocks |

Hold does not depend on the frequency (+0.199 ns). At modes 12 and 13
the Template's own `ascal` misses the slow-corner analysis by more than
the compositor: the official menu, with the same `ascal` at the same
clocks, is in the same situation, and the slow 100 C corner is
pessimistic. Options, not taken without a board test: pipeline the RGB
layers' line address one more stage (latency 8, about 1 ns on the
compositor's worst path), other fitter seeds, or a timing-driven
placement of `ascal`'s output counters. The board test of modes 12 and
13 (`mstctl verify` MATCH) decides (section 12).

Build of the CRC-32 checksum (ABI 1.1, 2026-11-15, the board-tested
bitstream, MD5 `0b449bcb...`): 10,362 ALMs, 170 M10K, 61 DSP, 17,448
registers; HDMI +0.357 ns, `clk_mem` +0.361 ns; its reports were not
kept with it (now done by `tools/build.sh`).

# 7. Answers to the study's open questions

* **`sys_top` change**: section 3.
* **The vsync interrupt**: `MiSTer_fb` takes the FPGA-to-HPS interrupt 0
  (GIC 72), which `sys_top` drives with the HDMI output's vertical sync;
  it kept firing at 61 per second with the first design on the board and
  does not depend on the compositor. It is not aligned with any core
  frame here either; tear-free updates use `seq` / applied `seq`.
* **Copy bandwidth into `/dev/mem`** (measured, `tools/devmem_bw.c`):
  writes 98 MB/s (NEON) / 94 MB/s (`memcpy`), reads 159 MB/s, the same
  with and without `O_SYNC` (strongly-ordered, outside Linux's RAM);
  cached RAM 506 / 759 MB/s; the framebuffer's write-combined mapping
  760 MB/s. Enough for the table and video planes up to 640x360; too slow
  for full-frame RGB layers or 720p video without a write-combined
  mapping (a kernel change).
* **Install way**: its own file, loaded by MiSTerStation with `load_core`
  when it sees `CORENAME=MENU` with the official core (told apart by the
  status block's magic): `update_all` keeps the official `menu.rbf`, the
  official menu stays the fallback; one extra core load (0.6 s to the
  first status write on the board) after a game.

# 8. The first design on the board (2026-11-14)

The first design composed into the core's own video (1920x1080 at
133 MHz, 2020x1100) and let `ascal` scale it. On the DE10-Nano: the core
loaded as the menu, the status block, sequence lock, layers and
opacities worked, the vsync interrupt kept firing, MiSTerStation took
the screen as usual. But the TV showed **moving horizontal lines, mostly
on the right**, and the **audio stuttered**: `ascal` packs its input
into a double buffer of two 2 KB bursts; a 1920-pixel line at 133 MHz
fills one every 5.1 us, and when a DDR write took longer the next burst
overwrote it, so line tails kept older frames in `ascal`'s buffer (1.5 -
8 % of the pixels, independent of the compositor's own traffic). With
the 746 MB/s `ascal` needed for a 1080p input on top, DDR saturated. The
second design (this document) sends `ascal` only the menu's small video.

# 9. Known limits

* The analog console of the official menu (`console_out`, for
  `fb_terminal=2` on a CRT) is not kept: on the VGA output without
  `vga_scaler=1` the menu shows its noise.
* Video downscaling: bilinear only (no prefilter): beyond 2x it skips
  source lines and columns (aliasing), at any factor.
* A crashed MiSTerStation leaves its table enabled: `LFB_GUARD` limits
  the damage, and MiSTerStation must clear `ENABLE` when it exits.
* 24 bpp framebuffers are not composed (the UI layer is off); 8 bpp
  ones are, through their palette, since 2026-11-16.
* HDMI modes whose vertical blank is shorter than about 50 us between
  the vertical sync and the first line (none of MiSTer's standard modes)
  would see line 0 without layers.
* HDMI timing is met at 148.5 MHz; at Main's modes 12 (185.2 MHz) and
  13 (209.3 MHz) neither the Template's `ascal` nor the compositor meet
  the slow-corner analysis (section 6): to test on the board.

# 10. Board test plan

Tools: `make -C tools` (`mstctl`, `devmem_bw`), static ARMv7. Their
test layers and benchmark go in the tools' region (the last 4 MiB of
BUF1, `0x23C00000`), out of MiSTerStation's video ring; `devmem_bw`
refuses other ranges without `--force` and restores what it overwrote,
so step 7 can run while MiSTerStation plays a video. MiSTerStation
rewrites the table whenever its picture changes: keep it still (or
stopped) during steps 5 and 6.

1. Read only, before anything: `devmem 0xFFC250AC` and `0xFFC250B0` -
   `0xFFC250BC` (port priorities and weights).
2. With the official menu and MiSTerStation at 1920x1080: `devmem_bw`
   (CPU bandwidth baseline), MiSTer_fb interrupt rate.
3. Copy the core to `/media/fat/_Test/misterstation-menu.rbf`, `mstctl
   clear`, stop MiSTerStation, `load_core` it: `CORENAME` = `MENU`, the
   status block's frame counter runs, the OSD (F12 screen) shows the
   noise as on the official menu. Owner's eyes: no lines, no artifacts.
4. Start MiSTerStation (F9 path): state `0x26`, its UI looks exactly as
   on the official menu at 1920x1080 and at 960x540; audio (background
   music) without stutter.
5. `mstctl setup 255 0` (colour bars video, RGB565 background, UI at
   opacity 0): `mstctl verify` must print MATCH (checksum of the composed
   frame = model); the owner sees the test layers, still, no lines.
6. `mstctl opacity 128 128`: the UI over the layers, half transparent.
   `mstctl enable` combinations; `mstctl status` (underruns must stay 0).
7. Under load: `devmem_bw` while composing (compare with step 2), music
   playing, MiSTerStation scrolling: underruns, audio, picture.
8. `misterstation.sh --stop`: F12 / OSD over the noise, state `0xA0`.
9. Clean up: `mstctl clear`, `mstctl wipe`, `load_core /media/fat/menu.rbf`,
   restart MiSTerStation as found, remove the copied files.

# 10.1 Board test of the second design (2026-11-15)

The plan above, run on the DE10-Nano at 1920x1080 (HDMI) with
MiSTerStation 0.1.0-32482fb and the owner's NeoGeo cabinet theme, watched
by a webcam facing the TV and recorded by a microphone in the room, each
measurement repeated on the official menu as the baseline:

| Step | Result |
|---|---|
| 1. Port priorities | `0xFFC250AC` 0, `0xFFC250B0` `0x21084210`, `0xFFC250B4` `0x01E10441`, `0xFFC250B8` / `BC` 0 |
| 2. Baseline | 60 vsync interrupts per second; `devmem_bw` with MiSTerStation running: `/dev/mem` writes 54 - 58 MB/s, reads 86 MB/s |
| 3. Core loaded | `CORENAME` `MENU`, frame counter at 61 per second, state `0xA0`; the OSD over the menu's rolling noise as on the official menu; no lines |
| 4. MiSTerStation | state `0x26`; the home identical to the official menu's at 1920x1080 and at 960x540 (frame size `lfb` 960x540, upscaled); static regions of the webcam picture do not move (0.00 % of pixels off by more than 40 levels, as the baseline); carousel scrolling shows the theme's slide transition exactly as on the official menu |
| 5. Test layers | `mstctl verify` MATCH (`e27e50e3`), `mstctl check` 0 bad pixels; colour bars and background still, no line band in any of 146 frames |
| 6. Opacity and enables | UI at 128 over the layers as expected (the screensaver's full-screen video playing under the test layers); every `enable` combination applied; underruns 0 |
| 7. Load | screensaver video at 1920x1080 plus the three layers plus `devmem_bw`: underruns 0 (frame counter past 25,000); `devmem_bw` while composing: writes 54 - 66 MB/s, reads 48 - 57 MB/s with MiSTerStation decoding, 90 - 93 / 163 MB/s with it stopped (the CPU, not the DDR, is the limit) |
| 8. Stop | OSD over the noise, state `0xA0` |
| 9. Cleanup | descriptor and free regions wiped, official `menu.rbf` loaded, `/media/fat/_Test` removed, MiSTerStation restarted as found |

Audio: a 440 Hz tone written straight to `/dev/MrAudio` (10 ms writes,
40 ms lead, writer never more than 0.5 ms late) and tracked in 5 ms
steps by the microphone shows no drop in 30 s on the official menu and
none in 2 x 60 s while the core composed the UI, video and background
layers under `devmem_bw`; the theme music over the core shows no more
dips than over the official menu. The first design's stutter is gone.

Found on the way:

* **The frame checksum cancels on repeated rows**: `mst_frame_checksum`
  rotates by one bit per pixel and a 1920-pixel line is 60 x 32 bits, so
  every line enters at the same rotation and an even number of identical
  lines XORs to zero. A background scaled 4x vertically, or a 960x540
  frame upscaled 2x, checksums to `00000000` (the model agrees, so
  `verify` still prints MATCH, but proves nothing there). The checksum
  needs a position-dependent term (line number, or a CRC). **Fixed**
  (ABI 1.1): the core and the model compute zlib's CRC-32 of the frame
  as RGB24, which repeated lines or columns do not cancel; `mstctl
  verify` refuses a core of another ABI version. Re-run on the board the
  same day (rebuilt core, MiSTerStation paused so the framebuffer stays
  still): MATCH with non-zero checksums for the 960x540 UI upscaled 2x
  alone (`108770bf`), the background alone (`b19bf8e2`), the UI over the
  test layers and all three layers.
* **The status block survives the official menu**: after `load_core
  menu.rbf` the magic and version stay in DDR and the frame counter
  freezes; detection must require a moving frame counter (section 11
  already says so).

# 11. What step 3 (MiSTerStation's `mister-fpga` backend) needs

* `model/mst_abi.h` and the formulas of `model/mst_ref.c`, ported to Rust:
  the descriptor writer (sequence lock with barriers), the software
  fallback drawing the same pixels when the official menu runs.
* Detection: the status block's magic and a moving frame counter at
  `0x21800100`.
* The UI: render as today into `/dev/fb0`, with alpha in the top byte,
  transparent where the background or the video shows; `FOLLOW_LFB`,
  `FMT` straight or premultiplied, `dst_size` 0, `lfb_guard`.
* Video: decode, copy the planes into a ring in the free regions
  (`/dev/mem`, 98 MB/s: size the pictures), publish each picture by
  updating the video layer's bases and `seq`, reuse a buffer once
  `applied seq` passed it.
* Background: theme image converted once to RGB565 (or ARGB) in a free
  region, scaled by the core.
* Fades and transitions: the opacities.
* On exit: clear `ENABLE` (sequence lock).

# 12. Fixes of the 2026-11-16 review (built, not tested on the board)

A review of the core on 2026-11-16 found the following; all are fixed in
the RTL, the model and the benches, built (section 6), and pass the
model tests and simulations, but **none is tested on the board yet**.

| Finding | Fix |
|---|---|
| Vertical shrinks beyond 2x (3x for the RGB layers) dropped every line whose source lines were more than 3 lines below the previous one's (96 of 192 at 2.5x, 159 of 160 at 3x): slot = line % 4 | slots found by tag, freed when no output line from the displayed one needs them (section 4, "Line fetching"): any shrink |
| An underrun blanked every layer of the line, the UI included | one readiness per layer: the late layer is left out of the line |
| The official menu's DDR clearing never wrote (`ddram.sv` waits for a free port, the arbiter held its busy until it requested) | an idle clearing sees a free port |
| An 8 bpp framebuffer was black with `ENABLE` cleared | the palette read as `sys_top` does, the UI layer decodes 8-bit pixels |
| Main read `FB_EN` = 0 back while its framebuffer was shown | command `0x40` reports Main's framebuffer while `LFB_EN` |
| A corrupt table made the core read anywhere in DDR at the port's full rate | layers bounded to the regions (state bits 8 - 10, ABI 1.2), line bursts spaced (at most 853 MB/s) |
| The HDMI timing was analysed at 148.5 MHz only | `tools/sta-hdmi.tcl` at 148.5, 185.2 and 209.3 MHz (section 6) |
| The second `seq` read could, in principle, be executed before the table's burst | issued once the burst has landed |
| The status checksum was the previous frame's at SD pixel clocks | the checksum word waits for the frame's checksum |
| The board tools wrote MiSTerStation's video ring; `mstctl` wrote `seq` byte by byte; `verify` trusted DDR sizes | the tools' region, 32-bit stores, bounded sizes, `devmem_bw` guarded and restoring |

## To test on the board

With the new `menu.rbf` (`output_files/menu.timing.txt` gives its MD5)
copied to `/media/fat/misterstation/misterstation-menu.rbf`, MiSTerStation
as found, the TV at 1920x1080 unless said otherwise:

1. **Loading**: MiSTerStation loads the core by itself when the official
   menu runs (its first board test): `CORENAME` `MENU`, the status
   block's version `0x00010002` (`0x00010003` since the memory clears,
   section 13), the frame counter running.
2. **`ENABLE` cleared = the official menu** (`mstctl clear`, or
   MiSTerStation stopped): the console at 1920x1080 and 960x540, the OSD
   and F12 over the noise, the same picture as `menu.rbf` (webcam
   comparison as on 2026-11-15).
3. **8 bpp framebuffer**: with the official menu, then with this core,
   `echo fb_cmd1 8 0 320 240 > /dev/MiSTer_cmd` and a test palette written
   4 KiB below the framebuffer: the same picture on both;
   `fb_cmd1 8888 1 ...` back.
4. **`FB_EN` read back**: Main's `video_info` pop-up and log show the
   framebuffer's size while it is shown, as on the official menu.
5. **DDR clearing** (superseded by section 13: the clear now runs once
   at the core's load): with the core loaded and the framebuffer shown,
   write a marker (`devmem 0x24000000 32 0x12345678`, and one at
   `0x24100000`); `misterstation.sh --stop` (framebuffer off): the
   clearing's counter goes through 512 Mi byte addresses, one every 32
   clocks (about 2 minutes per round, writing only from `0x24000000`
   up): both markers read back 0 within about two minutes, as with the
   official `menu.rbf` (0 writes before the fix).
6. **Shrinks**: MiSTerStation with its pre-scaling of pictures shrunk
   more than 2x turned off (MiSTerStation side, once it can rely on the
   core): videos and theme pictures shrunk 2.5x to 8x vertically show
   every line, the theme sweep's first-start black lines are gone,
   `mstctl status` underruns stay 0.
7. **Underruns**: under `devmem_bw --force` on BUF0 plus a video, any
   late line shows its UI (no black stripe across the width); underruns
   counted.
8. **Bounds**: a table with a layer outside the regions (`mstctl` and
   a hand-edited base): the layer is left out, state bit 8 / 9 / 10 set,
   the rest drawn; nothing else on screen moves.
9. **`mstctl verify` MATCH** at 1920x1080, 1280x720 and 640x480 (the
   checksum at an SD pixel clock), and in Main's modes 12 (1920x1440,
   185.2 MHz) and 13 (2048x1536, 209.3 MHz) if the TV takes them
   (`video_mode=12` / `13` in `MiSTer.ini`): no corrupted pixel, MATCH.
10. **The board plan of section 10**, steps 1 - 9, with the tools in their
    new region while MiSTerStation plays a video (step 7): no
    corruption of MiSTerStation's video, `devmem_bw` leaves the region
    as it found it; audio as on 2026-11-15.


# 13. Memory clears at the core's load (2026-11-28, first build failed on the board, fixed, not tested again)

The owner's decision after MiSTerStation's memory clearing
study[^clearing]: the official menu core's ranges, cleared once at full
speed when the core is loaded (section 4, "Memory clears"). Built
(section 6) and passing the model tests and simulations.

**Board test of the first build** (2026-11-28, MD5 `6daca66d...`,
sha256 `78b2b167...`): markers `0xA5A5C3C3` at `0x24000000`,
`0x30000000` and `0x3FFFFFF8`, then MiSTerStation loading the core
after a game: version `0x00010003`, state `0x1807`, 0 underruns, but
`mstctl status` printed "ddr3 done, 0 clocks" and the three markers
were still there 20 s later (`mstctl cleared`: 3 non-zero words). The
synthesis report showed why: the DDR3 clear's `done` "stuck at VCC",
every other register of it removed. `output reg done = 0` in the port
list: Quartus ignored that initial value under the project's power-up
don't care, chose 1, and the clear was done before it began. Fixed
(`86491e5`): the power-up values in the module body; a bench run with
the reset never asserted; `tools/check-kept.sh` on the synthesis
report, which rejects that build. **The fixed build is not tested on the
board yet.**

| What | Change |
|---|---|
| `menu.sv` | the slow SDRAM and DDR3 counters, their framebuffer pause and the `rtl/ddram.sv` instance removed; `mst_sdram_clear` and `mst_ddr_clear` instead; the core's reset and the SDRAM's done synchronized to `clk_mem` |
| `rtl/mst/mst_sdram_clear.sv` | the official size probe, moved unchanged from `menu.sv`, then the 32 MiB clear at the controller's full rate, once after each probe |
| `rtl/mst/mst_ddr_clear.sv` | the DDR3 clear: paced 32-beat bursts, start-over after a reset, done and its length; every register's power-up value in the body |
| `rtl/mst/mst_ddr_arb.sv` | master B may write bursts: the grant is held until a burst's last beat; master B is granted only when the compositor waits for no read data (its read beats counted) |
| `rtl/mst/mst_compositor.sv` | ABI 1.3: state bits 11 and 12, the clear's length at `0x124` |
| `model/mst_abi.h`, `tools/mstctl.c` | the 1.3 constants; `mstctl status` prints the clears, `mstctl cleared` counts the non-zero words of the DDR3 range |
| `tools/check-kept.sh`, `tools/build.sh`, `justfile` | the build and `just release-rbf` fail when synthesis removed the clears' registers |

## To test on the board

With the new `menu.rbf` (MD5 `769fd88cfd684032249c40d943195295`)
copied to `/media/fat/misterstation/misterstation-menu.rbf`,
MiSTerStation as found:

1. **First, nothing else broke**: the core loads as before (`CORENAME`
   `MENU`, version `0x00010003`, the frame counter running), MiSTerStation
   takes the screen, the UI looks as on 2026-11-15, `mstctl status` shows
   0 underruns.
2. **The clears end**: within about 2 s of the load, `mstctl status`
   prints `clear: ddr3 done, ... clocks (... s), sdram done`, with a
   length that is not 0 (0 meant the clear was missing, as in the first
   build). Record the
   DDR3 length: about 0.55 s expected with the DDR free; more if the
   HPS controller's write path or the CPU (Main restarting) slows the
   port's writes.
3. **The DDR3 is clean at every load, framebuffer shown**: markers
   (`devmem 0x24000000 32 0x12345678`, the same at `0x30000000` and
   `0x3FFFFFF8`) written with MiSTerStation on screen, then a game
   launched and quit (MiSTerStation reloads the core): the markers read
   0 and `mstctl cleared` reports 0 non-zero words. The official menu's
   clear needed 2 minutes with the framebuffer hidden.
4. **No underrun while it clears**: `mstctl status` underruns unchanged
   across a load; for a harder case, load the core by hand (`load_core`)
   while MiSTerStation keeps its 1080p UI and a video on screen, and look
   for lines or stutters (webcam and microphone as on 2026-11-15).
5. **The probe is kept**: Main's log shows "Got SDRAM module type" with
   the module's size; a large NeoGeo set launched from MiSTerStation
   right after the boot shows no "not enough memory".
6. **Launches do not wait**: from the button to the core's start, as
   before (MiSTerStation does not read the done bits).
7. **The symptoms the study lists** (MSX reloaded after itself, ZX
   Spectrum after Atari 800 with `LOAD ""`, ColecoVision after another
   SDRAM core), launched from MiSTerStation: expected to start cleanly
   now.

[^menu]: Menu_MiSTer
[^template]: Template_MiSTer
[^main]: Main_MiSTer
[^kernel-fb]: MiSTer_fb kernel framebuffer driver
[^abi]: Compositor descriptor ABI
[^study]: MiSTerStation FPGA acceleration study
[^clearing]: MiSTerStation: clearing the cores' memory under MiSTerStation
[^terminator]: The framework's f2sdram_safe_terminator
[^layers]: MiSTerStation: a layered composition in the MiSTer's FPGA


# 14. Stage B, first part: the second port and the bilinear background (ABI 1.5, 2026-11-29, not tested on the board)

Stage B of MiSTerStation's layered composition study[^layers], the
core's side of its first two items, decided by the owner on 2026-11-29:
the background layer on a second DDR port, so that a full-width
XRGB8888 camera page fits under a 1:1 1080p UI, and the background in
XRGB8888 with bilinear sampling (sub-pixel camera positions, smooth
zooms), the RGB565 and nearest paths kept. The master fade, a third
plane, wrap, the UI's occupancy map and the video's effects are not
done yet.

| What | Change |
|---|---|
| `sys/sys_top.v`, `sys/emu_ports.vh` | under `MISTER_COMPOSITOR`: `ram2` at `DDRAM_CLK` and to `emu` (`DDRAM2_*`), ALSA's reads to `emu` (`ALSA_*`), `ddr_svc` left out (section 3, item 5) |
| `rtl/mst/mst_ram2_arb.sv` | the second port: ALSA first, across the audio clock; the background's reads with the rest |
| `rtl/mst/mst_bg_fetch.sv` | the background's fetcher on `ram2`: the main fetcher's slots and pace, the top and bottom lines of a bilinear layer |
| `rtl/mst/mst_bg_layer.sv` | the background's pixel path: even / odd banks, two copies, the four neighbours decoded and interpolated per channel, nearest = bilinear without fractions |
| `rtl/mst/mst_compositor.sv` | the background taken out of the main fetcher and its line state; `BILINEAR` parsed; the next table read once both fetchers are idle; version 1.5 |
| `menu.sv` | `mst_ram2_arb` between `ram2`, ALSA and the compositor |
| `model/` | `BILINEAR` in the model and its tests (whole-pixel positions give the nearest picture in every format) |
| `sim/` | the second port, the ALSA model, the scenarios of section 6 |
| `tools/mstctl.c` | `mstctl page UIOP` and `mstctl pan SECONDS` (below); `verify` reads the page |
| `tools/check-kept.sh` | the second port's grant, ALSA's ready toggle and the fetcher's read request in the netlist |

## Bandwidth

Per 1080p60 output line (14.81 us), the study's census case of a camera
page under the full UI:

| Layer set | `ram1` | `ram2` | Total |
|---|---|---|---|
| 1:1 ARGB UI + XRGB8888 page | 7,680 B (498 MB/s) | 7,688 B (499 MB/s) | 997 MB/s |
| + full-screen 720p video | 8,960 B (581 MB/s) | 7,688 B (499 MB/s) | 1,080 MB/s |
| either port's cap | 12,630 B (853 MB/s) | 12,630 B (853 MB/s) | 1,707 MB/s |

A bilinear page at 1:1 reads one new source line per output line (the
line below is the next line's top one), as a nearest one: bilinear costs
no bandwidth there. Shrunk 2x or more, each output line needs two new
lines (as the video's shrinks). The renderer's slowdown at about
1,000 MB/s of FPGA reads is about 37 %, extrapolated from step 0 of the
background study; to measure.

## What MiSTerStation's side must do

* Read the core's version (status `0x104`) and use the page as a 32-bit
  bilinear background only from `0x00010005`: write `BILINEAR` (bit 9 of
  the background's `ctrl`) and XRGB8888 pages (`FMT` 0, or 2 for a
  premultiplied page with transparency), base moved by whole pixels and
  the fraction in `offs_x` / `offs_y` (`step` `0x10000` at 1:1), the
  source one pixel wider and taller than the screen (the bilinear right
  and bottom neighbours: 1921x1081). Before 1.5 keep stage A's RGB565
  nearest page, which 1.5 still draws as before.
* Its port of the model (the ABI fixture of
  `scripts/check-compositor-fixture.sh`): `bilinear` in the RGB layer,
  the bilinear background's pixel for the software fallback.
* The page buffers in the cores' DDR3, written once the clear is done
  (state bit 11, as for 1.4).
* Nothing for audio: ALSA's ring is read by the core now, from the same
  addresses, with the same protocol.

## What it leaves for stage C

Stage C's sprite layer takes two inputs from the Voodoo FPGA study: a
non-blocking texture cache in front of a bilinear sampler, and burst
merging of consecutive accesses at the port's arbiter. Stage B is laid
out for them:

* **The sampler is separate from its memory.** `mst_bg_layer`'s stages
  from the four raw pixels on (decode, then the per-channel bilinear
  arithmetic, 12 DSP blocks) depend on nothing but four texels and the
  fractions: they can become a module fed either by the background's
  line slots or by a sprite tile cache. A non-blocking cache serves hits
  while a miss is fetched; the sampler only needs a valid flag per
  texel quad, as the line slots' readiness is today (a late layer is
  left out of the line, the others drawn).
* **The fetchers already track bursts by destination.** Each read FIFO
  entry carries its slot, first word and beats, and the data lands in
  order: a merged burst (two consecutive requests to consecutive
  addresses issued as one, within the 8-bit burst count of the port)
  needs one more field, the beat at which the destination changes, not
  a new structure. `mst_ram2_arb` passes B's bursts through unchanged and
  counts their beats only, so merging can live in the fetcher or in the
  arbiter.
* **Bandwidth.** The census puts C's sprites at 7.7 to 23 KB a line on
  top of the pages: `ram2` has about 5 KB a line left beside a full-width
  page, `ram1` about 3.7 KB beside the 1080p UI and a 720p video. C
  should therefore read sprites from whichever port has room, and favour
  16-bit or palettized sprite formats, as the study says.

## To test on the board

With the new `menu.rbf` (MD5 `4a82b906cb4a5e64852d95872bd344d6`) copied to
`/media/fat/misterstation/misterstation-menu.rbf`, MiSTerStation as found
(it writes 1.4 tables: nothing it shows may change):

1. **Nothing else broke**: version `0x00010005`, the frame counter
   running, MiSTerStation's UI as before at 1920x1080 (stage A's RGB565
   page during a carousel slide included), `mstctl status` 0 underruns,
   the clears done (section 13).
2. **Audio on the shared port**: the 440 Hz tone test of 2026-11-15
   (written to `/dev/MrAudio`, tracked by the microphone) for 60 s with
   the core composing, then for 60 s under `mstctl page` + `mstctl pan
   60` (below): no drop, as on the official menu. ALSA's ring is now read
   at the core's clock on a port shared with the background: this is the
   test that matters most.
3. **The page**: MiSTerStation stopped (`misterstation.sh --stop`), Main's
   framebuffer at 1920x1080 ARGB, `mstctl page 255` then `mstctl verify`:
   MATCH (the bilinear background under Main's framebuffer, the model's
   checksum); then `mstctl page 128` (the page through the half
   transparent framebuffer) and `verify` again.
4. **Underruns at about 1 GB/s**: `mstctl pan 60` (the camera moving by
   0.3 and 0.1 pixels a frame): 0 underrun lines; the webcam sees the
   page glide without stepping or tearing. Again with `devmem_bw --force`
   running (the CPU loading the DDR3), and with MiSTerStation's video
   playing in the video layer: underruns counted, the renderer's
   slowdown measured (`devmem_bw`'s figures against step 2 of section
   10).
5. **The port priorities** (`0xFFC250AC`, `0xFFC250B0` - `0xFFC250BC`,
   read only): port 2's priority and weight, now that it carries 500 MB/s
   instead of 0.2.
6. `mstctl wipe`, `mstctl clear`, MiSTerStation restarted as found (the
   page lies in the cores' DDR3: the next load of the core clears it).


# 15. Stage C: the sprite layer (ABI 1.6, 2026-12-01, not tested on the board)

Stage C of MiSTerStation's layered composition study[^layers]: a sprite
layer with scale, opacity and clip, several sprites a line, for the
carousel's logos, the info bar, panel fades and Batocera's translate,
scale and opacity storyboards. The study defines it as up to 64 sprites a
frame and 8 a line, horizontally disjoint spans, bilinear, each with its
own source row, opacity and clip; it asks C to read its sprites from
whichever port has room and to favour 16-bit or palettized formats, and
takes two inputs from the Voodoo FPGA study: a non-blocking texture cache
in front of the bilinear sampler, and merging consecutive accesses into
bursts. The ABI is in the [descriptor ABI](compositor-abi.md), "Sprite
block".

| What | Change |
|---|---|
| `rtl/mst/mst_sampler.sv` | new: the decode and bilinear stages taken out of `mst_bg_layer`, fed four raw texels a clock by the background's line slots or the sprites' row cache; with `SPR` the ARGB4444 and palettized formats (four palette copies, one read each, two clocks more) |
| `rtl/mst/mst_bg_layer.sv` | its stages 7 - 15 are `mst_sampler` (without `SPR`): the same pixels, the same latency |
| `rtl/mst/mst_spr_fetch.sv` | new: the sprite list, the check of each sprite, the lines' spans, the row cache's tags and its fetching on both ports with merged bursts, the lines' readiness |
| `rtl/mst/mst_spr_layer.sv` | new: the span table, the span walker, the row cache's data, the sampler |
| `rtl/mst/mst_spr_arb.sv` | new: on each port, the primary master first and the sprite fetcher with what it leaves, under one 853 MB/s cap |
| `rtl/mst/mst_compositor.sv` | the sprite block read after the table, the fetcher started with the frame, a fourth blend (latency 36 clocks instead of 31), the sprite state in the line bundle, state bits 13 and 14, version 1.6 |
| `rtl/mst/mst_bg_fetch.sv` | waits for the port's sprite debt before a line burst (`pace_ok`, always set without sprites) |
| `model/` | the sprite block, the formats, the walker, the order; tests |
| `sim/` | the scenarios below, sprite reads per port, merged bursts |
| `tools/mstctl.c` | `mstctl sprites`, `mstctl carousel`; `verify` reads the sprite blocks and logos |
| `tools/check-kept.sh` | the sprite fetcher's read requests and both ports' grants to it in the netlist |

## Choices

* **Spans at scanout (the study's option b), not a line renderer.** The
  pixel side draws one span a pixel at the HDMI clock from a cache of
  source rows, as the background does from its line slots: the sprites
  cost no throughput, a line holds 8 spans whatever their width, and no
  line buffer is written and read back. Overlapping sprites need no
  second layer for the cases the census found (logos side by side, a
  panel beside a list): a later span cuts the one before it, which is
  defined, tested and reproduced by the model. A scanline renderer
  (option d, exact z-order between any sprites) would need two pixels a
  clock at the memory clock for a 1080p line of sprites, twice the
  sampler's DSP blocks, and a line buffer cleared every line.
* **ABI 1.6, not 2.0.** The sprite block hangs off two words of the
  header that 1.5 reserves and writes as zero, so a 1.5 table has no
  sprites and draws as before (every earlier scenario of the bench still
  matches the model, which draws a table without sprites as 1.5 did),
  and the core still accepts every 1.x table.
  The block is a pointer, not more table: MiSTerStation double-buffers
  it and flips it with the table's sequence lock, as it does the video's
  pictures, and the table's read stays one 32-beat burst.
* **Descriptors laid out as the RGB layers.** 64 bytes, the same fields
  and offsets, `PAL` in two bits of `ctrl` that the layers reserve: one
  packer for both in MiSTerStation, the same position rules (nearest or
  bilinear, the clip by `offs_x` / `offs_y`).
* **List order is z-order and x-order.** The walker needs each line's
  spans by increasing `x`; a hardware sort of 64 sprites a line is avoided
  by asking for the list sorted by `dst_x` (the subsequence of a line's
  sprites is then sorted too). The first 8 sprites of a line in list order
  are kept: MiSTerStation knows its sprites and orders them.
* **Formats.** ARGB4444 (16 bits, 4-bit alpha) and 8-bit palettized
  (straight or premultiplied entries, four palettes of 256 per frame) on
  top of the layers' five. A palettized logo costs a quarter of its
  ARGB8888 bandwidth with an 8-bit alpha; ARGB4444 half, for sprites
  with many colours. Four palettes cover a carousel of five logos (the
  centred one and its neighbours) and cost 16 M10K blocks (four copies,
  one read each); more palettes would cost blocks D needs.
* **The row cache is the "non-blocking texture cache".** 32 entries of
  128 words (1 KiB), tagged by sprite and source row, filled by a fetcher
  that runs up to 3 lines ahead of the display. The cache line is a
  sprite's row because C has no rotation: every texel of a fetched row is
  used by the line that needs it, and a row shared by several output
  lines (upscaling, a bilinear bottom row that is the next line's top
  row) is fetched once. It is non-blocking: a miss is fetched while the
  fetcher goes on with the other rows; at the display, a span whose rows
  are not there is left out of its line (the sampler gets `in = 0`),
  never the line. D's affine engine needs tiles instead (a turned sprite
  crosses rows); it can feed the same `mst_sampler` from a tile cache.
  32 entries hold the 16 rows of a line of 8 bilinear spans twice: when
  every line needs new rows for all its spans (a 3x vertical shrink),
  the fetcher runs one line ahead, as the video does at its shrinks.
* **Rows of at most 1 KiB** (with their first word's offset), so that a
  cache entry is one row: 256 pixels of 32 bits, 512 of 16, 1,024 of 8.
  A wider element is several sprites side by side, a wider logo a 16-bit
  or palettized one. A sprite that does not fit is left out (state bit
  14), not cut: the model then draws what the core draws.
* **Burst merging in the fetcher.** Each port arbiter would only see one
  master's commands; the fetcher sees the jobs. When a row's last burst
  is shorter than 64 beats and the next queued row starts where it ends
  (a sprite whose stride is its row length: consecutive rows of a
  bilinear sprite, a shrunk sprite's rows), one burst carries both, the
  beat where the destination changes in the burst's record (the field
  section 14 foresaw). The bench counts the bursts that cross from one
  sprite row into the next.
* **Both ports, the spare only.** The sprite fetcher presents each burst
  to the port that would take it now (ram2 first, where the page leaves
  about 4.9 KB a 1080p line, then ram1, where the UI and a 720p video
  leave about 3.7 KB). `mst_spr_arb` puts it on the port only when the
  port's primary master presents nothing and the port's pacer (1.25
  clocks a beat after every read burst) is 0, then holds that master as
  long after the sprite burst: every burst on the port is followed by
  1.25 clocks a beat without a line burst, so each port stays under
  853 MB/s for both masters together. A request the primary master keeps
  waiting is withdrawn (it was never on the port) and goes to the other
  port: without that, a sprite burst offered to ram1 waited behind the
  UI's fetch of a whole line while ram2 was idle, and the bench's 3x
  vertical shrink lost 13 lines. Each port's data lands in a 256-word
  FIFO, both drain into the cache at a word a clock.
* **Without sprites nothing changes**: the arbiters pass the primary
  masters through, their pacing gate stays open, the fetcher is idle, the
  sprite blend gets transparent black (its output is its destination
  exactly). Only the output's latency grows by 5 clocks, with the syncs.

## Bandwidth

Per 1080p60 output line (14.81 us), each port capped at 12,630 bytes:

| Layer set | `ram1` | `ram2` | Left for sprites |
|---|---|---|---|
| 1:1 ARGB UI + XRGB8888 page | 7,680 B | 7,688 B | 4,950 + 4,942 B |
| + full-screen 720p video | 8,960 B | 7,688 B | 3,670 + 4,942 B (about 8.6 KB, 580 MB/s) |

The census's carousels need 7.7 to 23 KB a line of ARGB8888 sprites; in
the palettized format a quarter: carbon's five logos about 3.1 KB, art-
book-next's cards 4.4 KB, epicnoir's vertical logos 5.8 KB, all under
the 8.6 KB left beside the page, the UI and a video; in ARGB4444 half.
Measured in the bench (Verilator, the DDR3 clear running, random waits
and latencies, both ports):

| Scenario | Sprites | `ram1` | `ram2` |
|---|---|---|---|
| carousel: page, 720p video, UI, 5 logos (4 palettized, 1 ARGB4444) on a 250-line band | 29 MB/s (9 + 20) | 590 MB/s | 519 MB/s |
| 8 ARGB4444 sprites on every line, 1,000 bytes a row each (8 KB a line), over the page and the UI | 519 MB/s (264 + 255) | 762 MB/s | 753 MB/s |

No underrun in either; the second is about the most the two ports carry
together (1,515 MB/s of 1,707). The renderer's slowdown at that load
(step 0's 3.7 % per 100 MB/s, extrapolated) would be about 55 %: a load
for a moving carousel, not a still screen.

## Verification

The model's tests (`make -C model test`): a table without sprites packs
and draws as before 1.6; the descriptor's packing; bilinear sprites at
whole pixels equal the nearest ones in all eight formats; ARGB4444 and
palette decoding, premultiplied entries; the walker (ten sprites on a
line, the first eight drawn; a span cutting another; equal starts); the
order under the UI, and with `VIDEO_ABOVE_UI`; the rules (rows up to
1,024 bytes with their offset, odd strides, palettes loaded, regions, the
block's region, a count over 64).

The bench (`make -C sim`), every pixel against the model, the status
block, no underrun, under the DDR3 clear and the ALSA model, adds:

* the carousel above (merged bursts counted);
* 8 sprites a line over the page and the UI (8 KB a line);
* every format, nearest and bilinear, swapped, odd bases and strides
  (not multiples of 8), up and down scales, offsets off the source, ten
  sprites on one band, overlapping and equal starts, and three sprites
  left out (below the regions, a 1,200-byte row, an unloaded palette:
  state bit 14);
* the same with `VIDEO_ABOVE_UI` and the video over everything;
* 8 bilinear sprites shrunk 3x vertically (16 new rows a line);
* a block past the regions' end (state bit 13, no sprites).

**All match the model with 0 mismatching pixels and no underrun**, and
every earlier scenario still does (their tables have no sprites); ALSA's
91,556 reads all return the ring's words, at most
1.22 us after the request, as in 1.5 (its samples are 20.8 us apart).
The carousel's first lines merged 93 bursts across two rows. A first
version of the fetcher, which kept a sprite burst offered to `ram1`
until the UI's fetching let it through, lost 13 lines of the 3x shrink
(the cache must refill a whole line of rows in one line time there);
withdrawing it to the free port fixed that. The whole bench takes about
8 minutes. Under `just sim-stress` (both ports 40 % busy, 20 % gaps,
latencies up to 200 clocks) every scenario passes too, the 8 KB a line
of sprites included (757 + 759 MB/s), and ALSA's reads take at most
3.17 us (2.24 us in 1.5: up to 382 beats of the background's and the
sprites' bursts may now be ahead of one, against 20.8 us between
samples).

## Build

Built with Quartus Prime Lite 17.0.2, `tools/build.sh`, fitter seed 1,
4 processors (`QUARTUS_THREADS=4`), from the sources of commit `43b421d`,
`menu.rbf` MD5 `8df1a9e9a9c45326ca04af5fe930fe71`, not tested on the
board; against the ABI 1.5 build (section 6):

| | Whole core | 1.5 | Compositor | `mst_spr_fetch` | `mst_spr_layer` (its sampler) | `mst_spr_arb` x2 |
|---|---|---|---|---|---|---|
| ALMs | 15,674 / 41,910 (37 %) | 11,866 (28 %) | 8,334 (4,551) | 2,463 | 947 (500) | 66 + 64 |
| M10K blocks | 277 / 553 (50 %) | 184 (33 %) | 219 (124) | 12 | 78 (16) | 1 + 1 |
| DSP blocks | 93 / 112 (83 %) | 75 (67 %) | 60 (42) | 2 | 12 (12) | 0 |
| Registers | 28,295 | 20,798 | 16,748 (9,244) | 4,597 | 1,753 | 74 + 74 |

The row cache's data is 52 M10K blocks (two copies of two banks of
2,048 x 64 bits), the palettes 16, the span table 4, the list 4, the
ports' data FIFOs 6. The background's `mst_sampler` (12 DSP, as its
stages in 1.5) now holds the bilinear fraction's delay in 3 M10K blocks
(a RAM-based shift register Quartus chose; `mst_bg_layer` 56 blocks
against 53); an `AUTO_SHIFT_REGISTER_RECOGNITION OFF` on the sampler
would give them back at the next build. `tools/check-kept.sh` passes.

Timing, slow 1100 mV 100 C model, **all clocks met**, against 1.5:

| Clock | 1.6 | 1.5 |
|---|---|---|
| HDMI, 148.5 MHz | +0.225 ns (the compositor's paths +0.227 ns) | +0.371 ns (compositor +1.011 ns) |
| `clk_mem`, 133.33 MHz | +0.435 ns | +0.701 ns |
| `CLK_VIDEO`, 100 MHz (the Template's `yc_out`) | +0.056 ns | +0.178 ns |
| `clk_sys`, 100 MHz | +0.984 ns | +1.623 ns |
| HPS clock | +1.561 ns | +1.819 ns |
| worst hold, recovery, removal | +0.256, +3.083, +1.172 ns | +0.245, +3.471, +1.044 ns |
| HDMI at 185.203 / 209.318 MHz (Main's modes 12, 13; not met in 1.5 either) | -1.108 / -1.730 ns | -0.962 / -1.584 ns |

The first build of stage C (the commits before `43b421d`) missed
`clk_mem` by 0.983 ns (the ports' acceptance and read-data ready
through the fetcher's burst records, inferred as RAMs, into its
counters; one read-data register shared by every line memory and the
sprite block) and the HDMI clock by 0.483 ns (the texels' selection
into the palette RAMs' address registers); `43b421d` pipelines them
(the sprites' output at stage 17), and the bench passes again on it.
At 148.5 MHz the compositor's worst paths are now its own (+0.227 ns),
no longer `ascal`'s: the slack left for stage D is small, and D will
need seeds swept and its paths pipelined from the start.

## What MiSTerStation's side must do

* Use the sprite layer only from version `0x00010006` (status `0x104`);
  before, keep stage B's path (1.5 tables draw as they did).
* Write the sprite block in the cores' DDR3 once the clear is done
  (state bit 11), two of them (or more) used in turn: point the table's
  `spr_list` at the new one under the sequence lock, reuse the old one
  once `applied seq` has moved past the table that referenced it.
* Render each promoted element (a carousel logo, the info bar, a
  storyboard's element) once, at the largest scale it takes, over
  transparent black, into its source: palettized (`FMT` 7, premultiplied
  entries from the one-pass alpha) or ARGB4444 when 256 colours do not
  do, rows of at most 1 KiB (8-byte aligned rows give the full 1,024
  bytes), stride = row length rounded up to 8 bytes (consecutive rows then
  merge into bursts). Elements wider than a row: several sprites side by
  side.
* Each frame: the sprites by increasing `dst_x`, at most 8 on any line
  (more are left out, the first 8 in list order kept), each with its
  scale (`step_x`, `step_y`), sub-pixel position and clip (`offs_x`,
  `offs_y`, `dst_*`), `OPACITY` and `BILINEAR`. Overlapping sprites only
  where the later one may cut the earlier one; otherwise draw them in
  the UI layer.
* The order: the sprite layer is right under the UI, over the video (or,
  with `VIDEO_ABOVE_UI`, under the UI and the video).
* Its port of the model (the ABI fixture of
  `scripts/check-compositor-fixture.sh`): the sprite block's packing, the
  new formats, the walker and the rules, for the software path that draws
  the same frames on the official menu core and for its own tests.
* Read state bits 13 and 14 in tests (a block or a sprite left out), and
  the underrun counter (late spans).

## What stays open for stage D (affine)

* **Turned sprites**: an affine DDA per span (`u`, `v` from `x` with four
  steps) instead of the per-row fetch, and a tile cache (8x8 tiles, 32 to
  48 KB per active sprite) feeding the same `mst_sampler`; the row cache
  of C does not serve rotations (each output line crosses many rows).
* **DSP blocks**: C's sampler, its blend and the fetcher's multiplier
  bring the core to 93 DSP blocks of 112 (83 %, 18 more than 1.5) and
  277 M10K of 553 (50 %); D's affine DDAs and second
  sampler need the blocks the study plans to take back from `ascal`'s
  unused filters.
* **Exact z-order between overlapping sprites** (a second sprite layer,
  or a line renderer), not needed by the census's carousels.
* **Sorting in hardware**: C asks for the list by increasing `dst_x`.
* **More palettes or a palette per sprite**, if themes need more than
  four at once.
* **The SDRAM add-on** as a third source (stage E), for static sprites.

## To test on the board

With the new `menu.rbf` copied to
`/media/fat/misterstation/misterstation-menu.rbf`, MiSTerStation as found
(it writes 1.5 tables: nothing it shows may change), the tools of
`make -C tools` on the board:

1. **Nothing else broke**: `mstctl status` prints version `0x00010006`,
   the frame counter running, 0 underruns, the clears done (section 13),
   "sprites: block ok, none left out"; MiSTerStation's UI as before at
   1920x1080 (stage A's page during a carousel slide included).
2. **The sprites**: MiSTerStation stopped (`misterstation.sh --stop`),
   Main's framebuffer at 1920x1080 ARGB, `mstctl sprites 255` then
   `mstctl verify`: MATCH (the page, five logos over it, under Main's
   framebuffer: the model's checksum); then `mstctl sprites 128` and
   `verify` again. The webcam sees the five soft-edged ellipses of four
   colours, the centred one larger and opaque, over the page's grid.
3. **The carousel moving**: `mstctl carousel 60` (a move a second,
   500 ms ease-out, the page's camera following): it prints 0 underrun
   lines; the webcam sees the logos glide, grow and fade without
   stepping, tearing or flicker. Again under `devmem_bw --force` (the CPU
   loading the DDR3) and with MiSTerStation's video playing in the video
   layer (the heaviest case: both ports carry sprites): underruns
   counted.
4. **Audio on the shared port**: the 440 Hz tone test of 2026-11-15 for
   60 s under `mstctl carousel 60`: no drop. ALSA's reads now wait
   behind the background's and the sprites' bursts (in the bench at most
   1.22 us, 3.17 us under stress, against 20.8 us between samples).
5. **The port priorities** (`0xFFC250AC`, `0xFFC250B0` - `0xFFC250BC`,
   read only), as in section 14.
6. `mstctl wipe`, `mstctl clear`, MiSTerStation restarted as found (the
   page and the sprite blocks lie in the cores' DDR3: the next load of
   the core clears them).

# 16. A second picture layer (ABI 1.7, 2026-12-05)

MiSTerStation's step 2 of its background layer study (the owner's
decision of 2026-12-05): a second picture layer so that the FPGA itself
composes two large pictures under the UI, a cross-fade (the outgoing
picture fading out, the incoming one over it fading or sliding in) or a
slide (two pictures side by side), carbon-batocera's held system carousel
being the measured case (two 1280x720 pictures cross-fading over the
whole screen, about 30 ms of the 71 to 77 ms of a half-size frame's work
on the CPU). MiSTerStation uploads the pictures ahead, while the screen
rests: a motion only changes the table. The ABI is in the [descriptor
ABI](compositor-abi.md), "Layer 2".

| What | Change |
|---|---|
| `rtl/mst/mst_compositor.sv` | layer 2's descriptor read after the table (8 beats at `0x200`, before the second read of `seq`) into words 32 - 39 of the descriptor memory, parsed with the header's flag bit 2; its bounds check (state bit 15); a second `mst_bg_fetch` and `mst_bg_layer`; the two fetchers behind an `mst_spr_arb` (the background first) in front of the second port's; one more blend (stages 20 - 25), the output at stage 41 instead of 36; version 1.7 |
| `rtl/mst/mst_spr_arb.sv` | `pace_in`: an instance can be the primary master of another one (its B waits for the outer pace too, its `a_pace_ok` follows it); 16 bursts in its order FIFO (the second port may have the background's, layer 2's and the sprites' 3 each in flight) |
| `model/` | `MST_FLAG_LAYER2`, `MST_L2_ADDR`, `MST_ST_REJ_LAYER2`, `mst_layer2_pack` / `unpack`, layer 2 in `mst_ref_config` and `mst_ref_compose`; tests |
| `sim/` | layer 2's descriptor written with every table; the scenarios below |

## Choices

* **The background's twin, not a new kind of layer.** The same formats,
  `BILINEAR`, opacity and placement: the table swaps two addresses at
  each step of a carousel, the incoming picture becoming the outgoing one.
  The 1.6 layers could hold two pictures (the background and the video),
  but of different formats and in a fixed order; a second YUV layer would
  cost 15 DSP blocks.
* **A descriptor beside the table, behind a flag.** The 256-byte table is
  full; the table's 4 KiB page has room after the status block. A writer
  of 1.6 writes flag bit 2 as zero (reserved bits are written as zero),
  so whatever lies at `0x200` is ignored: 1.6 tables draw as before (every
  earlier scenario of the bench still matches).
* **The second port, behind the background.** `mst_spr_arb` already
  shares a port between a primary master and another one under one pace
  and routes the data by order; chained (`pace_in`) it puts layer 2 behind
  the background, both together the primary master of the port's sprite
  arbiter. Layer 2 waits at most for the background's bursts in flight.

## Bandwidth

Per 1080p60 output line, the second port capped at 12,630 bytes: two
1280x720 XRGB8888 pictures stretched to 1920x1080 read 6,827 bytes a line
on average (443 MB/s, measured in the bench) and 10,240 on a line where
both start a source line; two 1920x1080 ones at 1:1 would need 15,360 (a
pair MiSTerStation does not ask for).

## Verification

The model's tests: layer 2 packed and unpacked; ignored without its flag
(whatever lies at `0x200`); alone, the same frame as the background with
the same picture; a cross-fade pixel by pixel the second blend over the
first; the same order with `VIDEO_ABOVE_UI`; outside the regions, left
out with state bit 15.

The bench (`make -C sim`), every pixel against the model, no underrun:
a cross-fade of two 1280x720 XRGB8888 bilinear pictures stretched 1.5x
under the 1:1 1080p UI (498 + 443 MB/s), the same under the 720p video
(581 + 443 MB/s), the pictures swapped with layer 2 premultiplied, R/B
swapped and cut at the left edge by its offset with `VIDEO_ABOVE_UI`,
layer 2 outside the regions (state bit 15), and a valid layer 2 without
its flag (ignored). **All match the model with 0 mismatching pixels and
no underrun**, every earlier scenario too; ALSA's reads at most 1.22 us.
Under `just sim-stress` all pass too, ALSA's reads at most 3.58 us (3.17
in 1.6).

## Build

Built with Quartus Prime Lite 17.0.2, `tools/build.sh`, 4 processors
(`QUARTUS_THREADS=4`), from the sources of commit `7c3c697`, **fitter
seed 3** (`menu.qsf`), `menu.rbf` MD5 `0d3ebda12d775ccce2dca625969f9de7`;
against the ABI 1.6 build (section 15):

| | Whole core | 1.6 | Compositor | layer 2's `mst_bg_layer` | its `mst_bg_fetch` | `blend_bg2` | `arb_bg` |
|---|---|---|---|---|---|---|---|
| ALMs | 17,103 / 41,910 (41 %) | 15,674 (37 %) | 9,671 | 589 | 560 | 57 | 71 |
| M10K blocks | 331 / 553 (60 %) | 277 (50 %) | 273 | 57 | 0 | 0 | 1 |
| DSP blocks | 110 / 112 (98 %) | 93 (83 %) | 77 | 12 | 1 | 4 | 0 |
| Registers | 31,443 | 28,295 | | | | | |

Timing, slow 1100 mV 100 C model, **all clocks met** with seed 3:

| Clock | 1.7, seed 3 | 1.6 |
|---|---|---|
| HDMI, 148.5 MHz | +0.239 ns (the compositor's paths +0.417 ns) | +0.225 ns (+0.227 ns) |
| `clk_mem`, 133.33 MHz | +0.047 ns | +0.435 ns |
| the other clocks (worst) | +0.968 ns | +0.056 ns |
| worst hold | +0.236 ns | +0.256 ns |
| HDMI at 185.203 / 209.318 MHz (Main's modes 12, 13; not met in 1.6 either) | -1.094 / -1.716 ns | -1.108 / -1.730 ns |

Seeds 1 and 2 of the same sources missed `clk_mem` by 0.402 and
0.325 ns (seed 1 also the HDMI clock by 0.115 ns, in `ascal`): the
paths from the HPS port's `cmd_ready` (the core's own port, whose
acceptance reaches the main fetcher's per-slot burst counters and its
state register in the same clock), placed 3.3 ns of routing away from
the compositor now that the DSP blocks are nearly all used. Layer 2's
own logic is not on them. `clk_mem` keeps 47 ps with seed 3: the next
change of the core should register the burst counters' increment (a
clock later is safe: a burst's data comes back tens of clocks after it
is accepted) before it adds logic. `tools/build.sh`'s `quartus_sta`
pass crashed at its exit twice (17.0.2's known crash); its analysis was
run again alone. `tools/check-kept.sh` passes.

## What MiSTerStation's side must do

* Read the core's version (status `0x104`) and use layer 2 only from
  `0x00010007`: set flag bit 2 and write the 64 bytes at `0x200` under
  the sequence lock, as the table. Before 1.7 write neither.
* The pictures in the cores' DDR3 once the clear is done (state bit
  11), as the camera pages and the sprites.
* Keep a pair within the second port: two 1280x720 XRGB8888 pictures
  stretched to 1080p fit (6.8 KB a line), two 1080p ones do not.
* Its port of the model (the ABI fixture): layer 2's packing and frames.

## To test on the board

With the new `menu.rbf` loaded (`load_core`), MiSTerStation as found
(it writes 1.6 tables when it is older: nothing it shows may change),
then the layer 2 build of MiSTerStation: the status block's version
`0x00010007`, 0 underruns, a theme cross-fading its systems' pictures
(carbon-batocera's carousel) composed by the two layers (its debug log:
"two pictures move to the FPGA's layers"), the audio unchanged.
