# MiSTerStation menu core: clock-domain crossings.
#
# The core's two PLL outputs, clk_sys (100 MHz) and clk_vid (133.33 MHz),
# come from one VCO, so TimeQuest times every path between them as related
# clocks (2.5 ns apart at worst). The framework's crossings between the
# core clock and the video clock (configuration registers of the scaler,
# the OSDs and the analog outputs, vertical-sync synchronizers, hps_io's
# video measurements) are built for any core video clock, related or not,
# and our own crossings are synchronized (below): the two clocks are
# declared asynchronous, as cores with a separate video PLL do.

set_clock_groups -asynchronous \
   -group [get_clocks {*|pll|pll_inst|altera_pll_i|*[0].*|divclk}] \
   -group [get_clocks {*|pll|pll_inst|altera_pll_i|*[1].*|divclk}]

# Main's framebuffer registers (LFB_*, sys_top, clk_sys) and the core's
# status bits are sampled in clk_vid by lfb_meta / fbs_meta, then a
# snapshot is taken twice, about a microsecond apart, and kept only when
# both agree. The DDR clearing's control bits are double-registered.

set_false_path -to [get_registers {*|mst_compositor:*|lfb_meta[*]}]
set_false_path -to [get_registers {*|mst_compositor:*|fbs_meta[0]}]
set_false_path -to [get_registers {*|fb_v[0] *|rst_v[0] *|cfg15_v[0]}]

# ascal's input burst count is recomputed every input clock from the input
# and output sizes, which change only between frames (and are consumed at
# the end of each input line): two clocks are enough at 133 MHz.
set_multicycle_path -to [get_registers {*ascal:ascal|i_hburst[*]}] -setup 2
set_multicycle_path -to [get_registers {*ascal:ascal|i_hburst[*]}] -hold 1
