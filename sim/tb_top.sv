// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: the compositor, the DDR3 clear and the port
// arbiter, and the second port's arbiter with ALSA's reads, as menu.sv
// wires them, for the Verilator testbench (tb_compositor.cpp). The ports
// are the compositor's, the DDR side being the arbitrated ports; clr_hold
// stands for the core's reset seen by the clear (menu.sv's rst_v),
// sdram_done for the SDRAM clear's done bit, the alsa_* ports for sys's
// ALSA (in clk_aud).
//
// Copyright (C) 2026 MiSTerStation contributors

module tb_top
(
	input             clk,
	input             clk_px,

	input             lfb_en,
	input       [5:0] lfb_fmt,
	input      [31:0] lfb_base,
	input      [11:0] lfb_w,
	input      [11:0] lfb_h,
	input      [13:0] lfb_stride,
	input      [11:0] lfb_hmin,
	input      [11:0] lfb_hmax,
	input      [11:0] lfb_vmin,
	input      [11:0] lfb_vmax,
	input             fb_shown,

	input             clr_hold,
	input             sdram_done,
	input             rast_busy,    // 2.2: the rasterizer's activity, for the underrun events
	output            clr_done,
	output     [31:0] clr_cycles,
	output            cmp_req,     // the compositor presents a command
	output            cmp_busy,    // and waits
	output            tight1,      // 2.2: the scanout short of lines on each port
	output            tight2,

	output     [28:0] ddr_addr,
	output      [7:0] ddr_burst,
	output            ddr_rd,
	output            ddr_we,
	output     [63:0] ddr_din,
	output      [7:0] ddr_be,
	input             ddr_busy,
	input      [63:0] ddr_dout,
	input             ddr_dout_ready,

	// the second port (ram2)
	output     [28:0] ddr2_addr,
	output      [7:0] ddr2_burst,
	output            ddr2_rd,
	input             ddr2_busy,
	input      [63:0] ddr2_dout,
	input             ddr2_dout_ready,

	input             clk_aud,
	input      [28:0] alsa_addr,
	input             alsa_req,
	output     [63:0] alsa_data,
	output            alsa_ready,

	input      [23:0] i_rgb,
	input             i_de,
	input             i_hs,
	input             i_vs,
	input             i_brd,

	output     [23:0] o_rgb,
	output            o_de,
	output            o_hs,
	output            o_vs,
	output            o_brd
);

wire [28:0] clr_addr, cmp_addr;
wire  [7:0] clr_burst, clr_be, cmp_burst, cmp_be;
wire [63:0] clr_din, cmp_din;
wire        clr_we, clr_busy, cmp_rd, cmp_we;

assign cmp_req = cmp_rd | cmp_we;

mst_ddr_clear ddr_clear
(
	.clk(clk), .hold(clr_hold), .done(clr_done), .cycles(clr_cycles),
	.ddr_addr(clr_addr), .ddr_burst(clr_burst), .ddr_we(clr_we), .ddr_din(clr_din), .ddr_be(clr_be),
	.ddr_busy(clr_busy)
);

mst_ddr_arb ddr_arb
(
	.clk(clk),
	.a_addr(cmp_addr), .a_burst(cmp_burst), .a_rd(cmp_rd), .a_we(cmp_we), .a_din(cmp_din), .a_be(cmp_be), .a_busy(cmp_busy),
	.b_addr(clr_addr), .b_burst(clr_burst), .b_rd(1'b0), .b_we(clr_we), .b_din(clr_din), .b_be(clr_be), .b_busy(clr_busy),
	.ddr_addr(ddr_addr), .ddr_burst(ddr_burst), .ddr_rd(ddr_rd), .ddr_we(ddr_we),
	.ddr_din(ddr_din), .ddr_be(ddr_be), .ddr_busy(ddr_busy), .ddr_dout_ready(ddr_dout_ready)
);

wire [28:0] bg_addr;
wire  [7:0] bg_burst;
wire        bg_rd, bg_busy, bg_dout_ready;

mst_ram2_arb ram2_arb
(
	.clk(clk),
	.clk_aud(clk_aud), .alsa_addr(alsa_addr), .alsa_req(alsa_req), .alsa_data(alsa_data), .alsa_ready(alsa_ready),
	.b_addr(bg_addr), .b_burst(bg_burst), .b_rd(bg_rd), .b_busy(bg_busy), .b_dout_ready(bg_dout_ready),
	.ddr_addr(ddr2_addr), .ddr_burst(ddr2_burst), .ddr_rd(ddr2_rd), .ddr_busy(ddr2_busy),
	.ddr_dout(ddr2_dout), .ddr_dout_ready(ddr2_dout_ready)
);

mst_compositor compositor
(
	.clk(clk), .clk_px(clk_px),
	.lfb_en(lfb_en), .lfb_fmt(lfb_fmt), .lfb_base(lfb_base), .lfb_w(lfb_w), .lfb_h(lfb_h),
	.lfb_stride(lfb_stride), .lfb_hmin(lfb_hmin), .lfb_hmax(lfb_hmax), .lfb_vmin(lfb_vmin), .lfb_vmax(lfb_vmax),
	.fb_shown(fb_shown),
	.clr_done({sdram_done, clr_done}),
	.clr_cycles(clr_cycles),
	.rast_busy(rast_busy),
	.tight1(tight1), .tight2(tight2),
	.ddr_addr(cmp_addr), .ddr_burst(cmp_burst), .ddr_rd(cmp_rd), .ddr_we(cmp_we), .ddr_din(cmp_din), .ddr_be(cmp_be),
	.ddr_busy(cmp_busy), .ddr_dout(ddr_dout), .ddr_dout_ready(ddr_dout_ready),
	.ddr2_addr(bg_addr), .ddr2_burst(bg_burst), .ddr2_rd(bg_rd), .ddr2_busy(bg_busy),
	.ddr2_dout(ddr2_dout), .ddr2_dout_ready(bg_dout_ready),
	.i_rgb(i_rgb), .i_de(i_de), .i_hs(i_hs), .i_vs(i_vs), .i_brd(i_brd),
	.o_rgb(o_rgb), .o_de(o_de), .o_hs(o_hs), .o_vs(o_vs), .o_brd(o_brd)
);

endmodule
