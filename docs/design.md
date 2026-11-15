---
type: Architecture
title: Compositor menu core design
description: "How the MiSTerStation menu core composes Main's framebuffer, a YUV video and a background into the HDMI picture after the Template's scaler, the change to the Template's sys, clocks, DDR bandwidth and memory budgets, how it is verified, what the first design taught on the board, the second design's board test, and the answers to the FPGA study's open questions."
tags: [architecture, compositor, mister, fpga, sys_top, ascal, bandwidth, de10-nano]
status: draft
generated: { by: claude-code/claude-opus-5-5, at: 2026-11-15T13:30:00Z }
sources:
  - { id: menu, resource: "https://github.com/MiSTer-devel/Menu_MiSTer/tree/fa83dc15b9545b58021f62738f0d69bba71ab187", title: "Menu_MiSTer at fa83dc1 (menu.sv, rtl/console_out.sv, sys/)" }
  - { id: template, resource: "https://github.com/MiSTer-devel/Template_MiSTer/tree/e901a9fa6548f4eb024619357b89d48be94fd9f8", title: "Template_MiSTer at e901a9f (sys/sys_top.v, sys/ascal.vhd, sys/sysmem.sv)" }
  - { id: main, resource: "https://github.com/MiSTer-devel/Main_MiSTer/tree/7912f7693a2328ef5b53ac83be74d5c99b932a47", title: "Main_MiSTer at 7912f76 (video.cpp video_fb_enable, fb_cmd; scaler.cpp screenshots)" }
  - { id: kernel-fb, resource: "https://github.com/MiSTer-devel/Linux-Kernel_MiSTer/blob/MiSTer-v6.18/drivers/video/fbdev/MiSTer_fb.c", title: "MiSTer_fb kernel framebuffer driver" }
  - { id: abi, resource: compositor-abi.md, title: "Compositor descriptor ABI" }
  - { id: study, resource: "https://github.com/trois-six/misterstation/blob/main/docs/research/mister-fpga-acceleration.md", title: "MiSTerStation FPGA acceleration study" }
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

84 changed lines (75 added, 9 removed) in `sys_top.v` and `emu_ports.vh`, all behind the macro; without
it `sys` is the Template's.

# 4. Architecture

## Clocks

| Clock | Frequency | Runs |
|---|---|---|
| `clk_sys` | 100 MHz | `hps_io`, SDRAM clearing, LEDs (as the official menu) |
| `CLK_VIDEO` | 100 MHz | the menu's noise generator (as the official menu) |
| `clk_mem` | 133.33 MHz | the compositor's memory side and the DDRAM port, the DDR clearing |
| HDMI clock | the HDMI mode's (148.5 MHz at 1080p) | the compositor's pixel side |

`clk_mem` is a third output of the menu's PLL (800 MHz VCO). The pixel
side runs on whatever the HDMI mode is: the composition is in HDMI pixels,
at any mode up to the line memories' limits.

## Modules (`rtl/mst/`)

| Module | Role |
|---|---|
| `mst_compositor` | both sides: timing extraction, events and line-state exchange, descriptor read and status write, configuration, fetcher and DDR read master, blending chain, frame checksum |
| `mst_rgb_layer` | UI and background pixel path: 4 source-line slots of 1024 x 64 bits, nearest sampling, pixel decoding (latency 6) |
| `mst_yuv_layer` | video pixel path: luma and chroma DDAs, three `mst_bilin_plane`, colour matrix (latency 15) |
| `mst_bilin_plane` | one 8-bit plane: 4 source-line slots in even / odd word banks, two copies (top / bottom line), bilinear interpolation |
| `mst_blend` | source over destination with opacity, straight or premultiplied (latency 5) |
| `mst_div` | sequential divider for the default UI placement |
| `mst_ddr_arb` | the compositor and the menu's DDR clearing on the one DDRAM port |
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
  which layers draw it, their slots and offsets, the vertical fractions.
  A bundle for another line (late) leaves the line without layers.
* Layers, blending: background over the base, then the lower and upper
  of video / UI. The base is `ascal`'s pixel when Main's framebuffer is
  off and no table is in use (the menu's noise, as on the official menu),
  else the table's colour (black by default). Output at stage 31; the
  syncs are delayed alike.
* A checksum of each composed frame (zlib's CRC-32 of the active pixels
  as R, G, B bytes, 24 bits per pixel clock) goes to the status block:
  neither `ascal`'s buffer nor Main's screenshots hold the composed
  picture any more.

## Memory side (`clk_mem`)

1. On the vertical sync event (the previous frame is displayed), the
   fetcher drains, reads the 256-byte table (one 32-beat burst) and its
   `seq` word again (one beat).
2. It snapshots Main's framebuffer registers (sampled twice about a
   microsecond apart, kept only when equal) and the "framebuffer shown"
   status bit, validates the table (magic, version, sequence lock,
   `ENABLE`, framebuffer shown, guard) and parses it, or builds the
   default configuration (Main's framebuffer, opaque, Main's window; the
   scaler's picture when the framebuffer is off), or keeps the previous
   one (torn read).
3. Default placement: two divisions (`step = (src << 16) / dst`).
4. It resets the vertical DDAs and slots, writes the status block (five
   single-beat writes) and starts fetching; the bundle of line 0 is sent
   once line 0 is ready (or after 490 us). All this happens in the
   vertical blank: at 1080p 41 lines (600 us) separate the vertical sync
   from the first active line.
5. On each line event it advances the display's vertical DDAs and sends
   the next line's bundle (readiness counted as an underrun if missing).

## Line fetching

* Every layer keeps source line n in slot n % 4 and fetches it once, even
  when several output lines show it (upscaling): UI, background, luma,
  chroma (U and V together). A line already in its slot is not fetched
  again; a new one waits until its slot is free (no more than 3 lines
  above the lowest line the display uses).
* Up to 3 output lines ahead of the display.
* One 64-bit Avalon read master, bursts of up to 64 beats, **at most 3
  bursts in flight** (`INFLIGHT`): the port is never flooded, whatever
  the other masters do; each burst's destination is queued in an 8-entry
  FIFO, the data lands in order, per-slot counters tell when a line has
  landed.

## DDR clearing

The official menu clears `0x24000000` - `0x3FFFFFFF` (one single-beat
write every 32 clocks) while Main does not show the framebuffer, for cores
that need clean memory. It is kept on `clk_mem` behind `mst_ddr_arb`: the
compositor has priority, the clearing gets the port for one write when
the compositor presents no command.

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
| First design, 1080p UI + 720p video (for reference) | 581 | 746 | 1,327 |

So the composed 1080p UI costs about what showing the same framebuffer
costs today (+80 MB/s with a full-screen 720p video), and MiSTerStation's
current 960x540 UI with a video window costs about what the official menu
costs for the framebuffer alone. A 960x540 ARGB background x2 adds
124 MB/s; RGB565 halves it.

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
2 copies x 2 banks x 4 x 64 x 64 each.

# 6. Verification and build

* **Reference model** (`model/`): C, integer only; `make -C model test`
  checks the identities the design relies on, and that the frame checksum
  is zlib's CRC-32 and does not cancel on repeated lines or columns
  (where 1.0's rotate-xor gave 0). Passes.
* **Verilator testbench** (`make -C sim`): the compositor with its two
  clocks (133.33 MHz memory, 148.5 or 74.25 MHz pixel clock) fed CEA
  1080p / 720p timings and a synthetic "scaler picture", a DDR model with
  random wait states, latency and gaps; every output pixel of a frame is
  compared with the model, plus the status block and the frame checksum
  (bit-exact with the model's, never 0).
  Ten scenarios: default (Main's 640x360 console x3), Main's
  framebuffer off (the scaler's picture as base), all layers (UI straight
  alpha 200, I420 160x120 to 400x300 BT.601 centre-sited, RGB565
  background x4, colour), video above a premultiplied UI with odd strides
  and bases, 1.5x video downscale, ARGB1555 background with R/B swap and
  negative offsets, a torn table, a guard mismatch, a switch to 720p with
  an RGB565 framebuffer and a 2x video, 1080p ARGB 1:1 with a 720p video
  full screen (no underrun allowed), a 960x540 UI x2 with a 640x360
  video, and the same UI alone (every line and column twice: 1.0's
  checksum was 0 there). **All pass with 0 mismatching pixels.**
* **DDR stress** (`MST_BUSY`, `MST_GAP`, `MST_LAT`), the 1:1 1080p UI +
  720p video case: no underrun up to 50 % wait states, 25 % read gaps and
  300 clocks (2.3 us) of latency; with 400 clocks the 3-burst limit no
  longer covers the latency and lines go missing (counted). Real f2sdram
  latencies are in the tens of clocks; the limit is a deliberate
  trade-off for the other masters.
* **Arbiter** (`make -C sim arb`, Icarus Verilog): passes.
* **`ascal`'s load** (`sim/tb_ascal_load.vhd`, GHDL 6): `ascal` in
  framebuffer mode, nearest, 1080p60 timing, Avalon slave counting the
  bytes read: 8,192 bytes per output line for a 1920x1080 framebuffer
  (7,680 rounded to 2 KB bursts: 530 MB/s), 2,048 per output line for
  960x540 (each source line once for two output lines: 132 MB/s). A
  simulation-only copy wraps two expressions that GHDL's range checks
  reject at reset.
* Lint: `make -C sim lint` is clean.

## Build results

Quartus Prime Lite 17.0.2, `quartus_sh --flow compile menu`, fitter seed 1
(`menu.qsf`), about 8 minutes, `output_files/menu.rbf`:

| | Whole core | Compositor |
|---|---|---|
| ALMs | 10,362 / 41,910 (25 %) | about 3,200 |
| M10K blocks | 170 / 553 (31 %) | 112 |
| DSP blocks | 61 / 112 (54 %) | 28 |
| Registers | 17,448 | |

Timing, slow 1100 mV 100 C model, all clocks met (build of the CRC-32
checksum, ABI 1.1, 2026-11-15): worst setup slack +0.357 ns on the HDMI
clock (148.5 MHz; +0.185 ns before the CRC-32), +0.361 ns on `clk_mem`
(133.33 MHz; +0.442 ns before), +1.466 ns on the 100 MHz `ascal` clock,
+3.755 ns on the HPS clock; worst hold +0.237 ns, recovery +4.382 ns,
removal +0.916 ns. The 24-bit-per-clock CRC-32 is a few XOR levels
between two registers and costs no measurable area; the slack moves
with the placement, not with it. The path that decides between seeds is `ascal`'s polyphase
output (framework code at the 1080p HDMI clock): seed 2 missed it by
0.32 ns, seed 1 meets it. The compositor's own paths meet with margin
after pipelining (blend in five stages, registered job selection and
line events, the blend's delays kept out of RAM-based shift registers).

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
* Video downscaling: bilinear only (no prefilter); beyond 2x vertically
  the fetcher's lookahead shrinks.
* A crashed MiSTerStation leaves its table enabled: `LFB_GUARD` limits
  the damage, and MiSTerStation must clear `ENABLE` when it exits.
* 8 bpp and 24 bpp framebuffers are not composed (the UI layer is off).
* HDMI modes whose vertical blank is shorter than about 50 us between
  the vertical sync and the first line (none of MiSTer's standard modes)
  would see line 0 without layers.

# 10. Board test plan

Tools: `make -C tools` (`mstctl`, `devmem_bw`), static ARMv7.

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

[^menu]: Menu_MiSTer
[^template]: Template_MiSTer
[^main]: Main_MiSTer
[^kernel-fb]: MiSTer_fb kernel framebuffer driver
[^abi]: Compositor descriptor ABI
[^study]: MiSTerStation FPGA acceleration study
