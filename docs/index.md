---
okf_version: "0.2"
---
# MiSTerStation menu core

* [Compositor menu core design](design.md) - How the MiSTerStation menu core composes Main's framebuffer, a video and two pictures into the HDMI picture after the Template's scaler: the change to the Template's sys, the clocks, the pixel and memory sides, line fetching, the DDR ports and their arbitration, the memory clears, the bandwidth budget, the design rules and the alternatives rejected, the known limits, and how the core is verified and built.
* [Compositor descriptor ABI](compositor-abi.md) - The ABI between MiSTerStation and the menu core's compositor: the descriptor table MiSTerStation writes in DDR (the UI, the background, layer 2 and the video), its sequence lock, the regions the layers must lie in, the status block the core writes back, and the exact pixel formulas of every layer.
* [The rasterizer](rasterizer.md) - The menu core's textured-quad rasterizer: what it draws (quads and turned triangles, solid or textured, nearest or bilinear, tinted, blended or copied) into a page in DDR, its control block, command list and status, how it draws band by band on chip, how it shares the DDR ports with the scanout, the rules its design follows, its exactness against MiSTerStation's software renderer, its bench and its measured speed.
* [Following Menu_MiSTer's releases](upstream.md) - How the fork follows Menu_MiSTer: its history continues upstream's, a weekly workflow opens an issue per upstream release and a pull request when it merges without conflicts, the token it needs, and what to check before merging.
* [Checks, CI and core releases](ci.md) - The justfile recipes that check the menu core (model, Verilator and Icarus testbenches, lint, board tools, documentation), the pull-request workflow that runs them on GitHub-hosted runners within GitHub Free's minutes, and how a core compiled on the PC is checked and released for MiSTerStation.
