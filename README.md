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
* an optional background image layer and a background colour;
* an opacity per layer, all described by a small table in DDR that
  MiSTerStation writes and the core reads once per frame.

The core outputs the composed picture at the HDMI resolution (up to
1920x1080, 60 Hz) and the Template's scaler shows it.

Status: prototype (step 2 of MiSTerStation's FPGA plan). See
[docs/](docs/index.md): the [descriptor ABI](docs/compositor-abi.md) and the
[design notes](docs/design.md).

## Layout

| Path | What |
|---|---|
| `menu.sv` | the core (`emu`): Menu_MiSTer's menu with the compositor |
| `rtl/mst/` | the compositor |
| `sys/` | the Template's framework (Menu_MiSTer's copy, `fa83dc1`), with the `MISTER_COMPOSITOR` change |
| `model/` | bit-exact C reference model and ABI header, shared with MiSTerStation |
| `sim/` | Verilator testbench comparing the RTL with the model |
| `.github/workflows/upstream.yml`, `tools/upstream-sync.sh` | weekly check for a new Menu_MiSTer release: an issue, and a pull request when it merges cleanly ([docs/upstream.md](docs/upstream.md)) |
| `tools/` | board tools: `mstctl` (test layers, status, check of the composed frame against the model), `devmem_bw` (DDR copy bandwidth); `make -C tools` |

## Building

* Core: Quartus Prime Lite 17.0.2, `quartus_sh --flow compile menu`
  (`output_files/menu.rbf`).
* Model checks: `make -C model test`.
* Simulation: `make -C sim` (Debian package `verilator`), `make -C sim arb`
  (`iverilog`).

## Using it

Copy `menu.rbf` somewhere other than `/media/fat/menu.rbf` and load it
with `echo load_core <path> > /dev/MiSTer_cmd`; Main treats it as the menu.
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
