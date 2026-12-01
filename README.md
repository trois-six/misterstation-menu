# MiSTerStation menu core

A fork of [Menu_MiSTer](https://github.com/MiSTer-devel/Menu_MiSTer), the
MiSTer startup core, for [MiSTerStation](https://github.com/trois-six/misterstation)
(an EmulationStation frontend for MiSTer FPGA). It is still the menu as far
as Main_MiSTer is concerned (`MENU` in its configuration string: F9, F12,
the Linux console, the OSD, the input rules and `/tmp/CORENAME` work as
with the official core), but its background generator is replaced by a
**layer compositor** that takes work off the DE10-Nano's CPU:

* the UI layer: Main's Linux framebuffer, read by the core itself, with
  per-pixel alpha;
* a video layer: planar YUV 4:2:0 (what FFmpeg decodes to), converted to
  RGB and scaled bilinearly into any rectangle;
* an optional background image layer (nearest or bilinear, on a DDR
  port of its own) and a background colour;
* a sprite layer: up to 64 sprites a frame and 8 a line, each scaled
  (nearest or bilinear) with its opacity, in 16-bit or palettized formats
  too, read through whichever DDR port has room;
* an opacity per layer, all described by a small table in DDR that
  MiSTerStation writes and the core reads once per frame.

The core composes at the HDMI output, after the Template's scaler, in
HDMI pixels: the scaler keeps showing the menu's small video, and the
layers are read from DDR by the core itself.

## Status

* Step 2 of MiSTerStation's FPGA plan, working on the DE10-Nano. The
  second design passed its board test on 2026-11-15: no lines, the UI
  identical to the official menu's at 1920x1080 and 960x540, the CRC-32
  frame checksum matching the model, no underrun, no audio drop.
* MiSTerStation's side (step 3, its compositor backend) was tested on
  the board with this core. MiSTerStation now loads the core by itself
  from `/media/fat/misterstation/misterstation-menu.rbf` when the
  official menu runs (not tested on the board yet), and renders at
  1920x1080 by default while the core runs.
* A weekly workflow follows Menu_MiSTer's releases
  ([docs/upstream.md](docs/upstream.md)).
* The fixes of the 2026-11-16 review (ABI 1.2: any vertical shrink, one
  readiness per layer, layers kept inside their regions, Main's 8 bpp
  framebuffers, the official menu's DDR clearing, Main's framebuffer
  read back as on the official menu, the HDMI timing at Main's 185 and
  209 MHz modes) are built and pass the model tests and simulations,
  but are **not tested on the board yet** (design notes, section 12).
* The memory clears at the core's load (ABI 1.3, 2026-11-28): what the
  official menu clears (the SDRAM add-on's first 32 MiB, the DDR3 from
  `0x24000000` to `0x3FFFFFFF`), once, at full speed, whatever Main
  shows, instead of the official menu's slow clear that stops while the
  framebuffer is shown: about 0.55 s for the DDR3, 1.7 s for the SDRAM.
  The first build failed on the board (synthesis had removed the DDR3
  clear); the fixed build passes the simulations and the synthesis
  check but is **not tested on the board yet** (design notes,
  section 13).

* Stage B's first part (ABI 1.5, 2026-11-29): the background layer read
  through a second DDR port (`ram2`, shared with ALSA, whose reads go
  first) so that a full-width XRGB8888 page fits under a 1:1 1080p UI
  and a video, and its bilinear sampling (sub-pixel camera positions);
  bit-exact with the model in the simulations, **not tested on the
  board yet** (design notes, section 14).
* Stage C (ABI 1.6, 2026-12-01): the sprite layer, the bilinear sampler
  shared by the background and the sprites' row cache, the sprites read
  through both ports with the bandwidth their primary masters leave,
  merged bursts; bit-exact with the model in the simulations, **not
  tested on the board yet** (design notes, section 15).

See [docs/](docs/index.md): the [descriptor ABI](docs/compositor-abi.md)
and the [design notes](docs/design.md).

## Layout

| Path | What |
|---|---|
| `menu.sv` | the core (`emu`): Menu_MiSTer's menu with the compositor |
| `rtl/mst/` | the compositor |
| `sys/` | the Template's framework (Menu_MiSTer's copy, `fa83dc1`), with the `MISTER_COMPOSITOR` change |
| `model/` | bit-exact C reference model and ABI header, shared with MiSTerStation |
| `sim/` | Verilator testbench comparing the RTL with the model (under the DDR3 clear), the DDR arbiter bench, the memory clears' benches (DDR3, SDRAM probe and clear), the scaler's DDR load bench (GHDL) |
| `.github/workflows/upstream.yml`, `tools/upstream-sync.sh` | weekly check for a new Menu_MiSTer release: an issue, and a pull request when it merges cleanly ([docs/upstream.md](docs/upstream.md)) |
| `justfile`, `.github/workflows/ci.yml`, `scripts/check-docs.py` | the checks (`just ci`: model, lint, testbenches, tools, documentation), run on pull requests, and the release of a core compiled on the PC ([docs/ci.md](docs/ci.md)) |
| `tools/` | board tools: `mstctl` (test layers, a camera page, a carousel of sprites, status, check of the composed frame against the model), `devmem_bw` (DDR copy bandwidth); `make -C tools`. `build.sh` (Quartus build and timing summary), `sta-hdmi.tcl` (HDMI timing at Main's mode clocks) |

## Building

* Core: Quartus Prime Lite 17.0.2, `tools/build.sh` (about 8 minutes):
  `output_files/menu.rbf` and `output_files/menu.timing.txt` (timing
  summary, HDMI clock at 148.5, 185.2 and 209.3 MHz, the bitstream's
  MD5).
* Model checks: `make -C model test` (`just model` adds the sanitizers).
* Simulation: `make -C sim` (Debian package `verilator`), `make -C sim
  lint`, `make -C sim arb` (`iverilog`), `make -C sim clear`
  (`verilator`), `make -C sim ascal` (`ghdl`). Each target fails when its
  bench fails.
* Board tools: `make -C tools` (`python-zig`).
* Everything CI checks: `just ci` (Debian package `just`); a core release:
  `just release-rbf`, `just publish-rbf <tag>` ([docs/ci.md](docs/ci.md)).

## Using it

MiSTerStation installs the core as
`/media/fat/misterstation/misterstation-menu.rbf` and loads it when the
official menu runs. By hand: copy `menu.rbf` somewhere other than
`/media/fat/menu.rbf` and load it with
`echo load_core <path> > /dev/MiSTer_cmd`; Main treats it as the menu.
Loading `menu.rbf` brings the official core back.

## Keys (as the official menu)

* **ESC** - Back/Options
* **Enter** - OK
* **F1** - Cycle Background/Wallpaper
* **F9** - Go to Linux terminal (F12 - back)
* **F11** - Bluetooth Pairing Script
* **F12** - Recent Cores

## License

GPL-2.0-or-later, like Menu_MiSTer and the Template (`LICENSE`). The
original menu is by Sorgelig; `sys/` is the MiSTer project's framework
(`ascal.vhd` by TEMLIB under its own permissive terms, see its header).
The compositor (`rtl/mst/`, `model/`, `sim/`, `tools/`) is by the
MiSTerStation contributors.
