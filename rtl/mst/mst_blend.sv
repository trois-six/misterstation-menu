// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: one "source over destination" blend stage.
//
//   op9   = op + (op >> 7)                       (0..256)
//   a_eff = (a * op9 + 128) >> 8                 (0..255)
//   a9    = a_eff + (a_eff >> 7)                 (0..256)
//   ws    = premul ? op9 : a9
//   wd    = 256 - a9
//   out   = min(255, (src * ws + dst * wd + 128) >> 8)    per channel
//
// a = 255 and op = 255 give src exactly, a = 0 gives dst exactly (with
// src = 0 for premultiplied sources). Latency: 5 clocks.
//
// Copyright (C) 2026 MiSTerStation contributors

// Registers, not RAM-based shift registers: a RAM's input register right
// after the sum was too slow at the 1080p HDMI clock.
(* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *)
module mst_blend
(
	input            clk,

	input      [7:0] s_r, s_g, s_b, s_a,
	input      [7:0] op,
	input            premul,
	input      [7:0] d_r, d_g, d_b,

	output reg [7:0] o_r, o_g, o_b
);

// stage 1: alpha times opacity
reg [16:0] ap1;
reg  [8:0] op9_1;
reg  [7:0] sr1, sg1, sb1, dr1, dg1, db1;
reg        pm1;

wire [8:0] op9 = {1'b0, op} + {8'd0, op[7]};

always @(posedge clk) begin
	ap1   <= s_a * op9;
	op9_1 <= op9;
	pm1   <= premul;
	{sr1, sg1, sb1} <= {s_r, s_g, s_b};
	{dr1, dg1, db1} <= {d_r, d_g, d_b};
end

// stage 2: effective alpha
reg [7:0] ae2;
reg [8:0] op9_2;
reg [7:0] sr1b, sg1b, sb1b, dr1b, dg1b, db1b;
reg       pm2;

wire [16:0] ap = ap1 + 17'd128;

always @(posedge clk) begin
	ae2   <= ap[15:8];
	op9_2 <= op9_1;
	pm2   <= pm1;
	{sr1b, sg1b, sb1b} <= {sr1, sg1, sb1};
	{dr1b, dg1b, db1b} <= {dr1, dg1, db1};
end

// stage 3: weights
reg [8:0] ws2, wd2;
reg [7:0] sr2, sg2, sb2, dr2, dg2, db2;

wire [8:0] a9 = {1'b0, ae2} + {8'd0, ae2[7]};

always @(posedge clk) begin
	ws2 <= pm2 ? op9_2 : a9;
	wd2 <= 9'd256 - a9;
	{sr2, sg2, sb2} <= {sr1b, sg1b, sb1b};
	{dr2, dg2, db2} <= {dr1b, dg1b, db1b};
end

// stage 4: products
reg [16:0] ps_r, ps_g, ps_b, pd_r, pd_g, pd_b;
always @(posedge clk) begin
	ps_r <= sr2 * ws2;  pd_r <= dr2 * wd2;
	ps_g <= sg2 * ws2;  pd_g <= dg2 * wd2;
	ps_b <= sb2 * ws2;  pd_b <= db2 * wd2;
end

// stage 5: sum and clamp
function [7:0] mix;
	input [16:0] ps;
	input [16:0] pd;
	reg   [17:0] t;
	begin
		t = {1'b0, ps} + {1'b0, pd} + 18'd128;
		mix = (t[17:16] != 2'b00) ? 8'd255 : t[15:8];
	end
endfunction

always @(posedge clk) begin
	o_r <= mix(ps_r, pd_r);
	o_g <= mix(ps_g, pd_g);
	o_b <= mix(ps_b, pd_b);
end

endmodule
