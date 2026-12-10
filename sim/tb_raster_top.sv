// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: the rasterizer (ABI 1.7-draft, P0) behind its
// two port arbiters, as menu.sv wires them, for the Verilator testbench
// (tb_raster.cpp), with the ports' register stages (mst_port_reg). Each
// port's primary master A (the compositor's chain in
// the core) is a traffic generator of the bench.
//
// Copyright (C) 2026 MiSTerStation contributors

module tb_raster_top
(
	input             clk,
	input             reset,
	input             clr_done,
	input             stop1,      // the arbiters' b_stop (2.2: the scanout short of lines)
	input             stop2,

	// ram1's primary master
	input      [28:0] a1_addr,
	input       [7:0] a1_burst,
	input             a1_rd,
	input             a1_we,
	input      [63:0] a1_din,
	output            a1_busy,
	output            a1_dout_ready,
	output     [63:0] a1_dout,

	// ram2's primary master (reads)
	input      [28:0] a2_addr,
	input       [7:0] a2_burst,
	input             a2_rd,
	output            a2_busy,
	output            a2_dout_ready,
	output     [63:0] a2_dout,

	// the ports
	output     [28:0] ddr_addr,
	output      [7:0] ddr_burst,
	output            ddr_rd,
	output            ddr_we,
	output     [63:0] ddr_din,
	output      [7:0] ddr_be,
	input             ddr_busy,
	input      [63:0] ddr_dout,
	input             ddr_dout_ready,

	output     [28:0] ddr2_addr,
	output      [7:0] ddr2_burst,
	output            ddr2_rd,
	input             ddr2_busy,
	input      [63:0] ddr2_dout,
	input             ddr2_dout_ready,

	output            active
);

wire [28:0] r1_addr, r2_addr;
wire  [7:0] r1_burst, r1_be, r2_burst;
wire [63:0] r1_din;
wire        r1_rd, r1_we, r1_busy, r1_dout_ready, r2_rd, r2_busy, r2_dout_ready;
wire [28:0] q1_addr, q2_addr;
wire  [7:0] q1_burst, q1_be, q2_burst;
wire [63:0] q1_din, q1_dout, q2_dout, x1_dout, x2_dout;
wire        q1_rd, q1_we, q1_busy, q1_dout_ready, q2_rd, q2_busy, q2_dout_ready;
wire        ddr2_we_unused;
assign a1_dout = x1_dout;
assign a2_dout = x2_dout;
wire [63:0] ddr2_din_unused;
wire  [7:0] ddr2_be_unused;

wire  [7:0] r_pace;

mst_rast_arb arb1
(
	.clk(clk),
	.a_addr(a1_addr), .a_burst(a1_burst), .a_rd(a1_rd), .a_we(a1_we), .a_din(a1_din), .a_be(8'hFF),
	.a_busy(a1_busy), .a_dout_ready(a1_dout_ready),
	.b_addr(r1_addr), .b_burst(r1_burst), .b_rd(r1_rd), .b_we(r1_we), .b_din(r1_din), .b_be(r1_be),
	.b_busy(r1_busy), .b_dout_ready(r1_dout_ready), .dout(x1_dout), .b_pace(r_pace), .b_stop(stop1),
	.ddr_addr(q1_addr), .ddr_burst(q1_burst), .ddr_rd(q1_rd), .ddr_we(q1_we), .ddr_din(q1_din), .ddr_be(q1_be),
	.ddr_busy(q1_busy), .ddr_dout(q1_dout), .ddr_dout_ready(q1_dout_ready)
);

mst_port_reg port1
(
	.clk(clk),
	.m_addr(q1_addr), .m_burst(q1_burst), .m_rd(q1_rd), .m_we(q1_we), .m_din(q1_din), .m_be(q1_be),
	.m_busy(q1_busy), .m_dout(q1_dout), .m_dout_ready(q1_dout_ready),
	.ddr_addr(ddr_addr), .ddr_burst(ddr_burst), .ddr_rd(ddr_rd), .ddr_we(ddr_we), .ddr_din(ddr_din), .ddr_be(ddr_be),
	.ddr_busy(ddr_busy), .ddr_dout(ddr_dout), .ddr_dout_ready(ddr_dout_ready)
);

mst_rast_arb #(.A_MAX(7)) arb2
(
	.clk(clk),
	.a_addr(a2_addr), .a_burst(a2_burst), .a_rd(a2_rd), .a_we(1'b0), .a_din(64'd0), .a_be(8'hFF),
	.a_busy(a2_busy), .a_dout_ready(a2_dout_ready),
	.b_addr(r2_addr), .b_burst(r2_burst), .b_rd(r2_rd), .b_we(1'b0), .b_din(64'd0), .b_be(8'hFF),
	.b_busy(r2_busy), .b_dout_ready(r2_dout_ready), .dout(x2_dout), .b_pace(r_pace), .b_stop(stop2),
	.ddr_addr(q2_addr), .ddr_burst(q2_burst), .ddr_rd(q2_rd), .ddr_we(ddr2_we_unused), .ddr_din(ddr2_din_unused),
	.ddr_be(ddr2_be_unused), .ddr_busy(q2_busy), .ddr_dout(q2_dout), .ddr_dout_ready(q2_dout_ready)
);

wire        p2_we_unused;
wire [63:0] p2_din_unused;
wire  [7:0] p2_be_unused;

mst_port_reg port2
(
	.clk(clk),
	.m_addr(q2_addr), .m_burst(q2_burst), .m_rd(q2_rd), .m_we(1'b0), .m_din(64'd0), .m_be(8'hFF),
	.m_busy(q2_busy), .m_dout(q2_dout), .m_dout_ready(q2_dout_ready),
	.ddr_addr(ddr2_addr), .ddr_burst(ddr2_burst), .ddr_rd(ddr2_rd), .ddr_we(p2_we_unused), .ddr_din(p2_din_unused),
	.ddr_be(p2_be_unused), .ddr_busy(ddr2_busy), .ddr_dout(ddr2_dout), .ddr_dout_ready(ddr2_dout_ready)
);

mst_raster raster
(
	.clk(clk), .reset(reset), .clr_done(clr_done),
	.m1_addr(r1_addr), .m1_burst(r1_burst), .m1_rd(r1_rd), .m1_we(r1_we), .m1_din(r1_din), .m1_be(r1_be),
	.m1_busy(r1_busy), .m1_dout(x1_dout), .m1_dout_ready(r1_dout_ready),
	.m2_addr(r2_addr), .m2_burst(r2_burst), .m2_rd(r2_rd),
	.m2_busy(r2_busy), .m2_dout(x2_dout), .m2_dout_ready(r2_dout_ready),
	.active(active), .pace(r_pace)
);

endmodule
