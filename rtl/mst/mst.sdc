# MiSTerStation menu core: clock-domain crossings into the compositor.
#
# Main's framebuffer registers (LFB_*, sys_top, clk_sys) and the core's
# status bits are sampled in clk_vid by lfb_meta / fbs_meta, then a
# snapshot is taken twice, about a microsecond apart, and kept only when
# both agree. The DDR clearing's control bits are double-registered.

set_false_path -to [get_registers {*|mst_compositor:*|lfb_meta[*]}]
set_false_path -to [get_registers {*|mst_compositor:*|fbs_meta[0]}]
set_false_path -to [get_registers {*|fb_v[0] *|rst_v[0] *|cfg15_v[0]}]
