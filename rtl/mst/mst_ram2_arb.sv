// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: the second DDR3 port (the Template's f2sdram
// port ram2, 64-bit Avalon, in the core's memory clock), shared by ALSA
// and the compositor's picture layers (the background, layer 2).
//
// The Template gives ram2 to its ddr_svc, at the audio clock (24.576 MHz),
// for ALSA's ring buffer and the scaler's 8 bpp palette. Under
// MISTER_COMPOSITOR the scaler never shows Main's framebuffer (sys_top's
// FB_EN stays 0), so the palette is never read, and sys_top hands the port
// and ALSA's reads to the core instead: the port runs at the core's
// memory clock (133.33 MHz, 1.07 GB/s), and this module serves
//
//   * ALSA first: one 8-byte read per request (ALSA's own protocol: a
//     toggle and an address in the audio clock; the data and a one-clock
//     ready pulse back in that clock), about 24,000 a second. A request is
//     put on the port as soon as master B presents no command (or its
//     command is accepted): B's commands then wait while ALSA's is on the
//     port. Its data comes after the beats of B's bursts already accepted,
//     which the module counts: at most 3 bursts of 64 beats a fetcher,
//     under 4 us at the port's rate, against ALSA's 20.8 us a sample pair;
//   * master B, the picture layers' two fetchers (mst_l2_arb), with the
//     rest of the port: the read beats that are not ALSA's are B's.
//
// A command presented to the port is never withdrawn before it is
// accepted, as in mst_ddr_arb. Only reads go on this port.
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_ram2_arb
(
	input             clk,          // the port's clock

	// ALSA (the audio clock)
	input             clk_aud,
	input      [28:0] alsa_addr,    // word address, stable from its request
	input             alsa_req,     // toggles for each read
	output     [63:0] alsa_data,    // stable from its ready pulse to the next request
	output            alsa_ready,   // one audio clock per read

	// master B (clk): reads only
	input      [28:0] b_addr,
	input       [7:0] b_burst,
	input             b_rd,
	output            b_busy,
	output            b_dout_ready, // B's read beats (the data is ddr_dout)

	// the port
	output     [28:0] ddr_addr,
	output      [7:0] ddr_burst,
	output            ddr_rd,
	input             ddr_busy,
	input      [63:0] ddr_dout,
	input             ddr_dout_ready
);

// ALSA's request, synchronized; its address is stable by then (it changes
// with the request's toggle, which crosses in two more clocks)
(* altera_attribute = {"-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS"} *) reg [2:0] rq_s = 0;
reg        ack = 0;           // the toggle value served last
reg        sel = 0;           // ALSA's read is on the port
reg [28:0] a_addr = 0;
reg        a_wait = 0;        // ALSA's read accepted, its beat to come
reg  [9:0] b_pend = 0;        // B's read beats accepted, not returned
reg  [9:0] skip = 0;          // of them, before ALSA's beat
reg [11:0] quiet = 0;         // clocks without read data while waiting
reg        rdy_t = 0;
reg [63:0] a_data = 0;

assign alsa_data = a_data;

wire a_new  = rq_s[2] != ack;
wire a_beat = ddr_dout_ready && a_wait && skip == 10'd0;
wire b_acc  = !sel && b_rd && !ddr_busy;

assign ddr_addr     = sel ? a_addr : b_addr;
assign ddr_burst    = sel ? 8'd1   : b_burst;
assign ddr_rd       = sel | b_rd;
assign b_busy       = ddr_busy | sel;
assign b_dout_ready = ddr_dout_ready && !a_beat;

always @(posedge clk) begin
	rq_s <= {rq_s[1:0], alsa_req};

	if(!sel) begin
		// ALSA's turn: B presents nothing, or its command is accepted now
		if(a_new && !a_wait && (!b_rd || !ddr_busy)) begin
			sel    <= 1;
			ack    <= rq_s[2];
			a_addr <= alsa_addr;
		end
	end
	else if(!ddr_busy) begin
		// accepted: the beats in flight before it are B's, less the one
		// returning now
		sel    <= 0;
		a_wait <= 1;
		skip   <= b_pend - {9'd0, ddr_dout_ready};
	end

	if(a_wait && ddr_dout_ready) begin
		if(skip != 10'd0) skip <= skip - 1'd1;
		else begin
			a_wait    <= 0;
			a_data    <= ddr_dout;
			rdy_t     <= ~rdy_t;
		end
	end

	b_pend <= b_pend + (b_acc ? {2'b00, b_burst} : 10'd0) - {9'd0, b_dout_ready};

	// a read whose data never came (a reset of the port): after 30 us
	// without data, nothing is waited for any more
	if(ddr_dout_ready || (!a_wait && b_pend == 10'd0)) quiet <= 0;
	else if(!(&quiet)) quiet <= quiet + 1'd1;
	if(&quiet) begin
		a_wait <= 0;
		b_pend <= 0;
		skip   <= 0;
	end
end

// the ready pulse in the audio clock (alsa_data is stable since rdy_t
// toggled)
(* altera_attribute = {"-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS"} *) reg [2:0] rdy_s = 0;
always @(posedge clk_aud) rdy_s <= {rdy_s[1:0], rdy_t};
assign alsa_ready = rdy_s[2] ^ rdy_s[1];

endmodule
