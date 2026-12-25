---
type: Architecture
title: Compositor menu core design
description: "How the MiSTerStation menu core composes Main's framebuffer, a video and two pictures into the HDMI picture after the Template's scaler: the change to the Template's sys, the clocks, the pixel and memory sides, line fetching, the DDR ports and their arbitration, the memory clears, the bandwidth budget, the design rules and the alternatives rejected, the known limits, and how the core is verified and built."
tags: [architecture, compositor, mister, fpga, sys_top, ascal, bandwidth, de10-nano, layer2]
status: draft
sources:
  - { id: menu, resource: "https://github.com/MiSTer-devel/Menu_MiSTer/tree/fa83dc15b9545b58021f62738f0d69bba71ab187", title: "Menu_MiSTer at fa83dc1 (menu.sv, rtl/console_out.sv, sys/)" }
  - { id: template, resource: "https://github.com/MiSTer-devel/Template_MiSTer/tree/e901a9fa6548f4eb024619357b89d48be94fd9f8", title: "Template_MiSTer at e901a9f (sys/sys_top.v, sys/ascal.vhd, sys/sysmem.sv)" }
  - { id: main, resource: "https://github.com/MiSTer-devel/Main_MiSTer/tree/7912f7693a2328ef5b53ac83be74d5c99b932a47", title: "Main_MiSTer at 7912f76 (video.cpp video_fb_enable, fb_cmd; scaler.cpp screenshots)" }
  - { id: kernel-fb, resource: "https://github.com/MiSTer-devel/Linux-Kernel_MiSTer/blob/MiSTer-v6.18/drivers/video/fbdev/MiSTer_fb.c", title: "MiSTer_fb kernel framebuffer driver" }
  - { id: abi, resource: compositor-abi.md, title: "Compositor descriptor ABI" }
  - { id: raster, resource: rasterizer.md, title: "The rasterizer" }
  - { id: study, resource: "https://github.com/trois-six/misterstation/blob/main/docs/research/mister-fpga-acceleration.md", title: "MiSTerStation FPGA acceleration study" }
  - { id: clearing, resource: "https://github.com/trois-six/misterstation/blob/main/docs/research/mister-core-memory-clearing.md", title: "MiSTerStation: clearing the cores' memory under MiSTerStation" }
  - { id: terminator, resource: ../sys/f2sdram_safe_terminator.sv, title: "The framework's f2sdram_safe_terminator (bursts completed on the port during a reset)" }
---

# Compositor menu core design

MiSTerStation is a game frontend that runs on the DE10-Nano's two ARM
cores, with no GPU. Drawing full-screen pictures, converting and scaling
videos and copying whole frames takes most of that CPU's time[^study].
This core, a fork of the MiSTer's menu core, does that work in the FPGA:
it reads **layers** from the DDR3 while the screen is scanned out, blends
them into the HDMI picture, and also **draws** textured quads into the
UI's page ([the rasterizer](rasterizer.md)[^raster]).

MiSTerStation drives the layers with a small table in DDR, the
[descriptor ABI](compositor-abi.md)[^abi]. From bottom to top:

| Layer | Source | Scaling |
|---|---|---|
| base | the table's background colour; without a table and without Main's framebuffer, the menu's noise from the scaler | - |
| background | an RGB picture | nearest or bilinear |
| layer 2 | a second RGB picture, the background's twin (cross-fades, slides) | nearest or bilinear |
| video | planar YUV 4:2:0, what a decoder produces | bilinear |
| UI | Main's Linux framebuffer, or any RGB page, with per-pixel alpha | nearest |

The table can put the video above the UI. Each layer has an opacity.

Some words used throughout: **Main** is `Main_MiSTer`, the Linux program
that loads cores and owns the OSD; the **Template** is the framework every
MiSTer core shares (`sys/`); **`ascal`** is its scaler, which turns a
core's video into the HDMI mode; a **beat** is one 64-bit word on a DDR
port; an **underrun** is an output line shown before a layer's data for it
arrived.

# 1. Place in the MiSTer

## The base

The fork starts from Menu_MiSTer `fa83dc1`, the sources of the official
`menu_20261010.rbf`, and keeps its copy of `sys/`[^menu]. Template_MiSTer's
`sys` at `e901a9f` differs from it in `hps_io.sv`, `sys_top.v` (registered
analog audio outputs), `yc_out.sv`, `mcp23009.sv` and `sys_analog.tcl`;
`ascal.vhd`, `sysmem.sv` and the framebuffer logic are
identical[^template].

## What Main sees

Nothing changes for Main: the configuration string is still `MENU;...`, so
`/tmp/CORENAME` reads `MENU`, F9, F12 and the OSD work, and
`video_fb_enable` programs the framebuffer and releases the input as with
the official menu[^main]. The OSD is drawn after the compositor, over the
composed picture. The kernel's framebuffer driver[^kernel-fb] keeps its
vertical sync interrupt, which `sys_top` drives from the HDMI output.
Without a table the core shows what the official menu shows.

MiSTerStation keeps the core in its own file and loads it with `load_core`
when it finds the official menu running: `update_all` keeps updating the
official `menu.rbf`, which stays the fallback, at the price of one more
core load (0.6 s) after a game.

## The `sys` change (`MISTER_COMPOSITOR`)

About 130 lines of `sys_top.v` and `emu_ports.vh`, all behind a macro set
in `menu.qsf`; without it `sys` is the Template's.

1. **The scaler keeps scaling the core's video.** The Template switches
   `ascal` to Main's framebuffer when Main enables it (`LFB_EN`). Here it
   never does: `ascal` scales the menu's 640-column noise, which costs
   little bandwidth. Main's registers and state are untouched.
2. **The core composes into the scaler's output.** `emu` gets `ascal`'s
   output (`HDMI_I_*`, in the HDMI pixel clock) and returns the composed
   picture (`HDMI_O_*`), which goes on to the shadow mask and the OSD.
3. `emu` also gets `LFB_EN` and Main's window (`LFB_HMIN..VMAX`).
4. Command `0x40` (Main's `get_video_info`) reports Main's framebuffer
   while `LFB_EN` is set, as the official menu does.
5. **The second DDR port goes to the core.** The Template gives the
   f2sdram port `ram2` to ALSA's ring buffer and to `ascal`'s 8 bpp
   palette, at the audio clock. `ascal` never shows a framebuffer here, so
   the palette is never read: the port runs at the core's memory clock and
   goes to `emu` (`DDRAM2_*`, reads only), with ALSA's read requests
   (`ALSA_*`), which the core serves first.

# 2. Clocks

| Clock | Frequency | Runs |
|---|---|---|
| `clk_sys` | 100 MHz | `hps_io`, the SDRAM size probe and clear, LEDs |
| `CLK_VIDEO` | 100 MHz | the menu's noise generator |
| `clk_mem` | 133.33 MHz | the memory side: both DDR ports, the line fetchers, the DDR3 clear, the rasterizer |
| HDMI clock | the HDMI mode's (148.5 MHz at 1080p60) | the pixel side: the layers' pixel paths and the blends |

`clk_mem` is a third output of the menu's PLL. The composition is in HDMI
pixels, at any mode up to the line memories' limits. What crosses between
the memory and pixel sides goes through dual-clock RAMs (the lines) or as
a bundle held stable behind a toggle (each line's state).

# 3. Modules (`rtl/mst/`)

| Module | Role |
|---|---|
| `mst_compositor` | both sides: timing extraction, the table and the status, the configuration, the UI's and the video's line fetcher, the blends, the checksum |
| `mst_rgb_layer` | the UI's pixel path: 4 line slots of 1,024 x 64 bits, nearest sampling, pixel decoding, the 8 bpp palette (7 clocks) |
| `mst_bg_layer` | a picture layer's pixel path (background, layer 2): 4 line slots in even and odd word banks, two copies (top and bottom line), so that four neighbours are read in a clock (15 clocks with the sampler) |
| `mst_sampler` | four texels decoded and interpolated on every channel; without fractions, the nearest pixel |
| `mst_yuv_layer`, `mst_bilin_plane` | the video's pixel path: three planes sampled bilinearly, the colour matrix (15 clocks) |
| `mst_blend` | source over destination with an opacity, straight or premultiplied (5 clocks) |
| `mst_bg_fetch` | a picture layer's line fetcher, on the second port |
| `mst_l2_arb` | the background's and layer 2's fetchers as one master: the background first, one pace for both |
| `mst_ram2_arb` | the second port shared by ALSA (first) and the picture layers |
| `mst_ddr_arb` | the first port shared by the compositor and the DDR3 clear, which only takes its idle time |
| `mst_rast_arb` | on each port, the masters above and the rasterizer, which takes what they leave |
| `mst_port_reg` | a register stage in front of each f2sdram port |
| `mst_ddr_clear`, `mst_sdram_clear` | the memory clears at the core's load; the official menu's SDRAM size probe |
| `mst_raster`, `mst_rast_*` | [the rasterizer](rasterizer.md) |
| `mst_div`, `mst_ram` | a sequential divider (the default placement); an inferred dual-clock RAM |

# 4. The pixel side

* The side counts the pixel index from `ascal`'s `DE` and the line index
  from its falling edges, resets them at the vertical sync, and measures
  the active size.
* It reports two events to the memory side: the end of each active line,
  and the vertical sync.
* Before each line starts it takes the line's **bundle** from the memory
  side: which layers draw it, whether each one's data has landed, their
  slots and offsets, the vertical fractions. A layer whose data is late is
  left out of that line; the others are drawn. A bundle for another line
  leaves the line without layers.
* The picture layers and the video come out at stage 15 (the UI, at stage
  7, is delayed), then four blends of 5 clocks: the background over the
  base, layer 2, then the video and the UI in the table's order. The
  picture comes out at stage 36, its syncs delayed alike.
* A CRC-32 of each composed frame goes to the status block: neither
  `ascal`'s buffer nor Main's screenshots hold the composed picture, so
  this is how a tool checks it against the model.

# 5. The memory side

Once per frame, in the vertical blank (at 1080p, 600 us separate the
vertical sync from the first active line):

1. At the vertical sync the fetchers stop and their bursts in flight land.
2. The core reads the table in one burst, layer 2's descriptor when the
   table asks for it, then `seq` again once those have landed: issued
   earlier, the memory controller could execute the second read first.
3. It takes Main's framebuffer registers (sampled twice about a
   microsecond apart, kept only when equal), validates the table and
   parses it. Without a valid table it builds the default: Main's
   framebuffer, opaque, in Main's window. After a torn read it keeps the
   previous configuration.
4. It checks that every layer lies in the regions the ABI allows.
5. It writes the status block, the events before their count. The checksum
   word waits for the checksum of the frame that just ended, which at SD
   pixel clocks arrives after the other words are ready.
6. It reads the palette of an 8 bpp framebuffer, 4 KiB below it, and
   starts fetching lines. The bundle of line 0 is sent once line 0 is
   ready.

Then, at each line's end, it advances the layers' vertical positions and
sends the next line's bundle. A line whose data is missing counts as an
underrun; consecutive ones make an underrun event in the status block.

## Line fetching

* Each layer has **four line slots** (UI; luma; both chroma planes
  together; background; layer 2), found by the source line they hold. Each
  source line is fetched once, even when several output lines show it.
* A missing line goes into a slot that no output line from the displayed
  one onwards needs any more. The displayed line holds at most two slots
  (a bilinear line needs its top and bottom source lines), so the next
  line always finds room: **any vertical scale works**. Choosing a slot as
  `line % 4` would not do: a shrink beyond 2x then overwrites lines still
  needed.
* The fetchers run up to 3 output lines ahead of the display when lines
  share their source lines, one line ahead when each needs new ones (a
  shrink of 2x or more).
* A fetcher behind the display skips the lines already shown, and gives
  the frame up at the vertical sync: no table can hold it.
* A bilinear picture at 1:1 costs no more bandwidth than a nearest one:
  the bottom line of an output line is the next one's top line.

# 6. The DDR ports

The HPS gives the FPGA three ports into the one DDR3 (32 bits at 400 MHz,
3.2 GB/s peak), which the CPU shares:

| Port | Master |
|---|---|
| 0 (`vbuf`) | `ascal` |
| 1 (`ram1`), 64 bits at 133.33 MHz | the table, the status, the UI, the video; the DDR3 clear; the rasterizer's page and textures |
| 2 (`ram2`), 64 bits at 133.33 MHz | ALSA; the background, layer 2; the rasterizer's textures |

One port peaks at 1.07 GB/s, and a compositor that takes all of it starves
the others. Two rules bound every line fetcher, whatever the table asks:

* **the cap**: 1.25 clocks per beat after each burst, so at most
  **853 MB/s** a port, 12.6 KB in a 1080p line;
* **at most 3 bursts of 64 beats in flight** for each fetcher.

A 1:1 1080p UI (7.7 KB a line) and a full-width XRGB8888 background (7.7
KB) do not fit on one port: that is why the picture layers have the second
one.

## Arbitration

On **`ram1`**: the compositor; the DDR3 clear in the compositor's idle
time (`mst_ddr_arb`: only when the compositor presents no command and
waits for no data); then the rasterizer with what both leave.

On **`ram2`**: ALSA; the background; layer 2; then the rasterizer.

* **ALSA first** (`mst_ram2_arb`). Its request, a toggle and an address in
  the audio clock, goes on the port as soon as the picture layers present
  no command, or theirs is accepted. Its data comes after the bursts
  already accepted: in the bench at most 1.22 us after the request, 3.58
  us under stress, against 20.8 us between two samples. A read whose data
  never comes (a reset of the port) is forgotten after 30 us.
* **One pace for two fetchers** (`mst_l2_arb`). Layer 2's command goes on
  the port only when the background presents nothing and the pacer is 0;
  after layer 2's burst the background waits as long. Together they stay
  under the cap.
* **The rasterizer's hold and rate cap** (`mst_rast_arb`): it gets no new
  command on a port whose scanout is less than 2 lines ahead of the
  display ([the rasterizer](rasterizer.md), section 4).

A command presented to a port is never withdrawn and a write burst is
never split. Read data comes back in order, so each arbiter keeps a FIFO
of the accepted bursts and hands every beat to its master.

**Port priorities.** The memory controller arbitrates its ports by
priority and weight registers that the boot loader sets, not the FPGA. On
the MiSTer they read 0 (`0xFFC250AC`), `0x21084210` and `0x01E10441`
(`0xFFC250B0`, `0xFFC250B4`), 0 and 0 (`0xFFC250B8`, `0xFFC250BC`). The
core does not rely on them: it bounds its own bursts instead.

# 7. The memory clears

Cores may expect clean memory, so the official menu fills with zeros the
SDRAM add-on's first 32 MiB and the DDR3 from `0x24000000` to
`0x3FFFFFFF`. It does so one write every 32 clocks, only while Main does
not show the framebuffer; MiSTerStation shows it all the time, so the DDR3
would never be cleared[^clearing]. This core clears the same ranges
**once, at full speed, when it is loaded**, whatever Main shows. Nothing
waits for it, a game's launch neither; the status block tells when each is
done, and MiSTerStation writes in the cores' DDR3 only after that.

* **DDR3** (`mst_ddr_clear`): write bursts of 32 beats, one every 40
  clocks at most (the 853 MB/s cap), in the compositor's idle time. 73.4 M
  clocks, **0.55 s** with a free port. A command of the compositor waits
  for one burst at most. The clear starts when the core's reset is
  released; a reset before it is done lets the burst under way finish and
  starts it over. Bursts are never cut, because the framework completes
  them on the port during a reset[^terminator].
* **SDRAM** (`mst_sdram_clear`): the official size probe, unchanged
  (`status_menumask`), then 32 MiB, each word written once: 170.3 M
  clocks, **1.70 s**. It runs after each reset of the core, as the probe
  does.

# 8. Bandwidth

What the compositor reads (measured in the bench), at 1080p60:

| Layers | `ram1` | `ram2` |
|---|---|---|
| no table, Main's 640x360 console magnified 3x | 55 MB/s | 0 |
| 960x540 UI magnified 2x + 640x360 video window | 145 MB/s | 0 |
| 1920x1080 UI | 498 MB/s | 0 |
| 1920x1080 UI + full-screen 720p video | 581 MB/s | 0 |
| 1920x1080 UI + 1080p XRGB8888 bilinear background | 498 MB/s | 499 MB/s |
| the same + full-screen 720p video | 581 MB/s | 499 MB/s |
| 1920x1080 UI + two 1280x720 XRGB8888 pictures cross-fading | 498 MB/s | 443 MB/s |
| each port's cap | 853 MB/s | 853 MB/s |

For comparison, the official menu reads 530 MB/s to show a 1920x1080
framebuffer and 132 MB/s for a 960x540 one.

* Two 1080p pictures at 1:1 (15.4 KB a line) do not fit on `ram2`.
  RGB565 halves a picture's bandwidth.
* The real ceiling is the DDR3 itself, about 1.3 GB/s for the FPGA with
  the CPU running (an estimate), and the CPU pays: every 100 MB/s the FPGA
  reads slows the software renderer by about 3.7 %.
* **The CPU's own writes** into the layers' buffers go through `/dev/mem`,
  uncached: 98 MB/s (NEON) or 94 MB/s (`memcpy`), reads 159 MB/s, against
  506 and 759 MB/s in cached memory and 760 MB/s into the framebuffer's
  write-combined mapping. That is enough for videos up to 640x360, not for
  whole RGB frames.

# 9. Design rules

* **Compose after the scaler, never before.** Composing into the core's
  own 1080p video and letting `ascal` show it was tried: `ascal` packs its
  input into a double buffer of two 2 KB bursts, which a 1920-pixel line
  at 133 MHz fills every 5.1 us. When a DDR write took longer, the next
  burst overwrote it: moving lines on the screen, and audio stuttering
  from the 746 MB/s `ascal` then needed. Its input cannot take a 1080p60
  stream.
* **Power-up values go in the module's body.** The project allows
  "power-up don't care", and Quartus 17 ignores the initial value of an
  `output reg x = 0` port declaration. A `done` flag declared that way
  powers up at 1, never changes, and synthesis removes the whole clear
  behind it. No simulation shows it, since Verilator applies every initial
  value: `tools/check-kept.sh` reads the synthesis report and fails the
  build when a register that must stay is gone.
* **Late data blanks one layer of one line**, never the line: each layer
  has its own readiness.
* **Count from the request.** The fetchers count a burst when they request
  it, not when the port accepts it (a request is never withdrawn): the
  port's `busy` stays out of the counters' paths, which would miss
  `clk_mem`.
* **Everything read from a table is bounded** (regions, sizes, pace), and
  the vertical sync ends every fetch: a corrupt table can spoil the
  picture, not hang the core nor read elsewhere.
* **No RAM-based shift registers before a blend** (Quartus infers them
  from delay lines): their output is too slow at the HDMI clock. The
  delay lines carry `AUTO_SHIFT_REGISTER_RECOGNITION OFF`.

## Alternatives rejected

* **A sprite layer**: up to 64 scaled sprites a frame, 8 a line, drawn at
  scanout from a cache of source rows. It worked, but the rasterizer draws
  the same elements, with exact overlap and rotation and without a limit
  per line; removing the layer freed 90 RAM blocks and 14 DSP blocks. The
  table's words `0x018` and `0x01C` and state bits 13 and 14 were its and
  are reserved.
* **A second YUV layer** instead of layer 2: 15 DSP blocks, and a
  cross-fade wants two pictures of the same kind whose addresses can be
  swapped.
* **More bursts in flight** to cover longer latencies: 3 cover 300 clocks
  (2.3 us) at the heaviest `ram1` load, the real latencies are in the tens
  of clocks, and each one more makes the other masters wait.

# 10. Known limits

* **No analog 15 kHz output**: the official menu's console for a CRT
  (`fb_terminal=2`) is not kept. Without `vga_scaler=1` the VGA output
  shows the menu's noise.
* Video is shrunk by bilinear sampling only: beyond 2x it skips source
  lines and columns (aliasing).
* 24 bpp framebuffers are not shown; 8, 16 and 32 bpp ones are.
* A crashed MiSTerStation leaves its table enabled. `lfb_guard` limits the
  damage; MiSTerStation clears `ENABLE` when it exits.
* HDMI modes whose vertical blank is shorter than about 50 us after the
  vertical sync (none of MiSTer's standard modes) would show line 0
  without layers.
* **Timing is met up to 148.5 MHz.** At Main's modes 12 (1920x1440,
  185.2 MHz) and 13 (2048x1536, 209.3 MHz) the slow 100 C corner is not
  met, by the Template's own `ascal` as well as by the compositor
  (section 12). The official menu, with the same `ascal` at the same
  clocks, is in the same situation.

# 11. Verification

The C model (`model/`) defines every pixel; the RTL must match it bit for
bit. The recipes are in [ci.md](ci.md).

* **The model's tests** (`just model`): the identities the design relies
  on, the checksum, the regions rule, layer 2 against the background, the
  reserved words, the clear's constants.
* **The compositor's bench** (`just sim`, Verilator): `mst_compositor` with
  the DDR3 clear and the arbiters wired as in `menu.sv` (without the
  rasterizer), a DDR model per port with random waits, latencies and gaps,
  and ALSA's reads. Every pixel of a frame is compared with the model,
  with the status block and the checksum. The scenarios cover the default
  picture, every layer, format and order, shrinks to 8x, bilinear
  pictures at sub-pixel positions, cross-fades, torn and corrupt tables,
  garbage in the reserved words, late lines under port stalls, 1080p, 720p
  and 640x480, and the DDR3 clear running under the heaviest ones. No
  underrun is allowed but in the stall scenarios, and no read outside the
  regions.
* **Under stress**: `just sim-stress` (`MST_BUSY=40 MST_GAP=20
  MST_LAT=200`) must pass too. The 1:1 1080p UI with a 720p video holds up
  to 50 % wait states, 25 % gaps and 300 clocks of latency; at 400 clocks
  lines go missing.
* **The arbiter, the clears** (`just arb`, `just clear`): random masters
  and bursts; the whole DDR3 range written once with zeros, with resets at
  random times; the SDRAM's probe and clear on the official controller
  against models of the 32, 64 and 128 MB modules.
* **`ascal`'s load** (`make -C sim ascal`, GHDL): the bytes the Template's
  scaler reads for a framebuffer.
* **The rasterizer's bench** (`just raster`): [the
  rasterizer](rasterizer.md), section 8.
* **On the board**: `mstctl setup`, `mstctl page` and `mstctl verify` draw
  test layers and compare the core's checksum with the model's;
  `mstctl status` prints the underruns and their events; `devmem_bw`
  measures and loads the DDR. They match with no underrun, under
  `devmem_bw` and a full-screen video too, and a tone played through ALSA
  shows no drop.

# 12. Build

Quartus Prime Lite 17.0.2, `tools/build.sh` (about 8 minutes, the fitter
seed in `menu.qsf`). The script writes `output_files/menu.rbf`, the timing
summary with the bitstream's MD5 (`output_files/menu.timing.txt`) and the
HDMI clock's analysis at Main's mode clocks (`tools/sta-hdmi.tcl`), then
runs `tools/check-kept.sh`.

Resources (seed 2):

| | Whole core | Compositor | Rasterizer |
|---|---|---|---|
| ALMs | 19,120 of 41,910 (46 %) | 8,734 | 6,602 |
| M10K blocks | 492 of 553 (89 %) | 180 | 254 |
| DSP blocks | 93 of 112 (83 %) | 59 | 1 |

The rest is the Template's (`ascal` first) and the arbiters. The RAM
blocks are the scarce resource: half of the rasterizer's are its two band
buffers.

Every clock is met in the slow 100 C corner:

| Clock | Worst setup slack |
|---|---|
| `clk_mem`, 133.33 MHz | +0.254 ns |
| `CLK_VIDEO`, 100 MHz | +0.257 ns |
| HDMI, 148.5 MHz | +0.421 ns (the compositor's own paths +0.759 ns) |
| `clk_sys`, 100 MHz | +1.375 ns |
| worst hold | +0.216 ns |
| HDMI at 185.2 / 209.3 MHz (not met) | -0.912 / -1.534 ns (the compositor's -0.576 / -1.198 ns) |

`clk_mem` is the tight clock, and the fitter's placement moves it by
several tenths of a nanosecond from a seed to the next: of seeds 1 to 4,
two meet it and two miss it, by 0.29 and 0.55 ns, on unrelated paths.
After a change that misses by little, try other seeds before touching the
design.

[^menu]: Menu_MiSTer at fa83dc1
[^template]: Template_MiSTer at e901a9f
[^main]: Main_MiSTer at 7912f76
[^kernel-fb]: MiSTer_fb kernel framebuffer driver
[^abi]: Compositor descriptor ABI
[^raster]: The rasterizer
[^study]: MiSTerStation FPGA acceleration study
[^clearing]: MiSTerStation: clearing the cores' memory under MiSTerStation
[^terminator]: The framework's f2sdram_safe_terminator
