---
okf_version: "0.2"
---
# MiSTerStation menu core

* [Compositor menu core design](design.md) - How the MiSTerStation menu core composes Main's framebuffer, a YUV video and a background into the HDMI picture after the Template's scaler, the change to the Template's sys, clocks, DDR bandwidth and memory budgets, the memory clears at the core's load, how it is verified and built, what the first design taught on the board, the second design's board test, the fixes of the 2026-11-16 review and the fast clear still to test on the board, stage B's second port and bilinear background (ABI 1.5), stage C's sprite layer (ABI 1.6), and the answers to the FPGA study's open questions.
* [Compositor descriptor ABI](compositor-abi.md) - The descriptor table MiSTerStation writes in DDR to drive the menu core's compositor (version 1.6), the sprite block it points to (up to 64 sprites, 8 a line, with their palettes), the regions its layers must lie in, the status block the core writes back (with the memory clears' status), the two DDR ports it reads through, and the exact pixel formulas of every layer, the bilinear background's and the sprites' included.
* [Following Menu_MiSTer's releases](upstream.md) - How the fork follows Menu_MiSTer: its history continues upstream's, a weekly workflow opens an issue per upstream release and a pull request when it merges without conflicts, the token it needs, and what to check before merging.
* [Checks, CI and core releases](ci.md) - The justfile recipes that check the menu core (model, Verilator and Icarus testbenches, lint, board tools, documentation), the pull-request workflow that runs them on GitHub-hosted runners within GitHub Free's minutes, and how a core compiled on the PC is checked and released for MiSTerStation.
