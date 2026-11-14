---
type: Architecture
title: Compositor menu core design
description: "How the MiSTerStation menu core composes Main's framebuffer, a YUV video and a background into its own 1080p video, the one change to the Template's sys, the clocks, DDR bandwidth and memory budgets, how it is verified, and the answers to the FPGA study's open questions."
tags: [architecture, compositor, mister, fpga, sys_top, ascal, bandwidth, de10-nano]
status: draft
generated: { by: claude-code/claude-opus-5-5, at: 2026-11-14T14:00:00Z }
sources:
  - { id: menu, resource: "https://github.com/MiSTer-devel/Menu_MiSTer/tree/fa83dc15b9545b58021f62738f0d69bba71ab187", title: "Menu_MiSTer at fa83dc1 (menu.sv, rtl/console_out.sv, sys/)" }
  - { id: template, resource: "https://github.com/MiSTer-devel/Template_MiSTer/tree/e901a9fa6548f4eb024619357b89d48be94fd9f8", title: "Template_MiSTer at e901a9f (sys/sys_top.v, sys/ascal.vhd, sys/sysmem.sv)" }
  - { id: main, resource: "https://github.com/MiSTer-devel/Main_MiSTer/tree/7912f7693a2328ef5b53ac83be74d5c99b932a47", title: "Main_MiSTer at 7912f76 (video.cpp video_fb_enable, fb_cmd; scaler.cpp screenshots)" }
  - { id: kernel-fb, resource: "https://github.com/MiSTer-devel/Linux-Kernel_MiSTer/blob/MiSTer-v6.18/drivers/video/fbdev/MiSTer_fb.c", title: "MiSTer_fb kernel framebuffer driver" }
  - { id: abi, resource: compositor-abi.md, title: "Compositor descriptor ABI" }
  - { id: study, resource: "https://github.com/trois-six/misterstation/blob/main/docs/research/mister-fpga-acceleration.md", title: "MiSTerStation FPGA acceleration study" }
---

# Compositor menu core design

Step 2 of MiSTerStation's FPGA plan[^study]: a fork of the menu core whose
video is composed from layers read from DDR, so that the CPU no longer
draws full-screen backgrounds, converts and scales video, or (later)
copies whole frames. The table that drives it is in the
[descriptor ABI](compositor-abi.md)[^abi].

# 1. Base

* Menu_MiSTer `fa83dc1` built the official `menu_20261010.rbf`, which is
  the `/media/fat/menu.rbf` on the test board (same MD5); the fork starts
  from it, `sys/` included[^menu].
* Template_MiSTer's latest `sys` (`e901a9f`) differs from the menu's copy
  in `hps_io.sv` (analog RT/LT), `sys_top.v` (registered analog audio
  outputs), `yc_out.sv`, `mcp23009.sv`, `sys_analog.tcl`; `ascal.vhd`,
  `sysmem.sv` and the framebuffer logic are identical[^template]. The fork
  keeps the menu's copy (what the board runs today); none of the
  differences touches the video path.

# 2. What Main sees

Nothing changes for Main: the configuration string is still `MENU;...`,
so `is_menu()` holds, `/tmp/CORENAME` reads `MENU`, F9 / F12 and the OSD
work, and `video_fb_enable` programs the framebuffer (`UIO_SET_FBUF`)
and ungrabs the input exactly as with the official menu[^main]. The core
answers `UIO_SET_FBUF` like any core of the framework (the registers live
in `sys_top`). The OSD is drawn after the scaler, over the composed
picture.

# 3. The `sys` change (`MISTER_COMPOSITOR`)

In the Template, `sys_top` feeds `ascal` with the Linux framebuffer as soon
as Main sets `LFB_EN`: `FB_EN <= LFB_EN | fb_en`, the framebuffer's
format, base, size and stride go to `ascal`'s `o_fb_*` inputs, the output
window becomes `LFB_HMIN..VMAX`, and the filter `LFB_FLT`[^template].
The core reads the framebuffer itself, so `ascal` must keep scaling the
core's video. With `MISTER_COMPOSITOR` defined (in `menu.qsf`):

```verilog
`ifdef MISTER_COMPOSITOR
	wire lfb_scaler = 1'b0;
`else
	wire lfb_scaler = LFB_EN;
`endif
```

and `lfb_scaler` replaces `LFB_EN` in the three places that steer the
scaler (the `FB_EN`/`FB_*` source, the output window, the filter). The
registers Main writes are untouched (so are the `0x40` status read and
`fb_crc`), and `emu` gets `LFB_EN` and Main's window (`LFB_HMIN`,
`LFB_HMAX`, `LFB_VMIN`, `LFB_VMAX`) as new ports, under the same macro in
`emu_ports.vh`. That is the whole diff to `sys` (31 lines). Main's state,
including `input_switch(0)` and therefore MiSTerStation's evdev input, is
the same as with the official menu.

# 4. Architecture

## Clocks and timing

* The menu's PLL gives `clk_sys` 100 MHz (unchanged: `hps_io`, SDRAM
  clearing, LEDs) and `clk_vid` **133.33 MHz** (both from one 800 MHz
  VCO): the compositor, its DDR port (`DDRAM_CLK`) and the core's video
  (`CE_PIXEL` = 1).
* Frame: 2020 x 1100 clocks = **60.006 Hz**; active area = the HDMI size
  (`HDMI_WIDTH` x `HDMI_HEIGHT`, at most 1920x1080; 0 or larger gives
  1920x1080 inside the HDMI frame). `VIDEO_ARX/ARY` = `{1, W}` / `{1, H}`
  ("scaled size"), so `ascal` shows the frame 1:1, centred; Main's
  framebuffer window, which Main computes in HDMI pixels, is then also in
  the core's pixels.
* Timing closure (`rtl/mst/mst.sdc`): the core's two clocks come from one
  VCO, so TimeQuest timed the framework's clk_sys / clk_vid crossings
  (scaler, OSD and analog-output configuration registers, vertical-sync
  synchronizers, `hps_io`'s video measurements) as related-clock paths,
  2.5 - 3.3 ns. Those crossings are built for any core video clock, so
  the two clocks are declared asynchronous (as cores with their own
  video PLL do); our own crossings are synchronized. `ascal`'s input
  burst count, recomputed every clock from sizes that change only between
  frames, gets two clocks. `MISTER_DOWNSCALE_NN` (a Template option)
  keeps `ascal`'s bilinear downscaler, too slow for this clock, out: the
  core never sends `ascal` more pixels than the HDMI mode has.
* Why 133 MHz rather than 150 (first builds): more margin on the
  slowest speed grade, a longer line for the fetcher; 2020 x 1100 is
  about the smallest frame that holds 1920x1080 at 60 Hz with the
  horizontal blank `ascal` needs and a 20-line vertical blank (300 us,
  enough for the table and the first lines). 1920x1200 HDMI modes get a
  1920x1080 frame, centred.
* `ascal` writes the frame to its triple buffer and reads it at the HDMI
  timing, as for any core; Main's `screenshot` command (which reads
  `ascal`'s buffer at `0x20000000`) captures the composed picture.

## Modules (`rtl/mst/`)

| Module | Role |
|---|---|
| `mst_compositor` | timing, descriptor read and status write, configuration, line fetcher and DDR read master, per-line state, blending chain |
| `mst_rgb_layer` | UI and background pixel path: 4 line slots of 1024 x 64 bits, nearest sampling, pixel decoding (latency 6) |
| `mst_yuv_layer` | video pixel path: luma and chroma DDAs, three `mst_bilin_plane`, colour matrix (latency 15) |
| `mst_bilin_plane` | one 8-bit plane: 4 source-line slots in even / odd word banks, two copies (top / bottom line), bilinear interpolation |
| `mst_blend` | source over destination with opacity, straight or premultiplied (latency 5) |
| `mst_div` | sequential divider for the default UI placement |
| `mst_ddr_arb` | the compositor and the menu's DDR clearing on the one DDRAM port |
| `mst_ram` | inferred simple dual-port M10K |

## Per frame

1. After the last active line, the fetcher drains, then reads the
   256-byte table (one 32-beat burst) and its `seq` word again (one beat).
2. It snapshots Main's framebuffer registers (sampled twice about a
   microsecond apart, kept only when equal) and the "framebuffer shown"
   status bit, validates the table (magic, version, sequence lock,
   `ENABLE`, framebuffer shown, guard) and parses it into the active
   configuration, or builds the default one (Main's framebuffer, opaque,
   Main's window; the noise when Main's framebuffer is off), or keeps the
   previous one (torn read).
3. Default placement: two 28-bit divisions (`step = (src << 16) / dst`).
4. It resets the vertical DDAs and slots, writes the 32-byte status block
   (four single-beat writes) and starts fetching lines 0 - 3 of the next
   frame, still inside the vertical blank (20 lines, 300 us).

## Line fetching

* **RGB layers**: output line P goes to slot `P % 4`; for each output line
  inside the layer, its source line (nearest) is read. The fetcher works up
  to three lines ahead of the display.
* **Video**: source line n goes to slot `n % 4` and is read **once**, even
  when several output lines use it (upscaling); a line needed by the next
  output line is fetched only once the slot's previous line is no longer
  used by the display (at most three lines above the lowest line in use).
  Luma and chroma have their own rings; a chroma line is its U and V
  lines.
* One 64-bit Avalon read master, bursts of up to 64 beats, up to 8 bursts
  in flight; each burst's destination (layer, slot, word) is queued in an
  8-entry FIFO, the data lands in order. Per-slot counters of bursts in
  flight tell when a line has landed.
* A line whose data has not landed when the display reaches it is shown
  without layers (base colour) and counted in the status block
  (`underruns`).

## Per pixel (one per clock)

Stage 0 is the timing counter; the RGB layers produce at stage 6, the
video at stage 15; the blending chain (background over base, then the
lower and the upper of video / UI, five stages each) ends at stage 30,
the output register at 31. Every stage is short enough for 133 MHz on
the DE10-Nano's slowest speed grade (`-I7`): one adder or one DSP
product per stage. The noise of the official menu (cosine plus
random, on a 640-column grid, a quarter of the lines) is computed in
`menu.sv` from the stage-0 counters and enters at stage 1.

## DDR clearing

The official menu clears `0x24000000` - `0x3FFFFFFF` (one single-beat
write every 32 clocks) while Main does not show the framebuffer, for cores
that need clean memory. It is kept, moved to `clk_vid`, behind
`mst_ddr_arb`: the compositor has priority, the clearing gets the port for
one write when the compositor presents no command.

# 5. Budgets

## DDR bandwidth (60 Hz)

The core's DDRAM port is 64 bits at 133.33 MHz: **1.07 GB/s** peak. A
1080p line lasts 2020 clocks (15.2 us) = at most 2020 beats.

| Stream | MB/s | Beats per output line |
|---|---|---|
| UI, 1920x1080 ARGB 1:1 | 498 | 960 |
| UI, 960x540 ARGB x2 (fetched per output line) | 249 | 480 |
| UI, 640x360 ARGB x3 | 166 | 320 |
| Video 1280x720 I420, full screen (each source line once) | 83 | 213 average |
| Video 640x360 I420 | 21 | 53 average in the window |
| Background 960x540 ARGB x2 | 249 | 480 |
| Background 480x270 RGB565 x4 | 62 | 120 |
| Descriptor + status | < 0.02 | |

Worst realistic case, a 1:1 1080p ARGB UI over a full-screen 720p video:
581 MB/s, 1173 beats of the 2020 of a line (58 %); adding a
960x540 ARGB background reaches 1653 (82 %), too close for a port shared
with the CPU: the background should be RGB565 and/or smaller (480x270 x4:
64 %).

Scaler side (unchanged mechanism, new size): `ascal` writes the
1920x1080 frame at 24 bpp and reads it back, 373 + 373 MB/s on its own
128-bit port (1.6 GB/s peak). With the official menu showing the 1080p
framebuffer, `ascal` reads 498 MB/s. So the composed 1080p UI costs about
**1.33 GB/s** of DDR in total (compositor 581 + scaler 746) against 498
today; the DE10-Nano's DDR3 is 3.2 GB/s peak, shared with the two A9s. To
measure on the board (step 3): the CPU's copy bandwidth with this core
composing, against the official menu.

## Memory and logic

| | Count |
|---|---|
| UI, background line slots | 2 x 4 x 1024 x 64 bits |
| Luma slots | 2 copies x 2 banks x 4 x 128 x 64 bits |
| Chroma slots (U, V) | 2 x 2 copies x 2 banks x 4 x 64 x 64 bits |
| Descriptor | 32 x 64 bits |
| Multipliers | video: 3 planes x 3 + matrix 9; blending: 3 x (1 + 6); fetch address: 1 |

The build's figures are in section 6.

# 6. Verification and build

* **Reference model** (`model/`): C, integer only, bit-exact by
  construction with the RTL's formulas; `make -C model test` checks the
  identities the design relies on (opaque / transparent / zero-opacity
  blends exact, premultiplied over, bilinear corners and flats, BT.601 /
  BT.709 black and white, nearest x3 and 1:1 mappings, centred 1:1 on
  pixel centres, descriptor pack / unpack). Passes.
* **Verilator testbench** (`sim/tb_compositor.cpp`): the compositor
  against a DDR model with random wait states, latency (10 - 80 clocks)
  and gaps in the read data; eight scenarios, every output pixel of a
  frame compared with the model, plus the status block: default (Main's
  640x360 console x3), noise, all layers (UI straight alpha 200, I420
  160x120 to 400x300 BT.601 centre-sited, RGB565 background x4, colour),
  video above a premultiplied UI with odd strides and bases, 1.5x video
  downscale, ARGB1555 background with R/B swap and negative offsets, a
  torn table, a guard mismatch, 720p with an RGB565 framebuffer in Main's
  window and a 2x video, and 1080p ARGB 1:1 with a 720p video full screen
  (no underrun allowed). `make -C sim`: **all eight pass, 0 mismatching
  pixels** (Verilator 5.048, 47 M clocks, about a minute). A one-LSB
  change in the model's bilinear rounding makes four scenarios fail
  (hundreds of pixels), so the comparison is effective; a misaligned
  pipeline register (found while pipelining for timing) failed every
  scenario with a background layer.
* **DDR stress** (`MST_BUSY`, `MST_GAP`, `MST_LAT`): the 1080p UI + 720p
  video scenario stays at 0 underruns with 60 % wait states, 30 % gaps in
  the read data and up to 400 clocks (3 us) of latency; at 45 % gaps
  (less read bandwidth than the 59 % it needs) it underruns and counts
  them (1956 lines), as designed.
* **Arbiter** (`make -C sim arb`, Icarus Verilog 13): random masters
  against random wait states, 200,000 clocks: no command changed before
  acceptance, all accepted once, in order.
* Lint: `make -C sim lint` (Verilator `-Wall`, width idioms aside) is
  clean.
* **Quartus** 17.0.2: see the build results below.

## Build results

Quartus Prime Lite 17.0.2, `quartus_sh --flow compile menu`, fitter seed 2
(`menu.qsf`), about 8 minutes:

| | Whole core | Compositor |
|---|---|---|
| ALMs | 10,131 / 41,910 (24 %) | 3,004 (video layer 674) |
| M10K blocks | 169 / 553 (31 %) | 106 (790 Kbit; video 33) |
| DSP blocks | 55 / 112 (49 %) | 28 (video 15) |
| Registers | 18,000 | |

Timing, slow 1100 mV 100 C model, all clocks met: worst setup slack
+0.257 ns (seed 2), hold +0.242 ns; clk_vid Fmax 139 MHz for 133.33,
clk_sys 110 MHz for 100. The path that limits a build is `ascal`'s
output side at the 1080p HDMI clock (148.5 MHz, framework code): seed 1
missed it by 0.22 ns, seed 2 meets it.

Timing work on the way (each found by TimeQuest): the blend weights, the
fetcher's job selection, the layers' DDA start and the line address were
split into more pipeline stages; the framework's clk_sys / clk_vid
crossings were timed as related clocks (fixed by the asynchronous clock
groups); `ascal`'s bilinear downscaler and input burst count did not fit
the video clock (`MISTER_DOWNSCALE_NN`, a multicycle).

# 6b. Board test (2026-11-14)

DE10-Nano, HDMI 1080p, MiSTerStation 0.1.0-bef0a8d at 1920x1080,
`tools/mstctl`.

What works:

* `load_core` of the core from a separate path: `CORENAME` = `MENU`,
  Main restarts as for the menu, the status block appears within 0.6 s
  and its frame counter runs at 60 per second; output 1920x1080.
* `MiSTer_fb`'s vsync interrupt keeps firing at 61 per second with this
  core (question of section 7 confirmed).
* With the OSD shown (Main's framebuffer off) the core draws the noise
  (state `0xA0`); MiSTerStation started on it takes the screen as usual
  (F9, `fb_cmd1`, input ungrabbed; state `0x26`, Main's framebuffer
  composed opaque, i.e. the official menu's behaviour).
* The table: written with the sequence lock, applied at the next frame
  (applied seq follows; state `0x07`); layers can be switched and their
  opacities changed live. The composed picture (`ascal`'s stored frame,
  `mst_ref` from DDR) shows the colour bars scaled 3x, the RGB565
  background x4 and the base colour where expected; the compositor's
  underrun counter stays at 0; the layers' pixels in DDR stay intact.

What fails: **moving horizontal lines, mostly on the right half** of
the screen (the owner saw them on the TV), and **audio stutters**.
`mstctl verify` finds 1.5 - 8 % of the stored frame wrong, always as the
tail of a line holding an older frame's content (the earlier UI, the
colour bars), varying from frame to frame. It does not depend on the
compositor's layers or traffic: with only the video layer (about
5 MB/s of compositor reads) and MiSTerStation paused, still 135,000
wrong pixels.

Cause: `ascal`'s input side. It packs the core's pixels into a
double buffer of two bursts (`N_BURST` = 2048 bytes for the menu) and
writes each burst to DDR. A 1920-pixel line at 133 MHz fills a burst
every 5.1 us (400 MB/s during the line); when a write takes longer
(DDR latency under the CPU's, the scaler's own reads' and the HPS
traffic), the next burst overwrites it and the line's tail never reaches
the frame buffer, which keeps an older frame there. `ascal` was not
designed for a 1080p60 input; the official menu shows a 1080p
framebuffer through `ascal`'s framebuffer mode, which only reads. The
audio stutter fits the same DDR saturation (the scaler alone moves
746 MB/s for a 1080p input, section 5); `sysmem`'s port weights were not
checked.

Consequence for the design: composing at the core's video and letting
`ascal` scale it does not hold at 1080p. Options, best first:

1. **Compose after `ascal`, at the HDMI output** (in `sys_top`'s HDMI
   clock domain, before the OSD): `ascal` keeps reading Main's
   framebuffer as today (or a small core frame) for the timing, and the
   compositor replaces / blends its output pixels, reading its layers
   itself. No 1080p stream into `ascal`, 746 MB/s less DDR traffic, one
   frame less latency. The compositor's RTL (fetcher, layers, blending,
   ABI) carries over; the timing source, the clock (HDMI pixel clock,
   148.5 MHz at 1080p) and the `sys` change are new.
2. Compose at 30 Hz (twice the horizontal total): halves `ascal`'s input
   rate; probably still fragile under load.
3. Compose at 960x540 and let `ascal` scale x2: a quarter of the input
   rate, but not the 1080p UI this work is for.

# 7. Answers to the study's open questions

* **`sys_top` change**: section 3, three uses of `LFB_EN` behind one macro,
  plus five `emu` ports.
* **The vsync interrupt**: `MiSTer_fb` takes the FPGA-to-HPS interrupt 0
  (GIC 72 on the board), which `sys_top` drives with `HDMI_TX_VS`, the
  HDMI output's vertical sync after `ascal`[^kernel-fb][^template]. It
  does not depend on the core's video or on `LFB_EN`, so it keeps firing
  at the HDMI rate (measured 61 per second on the board with this core,
  section 6b). It is not aligned with the core's
  frame: tear-free updates use the table (`seq` / `applied seq`).
* **Copy bandwidth into `/dev/mem`** (measured, `tools/devmem_bw.c`,
  4 MiB, DE10-Nano, official menu): writes **98 MB/s** (NEON) / 94 MB/s
  (`memcpy`), reads 159 MB/s, the same with and without `O_SYNC` (the
  address is outside Linux's RAM, so the kernel maps it strongly-ordered
  either way); cached RAM 506 MB/s write, 759 MB/s read; the framebuffer's
  write-combined mapping 760 MB/s (study). Enough for the table and for
  video planes up to 640x360 (345 KB, 3.5 ms per picture); too slow for
  full-frame RGB layers (8 MB, 85 ms) or 720p video (14 ms per picture).
  The UI stays in `/dev/fb0` (write-combined); a background image is
  written once per theme change; larger video or UI page flipping needs a
  write-combined mapping of the free regions (a small kernel change, or
  the study's step 4).
* **Install way**: the core works either way, since Main recognizes it
  by its name. Recommended: **its own file, loaded by MiSTerStation** with
  `load_core` when it sees `CORENAME=MENU` with the official core (it can
  tell them apart by the status block's magic). Reasons: `update_all` /
  Downloader keep the official `menu.rbf` up to date; the official menu
  stays the fallback for analog and direct-video setups (this core's video
  is a 133 MHz, 1080p-class signal, unsuitable for a CRT on the VGA output
  without `vga_scaler=1`); cost: one extra core load (about a second) when
  returning from a game.

# 8. Known limits

* No 30 Hz mode: the core always composes at 60 Hz.
* RGB layers are fetched for each output line (an upscaled UI or
  background reads its source lines several times).
* Video downscaling: bilinear only (no prefilter); beyond 2x vertically
  the fetcher's lookahead shrinks (lines wait for their slot).
* A crashed MiSTerStation leaves its table enabled: `LFB_GUARD` limits the
  damage (a console of another size falls back to the default), and
  MiSTerStation must clear `ENABLE` when it exits.
* 8 bpp and 24 bpp framebuffers are not composed (the UI layer is off).

# 9. What step 3 (MiSTerStation's `mister-fpga` backend) needs

* `model/mst_abi.h` and the formulas of `model/mst_ref.c`, ported to Rust:
  the descriptor writer (sequence lock with barriers), the software
  fallback drawing the same pixels when the official menu runs.
* Detection: the status block's magic and a moving frame counter at
  `0x21800100` mean this core runs (the official menu leaves the region
  untouched: clear the magic before loading the core).
* The UI: render as today into `/dev/fb0` (`fb_cmd1` at the output size,
  1920x1080 for a 1080p TV), with alpha in the top byte, transparent where
  the background or the video shows; set `FOLLOW_LFB`, `FMT` straight or
  premultiplied, `dst_size` 0, `lfb_guard`.
* Video: decode, copy the planes into a ring in the free regions
  (`/dev/mem`, 98 MB/s: size the pictures), publish each picture by
  updating the video layer's bases and `seq`, reuse a buffer once
  `applied seq` passed it.
* Background: theme image converted once to RGB565 (or ARGB) in a free
  region, scaled by the core.
* Fades and transitions: the opacities.
* On exit: clear `ENABLE` (sequence lock), then let Main reload the
  official menu if it was swapped.

[^menu]: Menu_MiSTer
[^template]: Template_MiSTer
[^main]: Main_MiSTer
[^kernel-fb]: MiSTer_fb kernel framebuffer driver
[^abi]: Compositor descriptor ABI
[^study]: MiSTerStation FPGA acceleration study
