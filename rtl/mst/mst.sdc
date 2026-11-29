# MiSTerStation menu core: clock-domain crossings.
#
# The core's PLL gives clk_sys and CLK_VIDEO (100 MHz, as in the official
# menu) and clk_mem (133.33 MHz, the compositor's memory side and the
# DDRAM port). The compositor's pixel side runs on the HDMI clock, which
# the framework already keeps apart from the core's clocks.
#
# Every crossing between clk_mem and clk_sys is synchronized or
# quasi-static: Main's framebuffer registers (LFB_*) and the core's status
# bits are sampled in clk_mem by lfb_meta / fbs_meta, then a snapshot is
# taken twice, about a microsecond apart, and kept only when both agree;
# the core's reset (for the DDR3 clear) and the SDRAM clear's done bit are
# double-registered in clk_mem (rst_v, sclr_v).
#
# ALSA's reads cross between the audio clock and clk_mem in mst_ram2_arb
# (ABI 1.5: the second DDR port in clk_mem): the request toggle and the
# ready toggle through three registers each, the address and the data
# stable from their toggle on. sys_top.sdc already puts the audio PLL's
# clock in a group exclusive of the core's PLL's, so none of it is timed.

# (CLK_VIDEO is clk_sys: Quartus merges the PLL's two 100 MHz outputs into
# one counter, [0].)
set_clock_groups -asynchronous \
   -group [get_clocks {*|pll|pll_inst|altera_pll_i|*[2].*|divclk}] \
   -group [get_clocks {*|pll|pll_inst|altera_pll_i|*[0].*|divclk}]

set_false_path -to [get_registers {*|mst_compositor:*|lfb_meta[*]}]
set_false_path -to [get_registers {*|mst_compositor:*|fbs_meta[0]}]
set_false_path -to [get_registers {*|rst_v[0] *|sclr_v[0]}]
