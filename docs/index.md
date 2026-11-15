---
okf_version: "0.2"
---
# MiSTerStation menu core

* [Compositor menu core design](design.md) - How the MiSTerStation menu core composes Main's framebuffer, a YUV video and a background into the HDMI picture after the Template's scaler, the change to the Template's sys, clocks, DDR bandwidth and memory budgets, how it is verified, what the first design taught on the board, the second design's board test, and the answers to the FPGA study's open questions.
* [Compositor descriptor ABI](compositor-abi.md) - The descriptor table MiSTerStation writes in DDR to drive the menu core's compositor (version 1.0), the status block the core writes back, and the exact pixel formulas of every layer.
