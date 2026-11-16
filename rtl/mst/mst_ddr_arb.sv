// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: two masters on the core's DDRAM port (Avalon,
// waitrequest = busy). Master A (the compositor) has priority; master B
// (the DDR clearing) gets the port for one command when A presents none.
// Neither master may use multi-beat write bursts; only A reads, so all
// read data belongs to A. A command presented to the port is never
// withdrawn before it is accepted: the grant changes only when the owner
// presents nothing or its command is accepted in that cycle.
//
// An idle master B sees a free port (b_busy low): the menu's rtl/ddram.sv
// only samples a new request in a cycle where DDRAM_BUSY is low, so a busy
// held while it is idle would keep it from ever requesting (the official
// menu's DDR clearing would never run).
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_ddr_arb
(
	input             clk,

	input      [28:0] a_addr,
	input       [7:0] a_burst,
	input             a_rd,
	input             a_we,
	input      [63:0] a_din,
	input       [7:0] a_be,
	output            a_busy,

	input      [28:0] b_addr,
	input       [7:0] b_burst,
	input             b_rd,
	input             b_we,
	input      [63:0] b_din,
	input       [7:0] b_be,
	output            b_busy,

	output     [28:0] ddr_addr,
	output      [7:0] ddr_burst,
	output            ddr_rd,
	output            ddr_we,
	output     [63:0] ddr_din,
	output      [7:0] ddr_be,
	input             ddr_busy
);

reg sel_b = 0;

wire a_req = a_rd | a_we;
wire b_req = b_rd | b_we;

always @(posedge clk) begin
	if(!sel_b) begin
		if(!a_req && b_req) sel_b <= 1;
	end
	else begin
		if(!b_req || !ddr_busy) sel_b <= 0;
	end
end

assign ddr_addr  = sel_b ? b_addr  : a_addr;
assign ddr_burst = sel_b ? b_burst : a_burst;
assign ddr_rd    = sel_b ? b_rd    : a_rd;
assign ddr_we    = sel_b ? b_we    : a_we;
assign ddr_din   = sel_b ? b_din   : a_din;
assign ddr_be    = sel_b ? b_be    : a_be;

assign a_busy    = ddr_busy |  sel_b;
assign b_busy    = b_req & (ddr_busy | ~sel_b);

endmodule
