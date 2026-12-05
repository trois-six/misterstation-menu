---
type: Playbook
title: Checks, CI and core releases
description: "The justfile recipes that check the menu core (model, Verilator and Icarus testbenches, lint, board tools, documentation), the pull-request workflow that runs them on GitHub-hosted runners within GitHub Free's minutes, and how a core compiled on the PC is checked and released for MiSTerStation."
tags: [ci, github-actions, verilator, testing, release, playbook]
status: draft
generated: { by: claude-code/claude-opus-5-5, at: 2026-11-28T21:00:00Z }
sources:
  - { id: billing, resource: "https://docs.github.com/en/billing/managing-billing-for-your-products/managing-billing-for-github-actions/about-billing-for-github-actions", title: "About billing for GitHub Actions (included minutes, rounding per job)" }
  - { id: misterstation-dev, resource: "https://github.com/trois-six/misterstation/blob/main/docs/development.md", title: "MiSTerStation development guide (Checks, Continuous integration, Release packaging)" }
---
# Checks, CI and core releases

## Recipes

Every check is a recipe of the `justfile` at the root (`just` lists them;
Debian package `just`, 1.40 or newer). The workflow runs the same recipes,
so a local run and a CI run check the same things.

| Recipe | What it runs | Needs |
|---|---|---|
| `just docs` | `scripts/check-docs.py`: OKF v0.2 frontmatter with a `type`, `index.md` listing every document, `log.md`'s title, relative links of `docs/` and `README.md` | Python 3 |
| `just model` | `make -C model test` with AddressSanitizer, UndefinedBehaviorSanitizer and `-Werror` | a C compiler |
| `just lint` | `make -C sim lint`: Verilator lint of the compositor, the DDR arbiter and the memory clears | `verilator` |
| `just arb` | `make -C sim arb`: the DDR port arbiter with random masters and write bursts, its verdict read from the output | `iverilog` |
| `just clear` | `make -C sim clear`: the DDR3 clear through the arbiter (the whole range, under load, with resets) and the SDRAM's size probe and clear on the official controller against a model of the module | `verilator` |
| `just sim` | `make -C sim`: the compositor testbench, every composed frame compared pixel for pixel with the C model, the DDR3 clear running under it | `verilator` |
| `just sim-stress` | the same with the DDR under stress (`MST_BUSY=40 MST_GAP=20 MST_LAT=200`) | `verilator` |
| `just raster` | `make -C sim raster`: the rasterizer (ABI 1.8-draft) behind its port arbiters against its model, under random port waits; `just raster-fast` runs the throughput scenes without waits | `verilator` |
| `just tools` | `make -C tools`: `mstctl` and `devmem_bw` cross-built for the DE10-Nano | zig (`python-zig`) |
| `just ci` | all of the above | |
| `just release-rbf` | checks and packages a core compiled on the PC (below) | |
| `just publish-rbf <tag>` | `release-rbf`, then a draft GitHub release holding it | `gh`, logged in |

Measured on the development PC (2026-11-16): the model, lint and arbiter
take a few seconds, the compositor testbench about 75 s (40 s of it the
Verilator C++ build), the stressed run about 30 s. The memory clears
(2026-11-28) add `just clear`, about 2 minutes (the DDR3 bench's 73 M
clocks of the whole range, 35 s; the SDRAM bench's 170 M clocks of the
whole clear, 90 s), and about 40 s to each compositor run (the DDR3
clear's 75 M clocks under it); measured on a loaded machine, so less on
an idle one.

## The pull-request workflow

`.github/workflows/ci.yml`, on every pull request (and by hand):

* `changes`: a paths filter; a pull request that changes only `docs/` or
  markdown files runs the documentation check alone;
* `docs`: `just docs`;
* `checks`: `just ci` on Ubuntu 24.04 (`verilator`, `iverilog`, zig from
  `pipx install ziglang`), the board tools kept as an artifact.

There is **no Quartus in CI**: the core is compiled on the owner's PC
(Quartus Prime Lite 17.0.2, about 8 minutes there; a 2-vCPU runner would
take 15-30 minutes and its fit may differ from the PC's, which matters
with the HDMI-clock path meeting timing by about 0.2 ns).

Ubuntu 24.04's Verilator is 5.020; the testbench is developed with 5.048.
If the first run shows 5.020 rejecting it, build Verilator from source in
a cached step (`actions/cache` keyed on the version; about 10 minutes
once) and put it first on the `PATH`.

## Budget

GitHub Free gives 2,000 runner minutes a month to the account's private
repositories (misterstation and this one share them), every job rounded
up to the minute[^billing]. Estimates for this repository:

| Workflow | Per run | Runs a month (assumed) | Minutes a month |
|---|---|---|---|
| `ci.yml`, code change | `changes` 1 + `docs` 1 + `checks` ~8 (packages, Verilator builds of the testbenches, runs, tools) = ~10 | 15 | ~150 |
| `ci.yml`, documentation only | 2 | 10 | 20 |
| `upstream.yml` (weekly Menu_MiSTer check, `docs/upstream.md`) | 1-2 | 4-5 | ~10 |
| Total | | | **~180** |

MiSTerStation's own estimate (its `docs/development.md`, "Continuous
integration"[^misterstation-dev]) is 560-960 minutes a month for 30 pull
requests and 2-4 releases: both repositories together use about
750-1,150 of the 2,000 minutes, the rest kept for re-runs, extra
releases and the regression guards of a later wave. Nothing runs on a
push to main: the owner checks each push locally (`just ci`).

When the repository becomes public (unlimited minutes on standard
runners), add `push: branches: [main]` with paths `rtl/**`, `sys/**`,
`menu.sv`, `model/**`, `sim/**` and `tools/**` to `ci.yml`, and a nightly
loop of the compositor testbench over a few DDR stress settings.

## Releasing a core

1. Compile on the PC: `quartus_sh --flow compile menu`
   (`output_files/menu.rbf`).
2. `just release-rbf` refuses a stale build (a file of `menu.sv`,
   `menu.qsf`, `files.qip`, `rtl/` or `sys/` newer than the `.rbf`) and
   a build that misses timing (a negative slack in any corner of
   `output_files/menu.sta.summary`), prints the worst slack, and writes
   `dist/misterstation-menu.rbf` and its `.sha256`.
3. Test the core on the board.
4. `just publish-rbf v<version>` creates a draft release of this
   repository with both files; publish it by hand. MiSTerStation's
   release workflow downloads the latest release's core (its secret
   `MENU_REPO_TOKEN`) and checks its ABI fixture against the same tag.

[^billing]: About billing for GitHub Actions (included minutes, rounding per job)
[^misterstation-dev]: MiSTerStation development guide (Checks, Continuous integration, Release packaging)
