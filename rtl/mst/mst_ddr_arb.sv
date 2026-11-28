// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: two masters on the core's DDRAM port (Avalon,
// waitrequest = busy). Master A (the compositor) has priority; master B
// (the DDR clear) gets the port only when A presents no command and has
// no read data still to come (a_pend), for one command: a read, a
// single-beat write or a whole write burst. So B only fills A's idle time
// (the vertical blank, lines fetched ahead), and a command of A waits for
// one of B's commands at most, at a time when it had nothing in flight.
// Only A reads, so all read data belongs to A. A command presented to the port
// is never withdrawn before it is accepted, and a write burst is never
// split: the grant changes only when the owner presents nothing outside a
// write burst, or its command (a burst's last beat) is accepted in that
// cycle.
//
// The beats of a write burst are counted on the port (wleft: beats still
// to come after the accepted ones); the owner may leave gaps between them
// (write low), the grant stays.
//
// An idle master B sees a free port (b_busy low): the official menu's
// rtl/ddram.sv only samples a new request in a cycle where DDRAM_BUSY is
// low, so a busy held while it is idle would keep such a master from ever
// requesting.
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
	input             ddr_busy,
	input             ddr_dout_ready
);

reg       sel_b = 0;
reg [7:0] wleft = 0;   // beats still to come in the owner's write burst
reg [9:0] a_pend = 0;  // read beats A still waits for
reg [11:0] a_quiet = 0; // clocks without read data while a_pend is set

wire a_req = a_rd | a_we;
wire b_req = b_rd | b_we;

// outside a write burst; a write beat accepted, and whether it ends its
// command
wire wnone = (wleft == 8'd0);
wire wacc  = ddr_we & ~ddr_busy;
wire wlast = wnone ? (ddr_burst <= 8'd1) : (wleft == 8'd1);
wire done  = ~ddr_busy & (ddr_rd | (ddr_we & wlast));

// A's read accepted (all reads are A's)
wire racc  = ddr_rd & ~ddr_busy;

always @(posedge clk) begin
	// a_pend only orders the masters (all read data goes to A whatever it
	// says): it never goes below zero, and is dropped when no data came
	// for 4,096 clocks (30 us; read latencies are tens of clocks), so a
	// read whose data never came (a reset of the port) cannot keep B out
	if(ddr_dout_ready || a_pend == 10'd0) a_quiet <= 0;
	else if(!(&a_quiet)) a_quiet <= a_quiet + 1'd1;

	if(&a_quiet) a_pend <= racc ? {2'b00, ddr_burst} : 10'd0;
	else a_pend <= a_pend + (racc ? {2'b00, ddr_burst} : 10'd0) - {9'd0, ddr_dout_ready && a_pend != 10'd0};

	if(wacc) wleft <= wnone ? ((ddr_burst == 8'd0) ? 8'd0 : ddr_burst - 8'd1) : wleft - 8'd1;

	if(!sel_b) begin
		if(!a_req && a_pend == 10'd0 && wnone && b_req) sel_b <= 1;
	end
	else begin
		if(done || (!b_req && wnone)) sel_b <= 0;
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
