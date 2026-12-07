// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: a DDR port shared by its primary masters (A:
// the compositor's chain, unchanged) and the rasterizer (B), which only
// takes what A leaves (ABI 1.7-draft, the rasterizer's prototype P0).
// One instance on each of the core's two ports, between the existing
// arbiters and the port: on ram1 after mst_ddr_arb (the compositor and the
// DDR3 clear), on ram2 after mst_ram2_arb (ALSA and the background).
//
//   * B's command goes on the port only when A presents nothing, outside
//     A's write bursts, and the pacer is 0. The pacer is loaded at every
//     accepted read burst (A's or B's) with 1.25 clocks a beat, and after
//     the last beat of B's write burst with 0.25 clocks a beat: B never
//     follows a burst sooner than the 853 MB/s cap of the core's fetchers
//     allows (PACE = 0 removes it, for measurements);
//   * A is never paced by B and keeps the port whenever it presents a
//     command: it waits for one of B's commands at most (a read burst's
//     command, or a write burst of up to 64 beats);
//   * a command presented to the port is never withdrawn, and a write
//     burst is never split: the grant changes only when the owner presents
//     nothing outside a write burst, or its command (a burst's last beat)
//     is accepted in that cycle.
//
// Read data comes back in order: a FIFO of the accepted read bursts (owner
// and beats) routes each beat, a clock later, with the data (dout). A's masters see their own beats only
// (mst_ddr_arb and mst_ram2_arb count them), exactly as without B.
//
// Without B's requests nothing changes for A: its commands pass through
// and every read beat is A's.
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_rast_arb #(
	parameter PACE = 1
)
(
	input             clk,

	// master A: the port's existing masters
	input      [28:0] a_addr,
	input       [7:0] a_burst,
	input             a_rd,
	input             a_we,
	input      [63:0] a_din,
	input       [7:0] a_be,
	output            a_busy,
	output reg        a_dout_ready = 0,

	// master B: the rasterizer
	input      [28:0] b_addr,
	input       [7:0] b_burst,
	input             b_rd,
	input             b_we,
	input      [63:0] b_din,
	input       [7:0] b_be,
	output            b_busy,
	output reg        b_dout_ready = 0,
	output reg [63:0] dout = 0,     // the read data, for both, a clock after the port's

	// the port
	output     [28:0] ddr_addr,
	output      [7:0] ddr_burst,
	output            ddr_rd,
	output            ddr_we,
	output     [63:0] ddr_din,
	output      [7:0] ddr_be,
	input             ddr_busy,
	input      [63:0] ddr_dout,
	input             ddr_dout_ready
);

reg       sel_b = 0;
reg [7:0] wleft = 0;     // beats still to come in the owner's write burst
reg [7:0] pacer = 0;
reg       pv_r = 0;      // a pacer load pending: its value
reg [7:0] pl_r = 0;

// the accepted read bursts, oldest first: owner (1 = B) and beats
(* ramstyle = "logic" *) reg       of_own[0:15];
(* ramstyle = "logic" *) reg [7:0] of_beats[0:15];
reg [3:0] of_w = 0, of_r = 0;
reg [4:0] of_n = 0;
reg [7:0] of_cnt = 0;

wire a_req = a_rd | a_we;
wire b_req = b_rd | b_we;

wire wnone = (wleft == 8'd0);
wire wacc  = ddr_we & ~ddr_busy;
wire wlast = wnone ? (ddr_burst <= 8'd1) : (wleft == 8'd1);
wire done  = ~ddr_busy & (ddr_rd | (ddr_we & wlast));
wire racc  = ddr_rd & ~ddr_busy;

reg  [7:0] b_wbeats = 0;                         // B's write burst length, for the pacer

// the head burst's owner and length, registered, and the read data and
// its routing registered too: the masters see the port's data a clock
// later, off the FIFO's paths
reg  head_b = 0;
reg  [7:0] head_beats = 0;
wire head_last = (of_cnt + 1'd1 == head_beats);
wire pop = ddr_dout_ready && of_n != 5'd0 && head_last;
wire [4:0] of_n_next = of_n + (racc ? 5'd1 : 5'd0) - (pop ? 5'd1 : 5'd0);

assign ddr_addr  = sel_b ? b_addr  : a_addr;
assign ddr_burst = sel_b ? b_burst : a_burst;
assign ddr_rd    = sel_b ? b_rd    : a_rd;
assign ddr_we    = sel_b ? b_we    : a_we;
assign ddr_din   = sel_b ? b_din   : a_din;
assign ddr_be    = sel_b ? b_be    : a_be;

assign a_busy       = ddr_busy | sel_b;
assign b_busy       = ddr_busy | ~sel_b;

always @(posedge clk) begin
	if(wacc) wleft <= wnone ? ((ddr_burst == 8'd0) ? 8'd0 : ddr_burst - 8'd1) : wleft - 8'd1;
	if(wacc && wnone && sel_b) b_wbeats <= ddr_burst;

	if(!sel_b) begin
		if(!a_req && wnone && b_req && ((pacer == 8'd0 && !pv_r) || !PACE)) sel_b <= 1;
	end
	else begin
		if(done || (!b_req && wnone)) sel_b <= 0;
	end

	// the pacer loaded a clock after the burst (off the port's acceptance
	// path), one less, B held meanwhile: the same spacing
	pv_r <= 0;
	if(racc) begin pv_r <= 1; pl_r <= ddr_burst + {2'b00, ddr_burst[7:2]}; end
	else if(sel_b && done && ddr_we) begin pv_r <= 1; pl_r <= (wnone ? ddr_burst : b_wbeats) >> 2; end
	if(pv_r) pacer <= (pl_r == 8'd0) ? 8'd0 : pl_r - 1'd1;
	else if(pacer != 8'd0) pacer <= pacer - 1'd1;

	if(racc) begin
		of_own[of_w]   <= sel_b;
		of_beats[of_w] <= ddr_burst;
		of_w           <= of_w + 1'd1;
	end
	if(ddr_dout_ready && of_n != 5'd0) begin
		if(head_last) begin
			of_cnt <= 0;
			of_r   <= of_r + 1'd1;
		end
		else of_cnt <= of_cnt + 1'd1;
	end
	of_n <= of_n_next;
	// (a burst accepted into an empty FIFO is its head a clock later: its
	// data comes back clocks after that)
	if(pop) begin
		head_b     <= of_own[of_r + 4'd1];
		head_beats <= of_beats[of_r + 4'd1];
	end
	else begin
		head_b     <= of_own[of_r];
		head_beats <= of_beats[of_r];
	end
	a_dout_ready <= ddr_dout_ready && !head_b;
	b_dout_ready <= ddr_dout_ready && head_b;
	dout <= ddr_dout;
end

endmodule
