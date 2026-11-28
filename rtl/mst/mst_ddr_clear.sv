// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: the DDR3 clear. Writes zeros over what the
// official menu clears for the cores that need clean memory,
// 0x24000000 - 0x3FFFFFFF (448 MiB), once, when the core is loaded: in
// write bursts of BURST beats (64-bit, all byte enables) on master B of
// mst_ddr_arb, behind the compositor's reads.
//
// Pace: a burst starts at least PERIOD clocks after the previous one
// started (32 beats every 40 clocks: at most 80 % of the port, 853 MB/s
// at 133.33 MHz, the compositor's own limit), and only when the
// compositor presents no command and waits for no read data (the
// arbiter): the clear fills the compositor's idle time. 448 MiB then take
// 1,835,008 bursts, 73.4 M clocks: 0.55 s with a free port.
//
// hold is the core's reset, synchronized to clk as the framework's
// f2sdram_safe_terminator synchronizes it (two registers). While it is
// set no burst starts; a burst under way is completed (the terminator
// completes it on the port with no byte enabled, so it may not have
// written), and a clear not done yet starts over from the beginning once
// hold is low. A hold seen after done changes nothing: Main holds the
// core in reset from its configuration until it has restarted, and
// asserts it again only to load another core.
//
// done: the whole range was written after the last hold. cycles: clocks
// from the first burst to done (restarts included), for the status block.
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_ddr_clear #(
	parameter [31:0] START  = 32'h24000000,   // byte addresses, multiples of BURST * 8
	parameter [31:0] END    = 32'h40000000,
	parameter        BURST  = 32,
	parameter        PERIOD = 40
)
(
	input             clk,
	input             hold,

	output reg        done = 0,
	output reg [31:0] cycles = 0,

	// master B of mst_ddr_arb (64-bit Avalon, in words of 8 bytes)
	output reg [28:0] ddr_addr = START[31:3],
	output      [7:0] ddr_burst,
	output reg        ddr_we = 0,
	output     [63:0] ddr_din,
	output      [7:0] ddr_be,
	input             ddr_busy
);

localparam [28:0] FIRST = START[31:3];
localparam [28:0] LAST  = END[31:3] - BURST;   // the last burst's first word

assign ddr_burst = BURST[7:0];
assign ddr_din   = 64'd0;
assign ddr_be    = 8'hFF;

reg       over    = 1;   // start from FIRST (at configuration, after a hold)
reg       started = 0;
reg       fin     = 0;   // the last burst was written: done unless a hold follows
reg [1:0] fin_t   = 0;
reg [7:0] beat    = 0;   // beats accepted in the burst under way
reg [7:0] pace    = 0;   // clocks since the burst under way started, or since a hold

always @(posedge clk) begin
	if(started && !done && ~&cycles) cycles <= cycles + 1'd1;

	// the hold reaches the terminator a clock earlier or later than here: a
	// burst ending within a clock of it may not have been written (done
	// waits 4 clocks after the last one), and no burst starts within PERIOD
	// clocks after it
	if(hold) pace <= 0;
	else if(pace != PERIOD[7:0]) pace <= pace + 1'd1;

	if(hold && !done) begin
		over <= 1;
		fin  <= 0;
	end
	else if(fin) begin
		fin_t <= fin_t + 1'd1;
		if(&fin_t) done <= 1;
	end

	if(ddr_we) begin
		if(!ddr_busy) begin
			beat <= beat + 1'd1;
			if(beat == BURST[7:0] - 1'd1) begin
				ddr_we <= 0;
				// after a hold during the burst, the clear starts over anyway
				if(!over && !hold) begin
					if(ddr_addr == LAST) begin
						fin   <= 1;
						fin_t <= 0;
					end
					else ddr_addr <= ddr_addr + BURST[28:0];
				end
			end
		end
	end
	else if(!hold && !done && !fin && pace == PERIOD[7:0]) begin
		if(over) begin
			ddr_addr <= FIRST;
			over     <= 0;
		end
		ddr_we  <= 1;
		beat    <= 0;
		pace    <= 1;
		started <= 1;
	end
end

endmodule
