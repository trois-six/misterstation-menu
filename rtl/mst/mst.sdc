# MiSTerStation menu core: clock-domain crossings into the compositor.
#
# Main's framebuffer registers (LFB_*, sys_top, clk_sys) and the core's
# status bits are sampled in clk_vid by lfb_meta / fbs_meta, then a
# snapshot is taken twice, about a microsecond apart, and kept only when
# both agree. The DDR clearing's control bits are double-registered.

set_false_path -to [get_registers {*|mst_compositor:*|lfb_meta[*]}]
set_false_path -to [get_registers {*|mst_compositor:*|fbs_meta[0]}]
set_false_path -to [get_registers {*|fb_v[0] *|rst_v[0] *|cfg15_v[0]}]

# hps_io's video_calc measures the video in clk_vid and Main reads the
# results in clk_sys over SPI, long after they settled. With clk_vid at
# 150 MHz and clk_sys at 100 MHz from one PLL the two are timed as related
# clocks (3.3 ns), which these quasi-static registers do not need.
set_false_path -from [get_registers {*|hps_io:hps_io|video_calc:video_calc|vid_*}] -to [get_registers {*|hps_io:hps_io|video_calc:video_calc|dout[*]}]

# The same for two crossings of sys_top that the menu's equal clocks hid:
# cfg_done (set once when Main configures the video) into the HDMI PLL
# tuner, and the HDMI vertical sync into its clk_sys synchronizers.
set_false_path -from [get_registers {cfg_done}] -to [get_registers {*pll_hdmi_adj:pll_hdmi_adj|*}]
set_false_path -from [get_registers {hdmi_out_vs*}] -to [get_registers {vs_d0 vsd}]
