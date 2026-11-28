// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: the SDRAM add-on's size probe and clear
// (rtl/mst/mst_sdram_clear.sv) on the official menu's controller
// (rtl/sdram.sv), against a model of the module. Verilator (--binary).
//
// The model decodes the controller's commands (ACTIVE, WRITE and READ with
// auto-precharge, CAS latency 2, DQM byte masks) on the falling edge of
// clk, where the SDRAM's own clock (SDRAM_CLK, clk inverted) rises, and
// holds the three module sizes MiSTer's SDRAM boards have:
//
//   32 MB   one MT48LC16M16 (512 columns: A9 ignored), chip select ignored
//   64 MB   one MT48LC32M16 (1024 columns), chip select ignored
//   128 MB  two of those, the controller's chip select (addr[26]) picks one
//
// Every word starts with a non-zero pattern. For each size, after the
// core's reset: the probe reports the size (status_menumask, cfg) as the
// official menu does; then the clear covers exactly the words the official
// menu clears (byte addresses 0 - 0x1FFFFFF: chip 0, column bit 9 clear),
// each written once with 0, every other word keeps its pattern or the
// probe's value (2064 at 0x2000000, 3128 at 0x4000000), and done is set
// within the expected time (9 clocks a word, plus the controller's
// refreshes: 1.70 s). The probe is checked on the three sizes, the whole
// clear on the 128 MB module (the one where most words must stay).
//
// Copyright (C) 2026 MiSTerStation contributors

`timescale 1ns/1ps

// the Cyclone V DDIO output: datain_h on clk's rising edge, datain_l on its
// falling edge (SDRAM_CLK = clk inverted)
module altddio_out #(
	parameter extend_oe_disable = "OFF", parameter intended_device_family = "Cyclone V",
	parameter invert_output = "OFF", parameter lpm_hint = "UNUSED", parameter lpm_type = "altddio_out",
	parameter oe_reg = "UNREGISTERED", parameter power_up_high = "OFF", parameter width = 1
)
(
	input  [width-1:0] datain_h, datain_l,
	input              outclock, aclr, aset, oe, outclocken, sclr, sset,
	output [width-1:0] dataout
);
assign dataout = outclock ? datain_h : datain_l;
endmodule

module tb_sdram_clear;

localparam integer WORDS   = 1 << 26;       // 128 MB of 16-bit words
localparam integer CLEARED = 1 << 24;       // words the clear writes
// 9 clocks a word (ACTIVE, WRITE with auto-precharge, idle), and the
// controller's refreshes: its 14-bit refresh counter wraps below 0 after
// each pair of auto-refreshes, so it refreshes again and again (about one
// command every 35 clocks while it writes): 10.15 clocks a word, 1.70 s
localparam longint EXPECT  = 64'd1015 * CLEARED / 100;

reg clk = 0;
always #5 clk = ~clk;   // 100 MHz

reg reset = 1, init = 1;

wire [15:0] SDRAM_DQ;
wire [12:0] SDRAM_A;
wire  [1:0] SDRAM_BA;
wire        SDRAM_DQML, SDRAM_DQMH, SDRAM_nCS, SDRAM_nWE, SDRAM_nRAS, SDRAM_nCAS, SDRAM_CLK, SDRAM_CKE;

wire [26:0] sdram_addr;
wire [15:0] sdram_din, sdram_dout;
wire        sdram_we, sdram_rd, sdram_ready;
wire [15:0] cfg;
wire        done;

sdram sdr
(
	.init(init), .clk(clk),
	.SDRAM_DQ(SDRAM_DQ), .SDRAM_A(SDRAM_A), .SDRAM_DQML(SDRAM_DQML), .SDRAM_DQMH(SDRAM_DQMH),
	.SDRAM_BA(SDRAM_BA), .SDRAM_nCS(SDRAM_nCS), .SDRAM_nWE(SDRAM_nWE), .SDRAM_nRAS(SDRAM_nRAS),
	.SDRAM_nCAS(SDRAM_nCAS), .SDRAM_CLK(SDRAM_CLK), .SDRAM_CKE(SDRAM_CKE),
	.wtbt(2'd3), .addr(sdram_addr), .dout(sdram_dout), .din(sdram_din), .we(sdram_we), .rd(sdram_rd),
	.ready(sdram_ready)
);

mst_sdram_clear dut
(
	.clk(clk), .reset(reset), .cfg(cfg), .done(done),
	.sdram_addr(sdram_addr), .sdram_din(sdram_din), .sdram_we(sdram_we), .sdram_rd(sdram_rd),
	.sdram_dout(sdram_dout), .sdram_ready(sdram_ready)
);

// ------------------------------------------------------------ the module

reg  [15:0] mem [0:WORDS-1];
reg   [1:0] size = 0;          // 0: 32 MB, 1: 64 MB, 2: 128 MB
reg  [12:0] row [0:7];         // open row per chip and bank
reg  [15:0] q = 0;
reg   [2:0] rd_pipe = 0;       // a read's data out CAS latency 2 after it
reg  [25:0] rd_idx;
integer     writes = 0, cleared_writes = 0, refreshes = 0;

// a chip, bank, row and column to the word index, as the size wires them
function automatic [25:0] widx(input chip, input [1:0] bank, input [12:0] r, input [9:0] col);
	widx = {chip & (size == 2), bank, r, col[9] & (size != 0), col[8:0]};
endfunction

always @(negedge clk) begin : chip_model
	reg [2:0] cmd;
	reg       chip;
	reg [25:0] i;
	cmd  = {SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE};
	// chip select: decoded by the two-chip module, ignored by the others
	chip = SDRAM_nCS;
	// a read's data on DQ for one SDRAM clock, CAS latency 2 after it:
	// forced on the controller's DQ register (rtl/sdram.sv drives DQ with
	// procedural 'Z, which Verilator does not resolve against a second
	// driver)
	rd_pipe = rd_pipe >> 1;
	if(rd_pipe[0]) begin
		q = mem[rd_idx];
		force sdr.SDRAM_DQ = q;
	end
	else release sdr.SDRAM_DQ;
	case(cmd)
		3'b011: row[{chip, SDRAM_BA}] = SDRAM_A;   // ACTIVE
		3'b001: refreshes = refreshes + 1;         // AUTO REFRESH
		3'b100: begin                               // WRITE (A10: auto-precharge)
			i = widx(chip, SDRAM_BA, row[{chip, SDRAM_BA}], SDRAM_A[9:0]);
			if(!SDRAM_A[11]) mem[i][7:0]  = SDRAM_DQ[7:0];
			if(!SDRAM_A[12]) mem[i][15:8] = SDRAM_DQ[15:8];
			writes = writes + 1;
			if(SDRAM_DQ == 0) cleared_writes = cleared_writes + 1;
		end
		3'b101: begin                               // READ, CAS latency 2
			rd_idx  = widx(chip, SDRAM_BA, row[{chip, SDRAM_BA}], SDRAM_A[9:0]);
			rd_pipe = 3'b100;
		end
		default: ;
	endcase
end

// ------------------------------------------------------------ the checks

function automatic [15:0] pattern(input [25:0] i);
	pattern = i[15:0] ^ {i[25:16], 6'd0} ^ 16'h5A01 | 16'h0001;
endfunction

integer errors = 0;

// full: wait for the whole clear and check every word; else stop after
// the probe and the clear's first 64 Ki words
task automatic run(input [1:0] sz, input [15:0] want_cfg, input [31:0] tag, input full);
	longint t0, t;
	integer k, bad_zero, bad_kept;
	reg [25:0] w;
	size = sz;
	for(k = 0; k < WORDS; k = k + 1) mem[k] = pattern(k);
	writes = 0; cleared_writes = 0; refreshes = 0;
	reset = 1;
	init = 1;
	repeat(20) @(posedge clk);
	init = 0;
	repeat(20) @(posedge clk);
	reset = 0;
	// the controller's 100 us start-up, then the probe
	wait(cfg[15]);
	@(posedge clk);
	if(cfg != want_cfg) begin
		errors = errors + 1;
		$display("%0d MB: probe cfg %04h, expected %04h", tag, cfg, want_cfg);
	end
	t0 = $time / 10;
	if(!full) begin
		wait(cleared_writes == 65536);
		@(posedge clk);
		$display("%0d MB: probe cfg %04h, then %0d writes, %0d of them zeros, done %0d", tag, cfg, writes, cleared_writes, done);
		if(writes != 65536 + 4 || done) errors = errors + 1;
		return;
	end
	wait(done);
	t = $time / 10 - t0;
	// which words must be 0: byte address bits 26 and 25 clear, i.e. chip 0
	// and column bit 9 clear; the others keep their pattern, but for the
	// probe's values at 0x2000000 (column bit 9) and 0x4000000 (chip 1)
	bad_zero = 0; bad_kept = 0;
	for(k = 0; k < WORDS; k = k + 1) begin
		w = k;
		if(size == 0 && (w[25] || w[9])) continue;   // not in a 32 MB module
		if(size == 1 && w[25]) continue;              // not in a 64 MB module
		if(!w[25] && !w[9]) begin
			if(mem[k] != 0) begin
				if(bad_zero < 4) $display("%0d MB: word %h not cleared: %h", tag, w, mem[k]);
				bad_zero = bad_zero + 1;
			end
		end
		else if(mem[k] != ((w == widx(0, 0, 0, 10'h200)) ? 16'd2064 :
		                   (w == widx(1, 0, 0, 10'h000)) ? 16'd3128 : pattern(k))) begin
			if(bad_kept < 4) $display("%0d MB: word %h changed: %h", tag, w, mem[k]);
			bad_kept = bad_kept + 1;
		end
	end
	$display("%0d MB: cfg %04h, %0d words written with 0 (%0d writes) in %0d clocks (%.3f s, expected %0d), %0d refreshes, %0d words not cleared, %0d changed",
	         tag, cfg, cleared_writes, writes, t, t / 100.0e6, EXPECT, refreshes, bad_zero, bad_kept);
	if(bad_zero || bad_kept || cleared_writes != CLEARED || writes != CLEARED + 4 ||
	   t > EXPECT * 101 / 100 || t < CLEARED * 9)
		errors = errors + 1;
	// nothing more once done
	k = writes;
	repeat(10000) @(posedge clk);
	if(writes != k || !done) begin
		errors = errors + 1;
		$display("%0d MB: writes after done", tag);
	end
endtask

initial begin
	run(0, 16'h8001, 32, 0);
	run(1, 16'h8003, 64, 0);
	run(2, 16'h8007, 128, 0);
	run(2, 16'h8007, 128, 1);
	$display("%s", errors ? "FAILED" : "PASSED");
	$finish;
end

endmodule
