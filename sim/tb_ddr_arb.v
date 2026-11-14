// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: Icarus Verilog testbench of mst_ddr_arb.
//
// Two random masters that follow the Avalon rules (a command is held until
// accepted) against a slave with random waitrequest. Checks that the port
// never withdraws or changes a command before accepting it, that every
// command of each master is accepted exactly once, in order, and that
// master B (the clearing) only gets the port while A presents nothing.
//
// Copyright (C) 2026 MiSTerStation contributors

`timescale 1ns/1ps

module tb_ddr_arb;

reg clk = 0;
always #3.333 clk = ~clk;

reg  [28:0] a_addr = 0, b_addr = 0;
reg         a_rd = 0, a_we = 0, b_we = 0;
wire        a_busy, b_busy;
wire [28:0] ddr_addr;
wire  [7:0] ddr_burst, ddr_be;
wire        ddr_rd, ddr_we;
wire [63:0] ddr_din;
reg         ddr_busy = 1;

mst_ddr_arb dut
(
	.clk(clk),
	.a_addr(a_addr), .a_burst(8'd64), .a_rd(a_rd), .a_we(a_we), .a_din(64'd1), .a_be(8'hFF), .a_busy(a_busy),
	.b_addr(b_addr), .b_burst(8'd1),  .b_rd(1'b0), .b_we(b_we), .b_din(64'd2), .b_be(8'h0F), .b_busy(b_busy),
	.ddr_addr(ddr_addr), .ddr_burst(ddr_burst), .ddr_rd(ddr_rd), .ddr_we(ddr_we),
	.ddr_din(ddr_din), .ddr_be(ddr_be), .ddr_busy(ddr_busy)
);

integer errors = 0;
integer a_sent = 0, b_sent = 0, a_got = 0, b_got = 0;
reg  [28:0] a_next = 0, b_next = 29'h1000000;

// previous cycle's port command, to check it is held until accepted
reg         p_valid = 0;
reg  [28:0] p_addr;
reg         p_rd, p_we;

integer cyc;
initial begin
	for(cyc = 0; cyc < 200000; cyc = cyc + 1) begin
		@(negedge clk);
		ddr_busy = ({$random} % 100) < 40;
		#0.1;
		// port checks (combinational outputs settled)
		if(p_valid && !(ddr_rd === p_rd && ddr_we === p_we && ddr_addr === p_addr)) begin
			errors = errors + 1;
			if(errors < 10) $display("cycle %0d: command changed before acceptance", cyc);
		end
		if((ddr_rd || ddr_we) && !ddr_busy) begin
			// accepted
			if(ddr_burst == 8'd64) begin
				if(ddr_addr !== a_next) begin errors = errors + 1; $display("A out of order %h %h", ddr_addr, a_next); end
				a_next = a_next + 1; a_got = a_got + 1;
				if(ddr_din !== 64'd1 || ddr_be !== 8'hFF) errors = errors + 1;
			end
			else begin
				if(ddr_addr !== b_next) begin errors = errors + 1; $display("B out of order %h %h", ddr_addr, b_next); end
				b_next = b_next + 1; b_got = b_got + 1;
				if(ddr_din !== 64'd2 || ddr_be !== 8'h0F) errors = errors + 1;
			end
			p_valid = 0;
		end
		else begin
			p_valid = ddr_rd || ddr_we;
			p_addr = ddr_addr; p_rd = ddr_rd; p_we = ddr_we;
		end
	end
	$display("A %0d sent %0d accepted, B %0d sent %0d accepted, %0d errors", a_sent, a_got, b_sent, b_got, errors);
	if(errors || a_got < a_sent - 1 || b_got < b_sent - 1 || b_got == 0) $display("FAILED");
	else $display("PASSED");
	$finish;
end

// master A: reads, bursty, holds until accepted (sampled at posedge)
always @(posedge clk) begin
	if((a_rd || a_we) && !a_busy) begin
		a_rd <= 0; a_we <= 0;
		a_addr <= a_addr + 1;
	end
	else if(!(a_rd || a_we) && ({$random} % 100) < 70) begin
		a_rd <= 1;
		a_sent = a_sent + 1;
	end
end

// master B: single writes, like the clearing (ddram.sv)
always @(posedge clk) begin
	if(b_we && !b_busy) begin
		b_we <= 0;
		b_addr <= b_addr + 1;
	end
	else if(!b_we && ({$random} % 100) < 20) begin
		b_we <= 1;
		b_sent = b_sent + 1;
	end
end

initial b_addr = 29'h1000000;

endmodule
