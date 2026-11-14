---
okf_version: "0.2"
---
# MiSTerStation menu core

* [Compositor menu core design](design.md) - How the MiSTerStation menu core composes Main's framebuffer, a YUV video and a background into its own 1080p video, the one change to the Template's sys, the clocks, DDR bandwidth and memory budgets, how it is verified, and the answers to the FPGA study's open questions.
* [Compositor descriptor ABI](compositor-abi.md) - The descriptor table MiSTerStation writes in DDR to drive the menu core's compositor (version 1.0), the status block the core writes back, and the exact pixel formulas of every layer.
