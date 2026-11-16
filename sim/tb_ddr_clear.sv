// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: the menu's DDR3 clearing through mst_ddr_arb,
// with the real rtl/ddram.sv (which, unlike an Avalon master, samples a new
// request only in a cycle where DDRAM_BUSY is low). Verilator (--binary).
//
// Three runs of the same clearing (menu.sv's clk_mem counter, a write
// request every 32 clocks):
//
//   official   ddram straight on the port, as the official menu
//   idle       through mst_ddr_arb, the compositor (master A) idle
//   loaded     through mst_ddr_arb, master A reading bursts 60 % of the
//              time, the port busy 30 % of the time
//
// The idle run must write exactly as often as the official one; the
// loaded run must keep writing (the compositor has priority, but the
// clearing is not starved), and every write must reach the port with its
// address, data and byte enable unchanged.
//
// Copyright (C) 2026 MiSTerStation contributors

`timescale 1ns/1ps

module tb_ddr_clear;

localparam CYCLES = 30000;

reg clk = 0;
always #3.75 clk = ~clk;

// one clearing (counter + ddram) per run; the counter starts just below
// 0x4000000, where ddram starts writing (addr[28:26] != 0)
genvar r;
wire        port_we[0:2], port_rd[0:2], port_busy[0:2];
wire [28:0] port_addr[0:2];
wire [63:0] port_din[0:2];
wire  [7:0] port_be[0:2], port_burst[0:2];
reg   [2:0] rst = 3'b111;

reg busy_l = 0;   // port of the loaded run

generate for(r = 0; r < 3; r = r + 1) begin : run
	reg  [4:0] cnt = 9;
	reg        dwe = 0;
	reg [28:0] daddr = 29'h4000000 - 29'd4;
	always @(posedge clk) if(!rst[r]) begin
		cnt <= cnt + 1'b1;
		dwe <= &cnt;
		if(cnt == 8) daddr <= daddr + 1'd1;
	end

	wire [28:0] c_addr;
	wire  [7:0] c_burst, c_be;
	wire [63:0] c_din;
	wire        c_rd, c_we, c_busy;

	ddram ddr
	(
		.reset(rst[r]), .DDRAM_CLK(clk), .DDRAM_BUSY(c_busy), .DDRAM_BURSTCNT(c_burst), .DDRAM_ADDR(c_addr),
		.DDRAM_DOUT(64'd0), .DDRAM_DOUT_READY(1'b0), .DDRAM_RD(c_rd), .DDRAM_DIN(c_din), .DDRAM_BE(c_be),
		.DDRAM_WE(c_we), .addr(daddr), .we(dwe), .dout(), .din(8'd0), .rd(1'b0), .ready()
	);

	if(r == 0) begin : official
		assign c_busy        = 1'b0;
		assign port_we[r]    = c_we;
		assign port_rd[r]    = c_rd;
		assign port_addr[r]  = c_addr;
		assign port_din[r]   = c_din;
		assign port_be[r]    = c_be;
		assign port_burst[r] = c_burst;
		assign port_busy[r]  = 1'b0;
	end
	else begin : arb_run
		reg  [28:0] a_addr = 0;
		reg         a_rd = 0;
		wire        a_busy;
		wire        p_busy = (r == 2) ? busy_l : 1'b0;

		// master A: Avalon-compliant reads, only in the loaded run
		always @(posedge clk) begin
			if(a_rd && !a_busy) begin
				a_rd   <= 0;
				a_addr <= a_addr + 29'd64;
			end
			else if(!a_rd && r == 2 && ($urandom % 100) < 60) a_rd <= 1;
		end

		mst_ddr_arb arb
		(
			.clk(clk),
			.a_addr(a_addr), .a_burst(8'd64), .a_rd(a_rd), .a_we(1'b0), .a_din(64'd0), .a_be(8'hFF), .a_busy(a_busy),
			.b_addr(c_addr), .b_burst(c_burst), .b_rd(c_rd), .b_we(c_we), .b_din(c_din), .b_be(c_be), .b_busy(c_busy),
			.ddr_addr(port_addr[r]), .ddr_burst(port_burst[r]), .ddr_rd(port_rd[r]), .ddr_we(port_we[r]),
			.ddr_din(port_din[r]), .ddr_be(port_be[r]), .ddr_busy(p_busy)
		);
		assign port_busy[r] = p_busy;
	end
end endgenerate

integer writes[0:2];
integer errors = 0;
reg [28:0] last_addr[0:2];

integer i;
initial for(i = 0; i < 3; i = i + 1) begin writes[i] = 0; last_addr[i] = 0; end

always @(negedge clk) busy_l <= ($urandom % 100) < 30;

always @(posedge clk) begin : count
	integer k;
	for(k = 0; k < 3; k = k + 1)
		if(port_we[k] && !port_busy[k]) begin
			writes[k] = writes[k] + 1;
			if(port_rd[k] || port_burst[k] != 8'd1 || port_din[k] != 64'd0 || $countones(port_be[k]) != 1 ||
			   port_addr[k][28:23] != 6'b001001 || (writes[k] > 1 && port_addr[k] < last_addr[k])) begin
				errors = errors + 1;
				if(errors < 10) $display("run %0d: bad write addr %h be %h burst %0d", k, port_addr[k], port_be[k], port_burst[k]);
			end
			last_addr[k] = port_addr[k];
		end
end

initial begin
	repeat(10) @(posedge clk);
	rst = 0;
	repeat(CYCLES) @(posedge clk);
	$display("clearing writes in %0d clocks: official %0d, idle compositor %0d, loaded compositor %0d, %0d errors",
	         CYCLES, writes[0], writes[1], writes[2], errors);
	if(errors || writes[0] < CYCLES / 40 || writes[1] != writes[0] || writes[2] < writes[0] / 4)
		$display("FAILED");
	else
		$display("PASSED");
	$finish;
end

endmodule
