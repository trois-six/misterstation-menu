// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: the DDR3 clear (rtl/mst/mst_ddr_clear.sv)
// through mst_ddr_arb, against an Avalon port model. Verilator (--binary).
//
// Four runs, each its own clear, arbiter and port:
//
//   full     the real range, 0x24000000 - 0x3FFFFFFF, the compositor
//            (master A) idle, the port never busy: every 8-byte word of
//            the range written exactly once with zeros (all byte enables,
//            32-beat bursts, nothing outside), done, and the time: 40
//            clocks a burst (80 % of the port), 0.55 s at 133.33 MHz
//   loaded   4 MiB, master A reading 64-beat bursts as the compositor
//            (at most 3 in flight, its data returned 70 % of the clocks,
//            idle one stretch of 1,000 clocks in four) and the port busy
//            30 % of the time: the range covered, the clear's bursts only
//            granted while A waits for no data, master A never waiting for
//            more than one of them (32 beats), every A command accepted,
//            no A command between the beats of a burst
//   hold     4 MiB, the core's reset (hold) pulsed at random times, during
//            bursts too: every burst keeps its 32 beats (never cut, as the
//            framework's f2sdram_safe_terminator needs), no burst starts
//            during a hold or within 40 clocks after it, the clear starts
//            over from the first word after each hold until it is done,
//            covers the range after the last hold, and a hold after done
//            writes nothing
//   no reset 4 MiB, the core's reset never asserted (low from the start,
//            as if Main never pulsed it): the clear runs from the first
//            clocks and covers the range in the expected time; run 0 has
//            the other load sequence, the reset held from power-up and
//            then released
//
// A clear that is done from the start (a done register powering up at 1)
// fails every run here; but Verilator applies every initial value, so the
// bitstream's power-up values are checked on the synthesis report
// (tools/check-kept.sh): Quartus, with the project's
// ALLOW_POWER_UP_DONT_CARE, ignores those of "output reg x = 0" port
// declarations, which removed the whole clear from the 2026-11-28 build.
//
// Copyright (C) 2026 MiSTerStation contributors

`timescale 1ns/1ps

module tb_ddr_clear;

localparam [31:0] FULL_START = 32'h24000000, FULL_END = 32'h40000000;
localparam [31:0] SMALL_END  = 32'h24400000;
localparam integer BURSTS    = (FULL_END - FULL_START) / 256;
localparam integer FULL_W    = (FULL_END - FULL_START) / 8;

reg clk = 0;
always #3.75 clk = ~clk;   // 133.33 MHz

genvar r;
wire        port_we[0:3], port_rd[0:3];
wire [28:0] port_addr[0:3];
wire [63:0] port_din[0:3];
wire  [7:0] port_be[0:3], port_burst[0:3];
reg   [3:0] port_busy = 0;
reg   [3:0] hold = 4'b0111;   // run 3: never held
wire  [3:0] done;
wire [31:0] cycles[0:3];
wire  [3:0] a_busy, a_rd;
wire  [3:0] b_we, b_busy;
wire [28:0] b_addr_w[0:3];

generate for(r = 0; r < 4; r = r + 1) begin : run
	wire [28:0] b_addr;
	assign b_addr_w[r] = b_addr;
	wire  [7:0] b_burst, b_be;
	wire [63:0] b_din;
	reg  [28:0] a_addr = 0;
	reg         a_rd_r = 0;
	assign a_rd[r] = a_rd_r;
	integer     a_out = 0;   // A's read beats still to come
	reg         dout_ready = 0;

	// the port returns A's read data 70 % of the clocks it has some
	always @(negedge clk) dout_ready <= a_out > 0 && ($urandom % 100) < 70;
	always @(posedge clk) begin
		if(a_rd_r && !port_busy[r] && port_rd[r]) a_out = a_out + 64;
		if(dout_ready) a_out = a_out - 1;
		if(port_we[r] && !port_busy[r] && !left[r] && a_out) bad(r, "a burst granted while A waits for data");
	end

	mst_ddr_clear #(.START(FULL_START), .END(r ? SMALL_END : FULL_END)) clr
	(
		.clk(clk), .hold(hold[r]), .done(done[r]), .cycles(cycles[r]),
		.ddr_addr(b_addr), .ddr_burst(b_burst), .ddr_we(b_we[r]), .ddr_din(b_din), .ddr_be(b_be), .ddr_busy(b_busy[r])
	);

	mst_ddr_arb arb
	(
		.clk(clk),
		.a_addr(a_addr), .a_burst(8'd64), .a_rd(a_rd[r]), .a_we(1'b0), .a_din(64'd0), .a_be(8'hFF), .a_busy(a_busy[r]),
		.b_addr(b_addr), .b_burst(b_burst), .b_rd(1'b0), .b_we(b_we[r]), .b_din(b_din), .b_be(b_be), .b_busy(b_busy[r]),
		.ddr_addr(port_addr[r]), .ddr_burst(port_burst[r]), .ddr_rd(port_rd[r]), .ddr_we(port_we[r]),
		.ddr_din(port_din[r]), .ddr_be(port_be[r]), .ddr_busy(port_busy[r]), .ddr_dout_ready(dout_ready)
	);

	// master A: Avalon reads (held until accepted), in the loaded run
	always @(posedge clk) begin
		if(a_rd_r && !a_busy[r]) begin
			a_rd_r <= 0;
			a_addr <= a_addr + 29'd64;
		end
		else if(!a_rd_r && r == 1 && ($time / 7500) % 4 != 3 && a_out <= 128 && ($urandom % 100) < 60) a_rd_r <= 1;
	end
end endgenerate

// the port: random waitrequest in the loaded and hold runs
always @(negedge clk) port_busy <= {1'b0, ($urandom % 100) < 20, ($urandom % 100) < 30, 1'b0};

// ------------------------------------------------------------ port checks

reg  [63:0] seen [0:FULL_W/64-1];   // words of the range written (full run)
integer     errors = 0;
integer     words[0:3], bursts[0:3], left[0:3], a_cmds[0:3], a_acc[0:3];
reg  [28:0] waddr[0:3];
integer     a_wait = 0, a_wait_max = 0, a_wait_beats = 0, a_wait_beats_max = 0;
integer     since_hold[0:3];
reg         restart[0:3];           // the next burst must start at the first word
reg   [3:0] b_we_d = 0;             // the clear's write request, a clock ago
reg   [3:0] start_ok = 0;           // a burst may start at this clock (no hold, 40 clocks after one)
integer     cov_from_hold = 0;      // hold run: words written since its last restart
reg  [28:0] next_w;                 // hold run: the next burst expected (contiguous)

integer i;
initial begin
	for(i = 0; i < FULL_W / 64; i = i + 1) seen[i] = 0;
	for(i = 0; i < 4; i = i + 1) begin
		words[i] = 0; bursts[i] = 0; left[i] = 0; a_cmds[i] = 0; a_acc[i] = 0; since_hold[i] = 1000;
		restart[i] = 1;
	end
end

task automatic bad(input integer k, input string msg);
	errors = errors + 1;
	if(errors < 20) $display("run %0d: %s (addr %h burst %0d be %h din %h)", k, msg, port_addr[k], port_burst[k],
	                         port_be[k], port_din[k]);
endtask

always @(posedge clk) begin : check
	integer k;
	reg [28:0] w;
	for(k = 0; k < 4; k = k + 1) begin
		since_hold[k] = hold[k] ? 0 : since_hold[k] + 1;
		// a burst the clear decided at the previous clock (its request rose)
		if(b_we[k] && !b_we_d[k]) begin
			if(!start_ok[k]) bad(k, "burst started during a hold or within 40 clocks after it");
			if(restart[k] && b_addr_w[k] != FULL_START[31:3]) bad(k, "after a hold, the clear did not start over");
			if(k == 2) begin
				if(restart[k]) cov_from_hold = 0;
				else if(b_addr_w[k] != next_w) bad(k, "bursts not contiguous");
				next_w = b_addr_w[k] + 29'd32;
			end
			restart[k] = 0;
		end
		b_we_d[k] = b_we[k];
		start_ok[k] = !hold[k] && since_hold[k] > 40;
		if(a_rd[k] && !port_busy[k] && port_rd[k]) a_acc[k] = a_acc[k] + 1;
		if(port_rd[k] && left[k]) bad(k, "a read between the beats of a burst");
		if(port_we[k] && !port_busy[k]) begin
			if(!left[k]) begin
				// a burst's first beat
				if(port_burst[k] != 8'd32 || port_addr[k][4:0] != 0) bad(k, "burst shape");
				waddr[k] = port_addr[k];
				left[k] = 32;
				bursts[k] = bursts[k] + 1;
			end
			w = waddr[k];
			if(port_din[k] != 0 || port_be[k] != 8'hFF) bad(k, "not a full zero write");
			if({w, 3'b000} < FULL_START || {w, 3'b000} >= (k ? SMALL_END : FULL_END)) bad(k, "write outside the range");
			if(k == 0) begin
				if(seen[(w - FULL_START[31:3]) / 64][(w - FULL_START[31:3]) % 64]) bad(k, "word written twice");
				seen[(w - FULL_START[31:3]) / 64][(w - FULL_START[31:3]) % 64] = 1;
			end
			if(k == 2) cov_from_hold = cov_from_hold + 1;
			words[k] = words[k] + 1;
			waddr[k] = waddr[k] + 1;
			left[k] = left[k] - 1;
		end
		if(hold[k] && !done[k]) restart[k] = 1;
	end
	// master A's wait for the port in the loaded run (while presenting a read)
	// and the clear's beats accepted meanwhile
	if(a_rd[1] && a_busy[1]) begin
		a_wait = a_wait + 1;
		if(a_wait > a_wait_max) a_wait_max = a_wait;
		if(port_we[1] && !port_busy[1]) a_wait_beats = a_wait_beats + 1;
		if(a_wait_beats > a_wait_beats_max) a_wait_beats_max = a_wait_beats;
	end
	else begin
		a_wait = 0;
		a_wait_beats = 0;
	end
end

// ------------------------------------------------------------ the runs

longint t_full, t_small;
integer holds = 0, bursts_at_done, k2;

initial begin
	repeat(10) @(negedge clk);
	hold = 4'b0100;           // run 0 and 1 start, run 2 later
	// run 2: holds at random times until a quarter of the way in, then
	// let it finish
	fork
		begin : hold_run
			repeat(100) @(negedge clk);
			hold[2] = 0;
			while(holds < 12) begin
				repeat(200 + $urandom % 3000) @(negedge clk);
				hold[2] = 1;
				holds = holds + 1;
				repeat(1 + $urandom % 60) @(negedge clk);
				hold[2] = 0;
			end
		end
	join_none
	wait(done[1]);
	t_small = $time;
	wait(done[2]);
	bursts_at_done = bursts[2];
	// a hold after done: nothing more
	repeat(50) @(negedge clk);
	hold[2] = 1;
	repeat(50) @(negedge clk);
	hold[2] = 0;
	repeat(500) @(posedge clk);
	if(bursts[2] != bursts_at_done || !done[2]) begin
		errors = errors + 1;
		$display("hold run: wrote after done, or done cleared by a hold");
	end
	wait(done[0]);
	t_full = cycles[0];
	repeat(200) @(posedge clk);

	k2 = 0;
	for(i = 0; i < FULL_W / 64; i = i + 1) if(seen[i] != '1) k2 = k2 + 1;
	$display("full: %0d words in %0d bursts, %0d blocks of 64 words not covered, %0d clocks (%.4f s at 133.33 MHz; %0d expected)",
	         words[0], bursts[0], k2, t_full, t_full / 133.333333e6, BURSTS * 40);
	if(words[0] != FULL_W || bursts[0] != BURSTS || k2 || t_full < BURSTS * 40 - 40 || t_full > BURSTS * 40 + 100)
		begin errors = errors + 1; $display("full: FAIL"); end
	$display("loaded: %0d words, done after %0d clocks; master A %0d reads accepted, longest wait %0d clocks, with %0d of the clear's beats",
	         words[1], cycles[1], a_acc[1], a_wait_max, a_wait_beats_max);
	if(words[1] != (SMALL_END - FULL_START) / 8 || a_wait_beats_max > 32 || a_acc[1] < 1000)
		begin errors = errors + 1; $display("loaded: FAIL"); end
	$display("hold: %0d holds, %0d words written in all, %0d after the last restart, done after %0d clocks",
	         holds, words[2], cov_from_hold, cycles[2]);
	if(cov_from_hold != (SMALL_END - FULL_START) / 8 || words[2] <= cov_from_hold || holds < 12)
		begin errors = errors + 1; $display("hold: FAIL"); end
	wait(done[3]);
	$display("no reset: %0d words in %0d bursts, done after %0d clocks", words[3], bursts[3], cycles[3]);
	if(words[3] != (SMALL_END - FULL_START) / 8 || bursts[3] != (SMALL_END - FULL_START) / 256 ||
	   cycles[3] < bursts[3] * 40 - 40 || cycles[3] > bursts[3] * 40 + 100)
		begin errors = errors + 1; $display("no reset: FAIL"); end
	$display("%s", errors ? "FAILED" : "PASSED");
	$finish;
end

// leftover beats of the burst under way when a run ends must be 0 (a cut
// burst would leave the port waiting for beats)
final for(i = 0; i < 4; i = i + 1) if(left[i]) $display("run %0d: a burst cut after %0d beats", i, 32 - left[i]);

endmodule
