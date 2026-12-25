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
* two picture layers under them (a background and a second picture for
  cross-fades and slides, nearest or bilinear, on a DDR port of their
  own) and a background colour;
* a rasterizer: textured quads and triangles drawn into the UI's pages
  with the DDR bandwidth the scanout leaves;
* an opacity per layer, all described by a small table in DDR that
  MiSTerStation writes and the core reads once per frame.

The core composes at the HDMI output, after the Template's scaler, in
HDMI pixels: the scaler keeps showing the menu's small video, and the
layers are read from DDR by the core itself.

It also clears the memory the official menu clears (the SDRAM add-on and
the cores' DDR3), once and at full speed when it is loaded.

On an analog 15 kHz screen (CRT), MiSTerStation uses the official menu
core: this one has no analog output of its own.

## Documentation

* [The design](docs/design.md): the layers, the clocks, the DDR ports,
  the design rules and limits, the build.
* [The descriptor ABI](docs/compositor-abi.md): the table that drives the
  layers, the status block, the pixel formulas.
* [The rasterizer](docs/rasterizer.md): its command list, how it draws,
  its speed.
* [Following Menu_MiSTer's releases](docs/upstream.md) and [checks, CI and
  releases](docs/ci.md).

## Layout

| Path | What |
|---|---|
| `menu.sv` | the core (`emu`): Menu_MiSTer's menu with the compositor |
| `rtl/mst/` | the compositor, the rasterizer, the memory clears |
| `sys/` | the Template's framework (Menu_MiSTer's copy, `fa83dc1`), with the `MISTER_COMPOSITOR` change |
| `model/` | bit-exact C reference model and ABI header, shared with MiSTerStation |
| `sim/` | Verilator testbench comparing the RTL with the model (under the DDR3 clear), the rasterizer's bench, the DDR arbiter's, the memory clears' (DDR3, SDRAM probe and clear), the scaler's DDR load bench (GHDL) |
| `.github/workflows/upstream.yml`, `tools/upstream-sync.sh` | weekly check for a new Menu_MiSTer release: an issue, and a pull request when it merges cleanly ([docs/upstream.md](docs/upstream.md)) |
| `justfile`, `.github/workflows/ci.yml`, `scripts/check-docs.py` | the checks (`just ci`: model, lint, testbenches, tools, documentation), run on pull requests, and the release of a core compiled on the PC ([docs/ci.md](docs/ci.md)) |
| `tools/` | board tools: `mstctl` (test layers, a camera page, status, check of the composed frame against the model), `mstraster` (the rasterizer's scenes, checked and timed), `devmem_bw` (DDR copy bandwidth); `make -C tools`. `build.sh` (Quartus build and timing summary), `sta-hdmi.tcl` (HDMI timing at Main's mode clocks) |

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
