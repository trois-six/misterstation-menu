// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: a port's primary master and the sprite fetcher
// (ABI 1.6). One instance on each of the core's two DDR ports: on ram1 the
// compositor's own master (table, status, UI, video), on ram2 the
// background's fetcher (behind mst_ram2_arb, which serves ALSA first).
//
// The sprite master B only takes what the primary master A leaves:
//
//   * B's command goes on the port only when A presents nothing and the
//     port's pacer is 0. The pacer is loaded at every accepted read burst,
//     A's or B's, with 1.25 clocks per beat (n + n / 4), as each fetcher
//     paces its own bursts: B never follows a burst sooner than the 853 MB/s
//     cap allows;
//   * after B's burst is accepted, A waits as long (a_pace_ok low for
//     n + n / 4 clocks): A's own pacing does not see B's bursts. So every
//     read burst on the port is followed by 1.25 clocks per beat without a
//     new line burst: the port stays under 4 beats per 5 clocks on
//     average, whatever both masters ask;
//   * once B's command is on the port it stays there until accepted (A's
//     waits, as for any busy port): a command presented to the port is
//     never withdrawn.
//
// Without B's requests nothing changes for A: its commands pass through,
// a_pace_ok stays high, and every read beat is A's.
//
// 1.7: chained. An instance may itself be the primary master of another
// one (layer 2's fetcher behind the background's, both the primary master
// of the second port's instance): pace_in is that outer instance's
// a_pace_ok. B then also waits for it, and a_pace_ok follows it, so the
// outer debts hold for both of the inner masters. Tied to 1 otherwise.
//
// B may withdraw a request that is not granted yet (b_gnt low): it was
// never on the port. If the grant comes in the same clock, the port sees
// no command from B while sel_b is set, and the grant ends at the port's
// next ready clock.
//
// Read data comes back in order: a FIFO of the accepted read bursts (owner
// and beats) routes each beat to its master. b_free tells the sprite
// fetcher that a command of B would go on the port now (a hint, registered:
// B may still have to wait if A starts presenting).
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_spr_arb
(
	input             clk,

	// master A: the port's primary master (reads, and writes on ram1)
	input      [28:0] a_addr,
	input       [7:0] a_burst,
	input             a_rd,
	input             a_we,
	input      [63:0] a_din,
	input       [7:0] a_be,
	output            a_busy,
	output            a_dout_ready,
	output            a_pace_ok,    // A may start a line burst (B's last burst paid for)
	input             pace_in,      // 1.7: the outer instance's a_pace_ok (1 when not chained)

	// master B: the sprite fetcher (reads)
	input      [28:0] b_addr,
	input       [7:0] b_burst,
	input             b_rd,
	output            b_busy,
	output            b_dout_ready,
	output            b_free,       // B's command would go on the port now
	output            b_gnt,        // B's command is on the port (until accepted)

	// the port
	output     [28:0] ddr_addr,
	output      [7:0] ddr_burst,
	output            ddr_rd,
	output            ddr_we,
	output     [63:0] ddr_din,
	output      [7:0] ddr_be,
	input             ddr_busy,
	input             ddr_dout_ready
);

reg       sel_b = 0;     // B's command is on the port
reg [7:0] pacer = 0;     // clocks before B may start (any read burst)
reg [7:0] sdebt = 0;     // clocks before A may start a line burst (B's bursts)
reg       free_r = 0;

// the accepted read bursts, oldest first: owner (1 = B) and beats (16:
// on the second port the background's, layer 2's and the sprites' 3 each
// may be in flight, 1.7)
// (in logic, the head's owner and length registered: the read data's
// routing off the FIFO's memory, a path that failed clk_mem with the
// rasterizer)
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
assign ddr_we    = sel_b ? 1'b0    : a_we;
assign ddr_din   = a_din;
assign ddr_be    = a_be;

assign a_busy       = ddr_busy | sel_b;
assign b_busy       = ddr_busy | ~sel_b;
assign a_dout_ready = ddr_dout_ready && !head_b;
assign b_dout_ready = ddr_dout_ready && head_b;
assign a_pace_ok    = (sdebt == 8'd0) && pace_in;
assign b_free       = free_r;
assign b_gnt        = sel_b;

always @(posedge clk) begin
	if(!sel_b) begin
		if(b_rd && !a_rd && !a_we && pacer == 8'd0 && pace_in) sel_b <= 1;
	end
	else if(!ddr_busy) sel_b <= 0;

	free_r <= !sel_b && !b_rd && !a_rd && !a_we && pacer <= 8'd1 && pace_in;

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
