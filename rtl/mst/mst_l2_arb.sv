// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: the picture layers' two fetchers on the second
// DDR port (behind mst_ram2_arb, which serves ALSA first): master A, the
// background's, and master B, layer 2's (two mst_bg_fetch), both read
// only.
//
// B only takes what A leaves:
//
//   * B's command goes on the port only when A presents nothing and the
//     port's pacer is 0. The pacer is loaded at every accepted burst, A's
//     or B's, with 1.25 clocks per beat (n + n / 4), as each fetcher paces
//     its own bursts: B never follows a burst sooner than the 853 MB/s cap
//     allows;
//   * after B's burst is accepted, A waits as long (a_pace_ok low for
//     n + n / 4 clocks): A's own pacing does not see B's bursts. So every
//     burst on the port is followed by 1.25 clocks per beat without a new
//     line burst: the port stays under 4 beats per 5 clocks on average,
//     whatever both masters ask;
//   * once B's command is on the port it stays there until accepted (A's
//     waits, as for any busy port): a command presented to the port is
//     never withdrawn.
//
// Without B's requests nothing changes for A: its commands pass through,
// a_pace_ok stays high, and every read beat is A's.
//
// Read data comes back in order: a FIFO of the accepted bursts (owner and
// beats) routes each beat to its master.
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_l2_arb
(
	input             clk,

	// master A: the background's fetcher
	input      [28:0] a_addr,
	input       [7:0] a_burst,
	input             a_rd,
	output            a_busy,
	output            a_dout_ready,
	output            a_pace_ok,    // A may start a line burst (B's last burst paid for)

	// master B: layer 2's fetcher
	input      [28:0] b_addr,
	input       [7:0] b_burst,
	input             b_rd,
	output            b_busy,
	output            b_dout_ready,

	// the port
	output     [28:0] ddr_addr,
	output      [7:0] ddr_burst,
	output            ddr_rd,
	input             ddr_busy,
	input             ddr_dout_ready
);

reg       sel_b = 0;     // B's command is on the port
reg [7:0] pacer = 0;     // clocks before B may start (any burst)
reg [7:0] sdebt = 0;     // clocks before A may start a line burst (B's bursts)

// the accepted bursts, oldest first: owner (1 = B) and beats (16: more
// than both fetchers' 3 in flight)
// (in logic, the head's owner and length registered: the read data's
// routing from the FIFO's memory is too long a path for clk_mem)
(* ramstyle = "logic" *) reg       of_own[0:15];
(* ramstyle = "logic" *) reg [7:0] of_beats[0:15];
reg [3:0] of_w = 0, of_r = 0;
reg [4:0] of_n = 0;
reg [7:0] of_cnt = 0;    // beats of the head burst already returned

wire racc = ddr_rd && !ddr_busy;
wire [7:0] pace = ddr_burst + {2'b00, ddr_burst[7:2]};
reg  head_b = 0;
reg  [7:0] head_beats = 0;
wire head_last = (of_cnt + 1'd1 == head_beats);
wire pop = ddr_dout_ready && of_n != 5'd0 && head_last;
wire [4:0] of_n_next = of_n + (racc ? 5'd1 : 5'd0) - (pop ? 5'd1 : 5'd0);

assign ddr_addr  = sel_b ? b_addr  : a_addr;
assign ddr_burst = sel_b ? b_burst : a_burst;
assign ddr_rd    = sel_b ? b_rd    : a_rd;

assign a_busy       = ddr_busy | sel_b;
assign b_busy       = ddr_busy | ~sel_b;
assign a_dout_ready = ddr_dout_ready && !head_b;
assign b_dout_ready = ddr_dout_ready && head_b;
assign a_pace_ok    = (sdebt == 8'd0);

always @(posedge clk) begin
	if(!sel_b) begin
		if(b_rd && !a_rd && pacer == 8'd0) sel_b <= 1;
	end
	else if(!ddr_busy) sel_b <= 0;

	if(racc) pacer <= pace;
	else if(pacer != 8'd0) pacer <= pacer - 1'd1;

	if(racc && sel_b) sdebt <= pace;
	else if(sdebt != 8'd0) sdebt <= sdebt - 1'd1;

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
end

endmodule
