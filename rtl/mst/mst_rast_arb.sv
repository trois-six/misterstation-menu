// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: a DDR port shared by its primary masters (A:
// the compositor's chain) and the rasterizer (B), which only takes what A
// leaves. One instance on each of the core's two ports, between the other
// arbiters and the port: on ram1 after mst_ddr_arb (the compositor and the
// DDR3 clear), on ram2 after mst_ram2_arb (ALSA and the picture layers).
// A third one, without pacing, shares ram2 between the rasterizer's own
// two readers (mst_raster).
//
//   * B's command goes on the port only when A presents nothing, outside
//     A's write bursts, and the pacer is 0. The pacer is loaded at every
//     accepted read burst (A's or B's) with 1.25 clocks a beat, and after
//     the last beat of B's write burst with 0.25 clocks a beat: B never
//     follows a burst sooner than the 853 MB/s cap of the core's fetchers
//     allows (PACE = 0 removes it, for measurements);
//   * B's own rate cap (b_pace, the control block's flags[15:8]):
//     with b_pace = n != 0, each of B's bursts (a read's
//     command, a write's first beat) adds its beats to a debt paid back
//     4 / n a clock; B is granted only once it is paid: on this port B
//     moves at most 4 / n beats a clock on average (4,267 / n MB/s; n <= 5
//     adds nothing to the pacer's cap), A unchanged. MiSTerStation sets it
//     while a full-size page is scanned out;
//   * B gets no new command while b_stop is set (the port's scanout less
//     than 2 lines ahead of the display, mst_compositor's tight1 /
//     tight2): with each of A's commands waiting behind one of B's bursts,
//     a fetcher short of lines would fall behind and a line come late;
//   * the routing FIFO's 16 entries: B is granted only while its bursts
//     in flight leave room for one more and A_MAX of A's (on ram2 the
//     rasterizer's fetcher 2 and its AFFINE tiles keep up to 12 in flight,
//     the background's, layer 2's and ALSA's up to 7: an overflow would
//     route beats to the wrong master);
//   * A is never paced by B and keeps the port whenever it presents a
//     command: it waits for one of B's commands at most (a read burst's
//     command, or a write burst of up to 64 beats);
//   * a command presented to the port is never withdrawn, and a write
//     burst is never split: the grant changes only when the owner presents
//     nothing outside a write burst, or its command (a burst's last beat)
//     is accepted in that cycle.
//
// Read data comes back in order: a FIFO of the accepted read bursts (owner
// and beats) routes each beat, a clock later, with the data (dout). A's
// masters see their own beats only (mst_ddr_arb and mst_ram2_arb count
// them), exactly as without B.
//
// Without B's requests nothing changes for A: its commands pass through
// and every read beat is A's.
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_rast_arb #(
	parameter PACE = 1,
	// A's read bursts in flight at most (the compositor's line fetcher and
	// its table, status and palette reads on ram1; the background's and
	// layer 2's 3 each and ALSA's on ram2): B gets the port only while its
	// own bursts in flight leave the routing FIFO room for one more and
	// all of A's
	parameter A_MAX = 8
)
(
	input             clk,

	// master A: the port's primary masters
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
	input       [7:0] b_pace,       // B's rate cap: 0 none, n: 4 / n beats a clock (static over a frame)
	input             b_stop,       // no new command for B (the scanout is short of lines)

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
reg [4:0] b_n = 0;       // B's read bursts in flight (accepted, not all landed)

wire a_req = a_rd | a_we;
wire b_req = b_rd | b_we;

wire wnone = (wleft == 8'd0);
wire wacc  = ddr_we & ~ddr_busy;
wire wlast = wnone ? (ddr_burst <= 8'd1) : (wleft == 8'd1);
wire done  = ~ddr_busy & (ddr_rd | (ddr_we & wlast));
wire racc  = ddr_rd & ~ddr_busy;

reg  [7:0] b_wbeats = 0;                         // B's write burst length, for the pacer

// B's rate cap: the beats B owes (loaded a clock after its burst, B held
// meanwhile), paid back one each time the accumulator passes b_pace in
// steps of 4; B granted only from a registered "paid"
reg        dl_v = 0;
reg  [7:0] dl_b = 0;
reg  [8:0] debt = 0;
reg  [7:0] dacc = 0;
reg        b_hold = 0;
wire [8:0] dsum   = {1'b0, dacc} + 9'd4;
wire       tick   = (debt != 9'd0) && (dsum >= {1'b0, b_pace});
wire [8:0] debt_n = debt + (dl_v ? {1'b0, dl_b} : 9'd0) - (tick ? 9'd1 : 9'd0);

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
		if(!a_req && wnone && b_req && ((pacer == 8'd0 && !pv_r) || !PACE) && !b_hold && !dl_v && !b_stop
		   && b_n <= 5'd15 - A_MAX[4:0]) sel_b <= 1;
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

	// B's rate cap
	dl_v <= 0;
	if(b_pace != 8'd0 && sel_b && (racc || (wacc && wnone))) begin dl_v <= 1; dl_b <= ddr_burst; end
	debt   <= debt_n;
	dacc   <= (debt == 9'd0) ? 8'd0 : tick ? dsum[7:0] - b_pace : dsum[7:0];
	b_hold <= (debt_n != 9'd0);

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
	b_n  <= b_n + ((racc && sel_b) ? 5'd1 : 5'd0) - ((pop && head_b) ? 5'd1 : 5'd0);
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
