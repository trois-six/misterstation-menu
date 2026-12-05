// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: one of the rasterizer's two texture row
// fetchers (ABI 1.7-draft, P0), a 64-bit Avalon read master on one port
// (behind mst_rast_arb).
//
// A request is a texture row: the row cache's slot it goes to, its first
// 8-byte word and its words (1 - 1,024). The fetcher reads it in bursts of
// up to 64 beats, at most 4 bursts in flight (mst_rast_arb's routing FIFO
// is 16 deep: the port's other masters keep at most 7), and writes each
// beat into the slot (beat k: positions 2k and 2k + 1 of the slot's even
// and odd banks), then reports the slot done. It takes the next row as
// soon as the current one's bursts are all on the port (up to 4 rows
// landing), so the port sees no gap between rows.
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_rast_fetch
(
	input             clk,
	input             reset,

	// a row to fetch: taken when req_ack (the clock req is high and the
	// fetcher can take it)
	input             req,
	input       [1:0] req_slot,
	input      [28:0] req_addr,
	input      [10:0] req_words,
	output            req_ack,
	output            req_ready,   // a request would be taken now

	// the port
	output reg [28:0] ddr_addr = 0,
	output reg  [7:0] ddr_burst = 0,
	output reg        ddr_rd = 0,
	input             ddr_busy,
	input      [63:0] ddr_dout,
	input             ddr_dout_ready,

	// the row cache's write port
	output reg        cw_we = 0,
	output reg  [1:0] cw_slot = 0,
	output reg  [9:0] cw_addr = 0,
	output reg [63:0] cw_data = 0,

	// a slot whose row has landed (one clock)
	output reg        done = 0,
	output reg  [1:0] done_slot = 0,

	output            idle
);

// issuing
reg        iss = 0;            // a row is being issued
reg [10:0] left = 0;           // words of it not yet requested
reg  [2:0] bif = 0;            // bursts in flight

// the landing rows, oldest first
reg  [1:0] lr_slot[0:3];
reg [10:0] lr_words[0:3];
reg  [1:0] lr_w = 0, lr_r = 0;
reg  [2:0] lr_n = 0;
reg [10:0] lcnt = 0;           // words of the head row landed

// the bursts in flight, for bif
reg  [6:0] bl[0:3];
reg  [1:0] bl_w = 0, bl_r = 0;
reg  [6:0] bcnt = 0;

wire racc = ddr_rd && !ddr_busy;
wire [10:0] nb = (left > 11'd64) ? 11'd64 : left;
wire beat = ddr_dout_ready && lr_n != 3'd0;
wire row_end = beat && (lcnt + 1'd1 == lr_words[lr_r]);
wire burst_end = beat && (bcnt + 1'd1 == {1'b0, bl[bl_r]} || (bl[bl_r] == 7'd0 && bcnt == 7'd63));

assign req_ready = !iss && lr_n < 3'd4 && !reset;
assign req_ack = req && req_ready;
assign idle = !iss && lr_n == 3'd0 && !ddr_rd;

always @(posedge clk) begin
	cw_we <= 0;
	done  <= 0;

	// issue
	if(racc) begin
		ddr_rd   <= 0;
		ddr_addr <= ddr_addr + {21'd0, ddr_burst};
	end
	if(req_ack) begin
		iss      <= 1;
		left     <= req_words;
		ddr_addr <= req_addr;
		lr_slot[lr_w]  <= req_slot;
		lr_words[lr_w] <= req_words;
		lr_w <= lr_w + 1'd1;
	end
	else if(iss && (!ddr_rd || racc) && bif - (burst_end ? 3'd1 : 3'd0) + (racc ? 3'd1 : 3'd0) < 3'd4) begin
		if(left == 11'd0) iss <= 0;
		else begin
			ddr_rd    <= 1;
			ddr_burst <= nb[7:0];
			left      <= left - nb;
			bl[bl_w]  <= nb[6:0];   // 64 is 0
			bl_w      <= bl_w + 1'd1;
		end
	end

	bif <= bif + (racc ? 3'd1 : 3'd0) - (burst_end ? 3'd1 : 3'd0);

	// land
	if(beat) begin
		cw_we   <= 1;
		cw_slot <= lr_slot[lr_r];
		cw_addr <= lcnt[9:0];
		cw_data <= ddr_dout;
		if(row_end) begin
			lcnt      <= 0;
			lr_r      <= lr_r + 1'd1;
			done      <= 1;
			done_slot <= lr_slot[lr_r];
		end
		else lcnt <= lcnt + 1'd1;
		if(burst_end) begin
			bcnt <= 0;
			bl_r <= bl_r + 1'd1;
		end
		else bcnt <= bcnt + 1'd1;
	end
	lr_n <= lr_n + (req_ack ? 3'd1 : 3'd0) - (row_end ? 3'd1 : 3'd0);

	if(reset) begin
		iss <= 0; ddr_rd <= 0; bif <= 0; lr_w <= 0; lr_r <= 0; lr_n <= 0; lcnt <= 0;
		bl_w <= 0; bl_r <= 0; bcnt <= 0; left <= 0;
	end
end

endmodule
