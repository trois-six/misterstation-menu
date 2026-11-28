// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: Icarus Verilog testbench of mst_ddr_arb.
//
// Two random masters that follow the Avalon rules (a command is held until
// accepted) against a slave with random waitrequest: A reads (64-beat
// bursts) and writes single words, as the compositor; B writes bursts of 1
// to 32 beats, sometimes with gaps between the beats (write low), as the
// DDR3 clear (32-beat bursts). Checks that the port never withdraws or
// changes a command before accepting it, that every command and every beat
// of each master is accepted exactly once, in order, that a write burst is
// never split (no command of the other master between its beats), and
// that master B only gets the port while A presents nothing and has no
// read data to come (the slave returns each read's 64 beats at random
// times after it).
//
// Copyright (C) 2026 MiSTerStation contributors

`timescale 1ns/1ps

module tb_ddr_arb;

reg clk = 0;
always #3.333 clk = ~clk;

reg  [28:0] a_addr = 0, b_addr = 0;
reg         a_rd = 0, a_we = 0, b_we = 0;
reg   [7:0] b_burst = 1;
reg  [63:0] b_din = 0;
wire        a_busy, b_busy;
wire [28:0] ddr_addr;
wire  [7:0] ddr_burst, ddr_be;
wire        ddr_rd, ddr_we;
wire [63:0] ddr_din;
reg         ddr_busy = 1;
reg         ddr_dout_ready = 0;
integer     a_out = 0;   // read beats A waits for

mst_ddr_arb dut
(
	.clk(clk),
	.a_addr(a_addr), .a_burst(a_we ? 8'd1 : 8'd64), .a_rd(a_rd), .a_we(a_we), .a_din(64'd1), .a_be(8'hFF), .a_busy(a_busy),
	.b_addr(b_addr), .b_burst(b_burst), .b_rd(1'b0), .b_we(b_we), .b_din(b_din), .b_be(8'h0F), .b_busy(b_busy),
	.ddr_addr(ddr_addr), .ddr_burst(ddr_burst), .ddr_rd(ddr_rd), .ddr_we(ddr_we),
	.ddr_din(ddr_din), .ddr_be(ddr_be), .ddr_busy(ddr_busy), .ddr_dout_ready(ddr_dout_ready)
);

integer errors = 0;
integer a_sent = 0, b_sent = 0, a_got = 0, b_got = 0, b_beats = 0, b_long = 0;
reg  [28:0] a_next = 0, b_next = 29'h1000000;
integer port_left = 0;   // beats still to come in the port's write burst
reg     port_b = 0;      // that burst is B's
integer b_beat_next = 0; // B's next beat within its burst
reg     p_sel = 0, p_areq = 0;   // the grant and A's request a clock ago
integer p_aout = 0;              // and A's read beats to come
integer b_grants_idle = 0;

// previous cycle's port command, to check it is held until accepted
reg         p_valid = 0;
reg  [28:0] p_addr;
reg         p_rd, p_we;

integer cyc;
initial begin
	for(cyc = 0; cyc < 200000; cyc = cyc + 1) begin
		@(negedge clk);
		// B is granted the port only after a clock where A presented nothing
		if(dut.sel_b && !p_sel) begin
			if(p_areq || p_aout) begin
				errors = errors + 1;
				$display("cycle %0d: B granted while A presented a command or waited for %0d beats", cyc, p_aout);
			end
			else b_grants_idle = b_grants_idle + 1;
		end
		// a read beat returned in the clock that just ended
		if(ddr_dout_ready) a_out = a_out - 1;
		p_sel = dut.sel_b;
		p_areq = a_rd || a_we;
		p_aout = a_out;
		ddr_busy = ({$random} % 100) < 40;
		// the slave returns read data 70 % of the clocks it has some
		ddr_dout_ready = a_out > 0 && ({$random} % 100) < 70;
		#0.1;
		// port checks (combinational outputs settled)
		if(p_valid && !(ddr_rd === p_rd && ddr_we === p_we && ddr_addr === p_addr)) begin
			errors = errors + 1;
			if(errors < 10) $display("cycle %0d: command changed before acceptance", cyc);
		end
		if((ddr_rd || ddr_we) && !ddr_busy) begin
			// accepted: A's commands carry din 1 and be FF, B's beats their
			// burst's address and beat number in din and be 0F
			if(ddr_rd) a_out = a_out + ddr_burst;
			if(ddr_be === 8'hFF) begin
				if(port_left) begin errors = errors + 1; $display("cycle %0d: A between the beats of a burst", cyc); end
				if(ddr_addr !== a_next) begin errors = errors + 1; $display("A out of order %h %h", ddr_addr, a_next); end
				a_next = a_next + 1; a_got = a_got + 1;
				if(ddr_din !== 64'd1 || ddr_burst !== (ddr_we ? 8'd1 : 8'd64)) errors = errors + 1;
			end
			else begin
				if(port_left && !port_b) begin errors = errors + 1; $display("cycle %0d: B inside A's burst", cyc); end
				if(!port_left) begin
					// a burst's first beat
					if(ddr_addr !== b_next) begin errors = errors + 1; $display("B out of order %h %h", ddr_addr, b_next); end
					b_next = b_next + 1; b_got = b_got + 1;
					port_left = ddr_burst;
					port_b = 1;
					b_beat_next = 0;
					if(ddr_burst > 1) b_long = b_long + 1;
				end
				if(ddr_din !== {ddr_addr, 27'd0, b_beat_next[7:0]} || !ddr_we) begin
					errors = errors + 1;
					$display("cycle %0d: B beat %0d of %h: din %h", cyc, b_beat_next, ddr_addr, ddr_din);
				end
				b_beat_next = b_beat_next + 1;
				b_beats = b_beats + 1;
			end
			if(ddr_we && port_left) port_left = port_left - 1;
			p_valid = 0;
		end
		else begin
			p_valid = ddr_rd || ddr_we;
			p_addr = ddr_addr; p_rd = ddr_rd; p_we = ddr_we;
		end
	end
	$display("A %0d sent %0d accepted, B %0d bursts sent %0d accepted (%0d of several beats, %0d beats, %0d grants), %0d errors",
	         a_sent, a_got, b_sent, b_got, b_long, b_beats, b_grants_idle, errors);
	if(errors || a_got < a_sent - 1 || b_got < b_sent - 1 || b_got == 0 || b_long < 500) $display("FAILED");
	else $display("PASSED");
	$finish;
end

// master A: reads, bursty, at most 3 in flight as the compositor, and a
// few single writes; holds until accepted (sampled at posedge); quiet one
// stretch of 1,000 clocks in four, as the compositor in its idle time
always @(posedge clk) begin
	if((a_rd || a_we) && !a_busy) begin
		a_rd <= 0; a_we <= 0;
		a_addr <= a_addr + 1;
	end
	else if(!(a_rd || a_we) && (cyc / 1000) % 4 != 3 && a_out <= 128 && ({$random} % 100) < 70) begin
		if(({$random} % 100) < 10) a_we <= 1;
		else a_rd <= 1;
		a_sent = a_sent + 1;
	end
end

// master B: write bursts of 1 to 32 beats, sometimes a gap between beats
integer b_left = 0, b_beat = 0;
always @(posedge clk) begin
	if(b_we && !b_busy) begin
		// a beat accepted
		b_beat = b_beat + 1;
		if(b_beat == b_burst) begin
			b_we <= 0;
			b_left = 0;
			b_addr <= b_addr + 1;
		end
		else begin
			b_din <= {b_addr, 27'd0, b_beat[7:0]};
			if(({$random} % 100) < 10) b_we <= 0;   // a gap
		end
	end
	else if(!b_we && b_beat && b_beat < b_burst) begin
		if(({$random} % 100) < 50) b_we <= 1;   // the rest of the burst
	end
	else if(!b_we && ({$random} % 100) < 20) begin
		b_beat = 0;
		b_burst <= 1 + {$random} % 32;
		b_din <= {b_addr, 35'd0};
		b_we <= 1;
		b_sent = b_sent + 1;
	end
end

initial b_addr = 29'h1000000;

endmodule
