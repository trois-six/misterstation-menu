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
// src = 0 for premultiplied sources). Latency: 3 clocks.
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_blend
(
	input            clk,

	input      [7:0] s_r, s_g, s_b, s_a,
	input      [7:0] op,
	input            premul,
	input      [7:0] d_r, d_g, d_b,

	output reg [7:0] o_r, o_g, o_b
);

// stage 1: effective alpha
reg [8:0] op9_1;
reg [7:0] ae_1, sr1, sg1, sb1, dr1, dg1, db1;
reg       pm1;

wire [8:0]  op9 = {1'b0, op} + {8'd0, op[7]};
wire [16:0] ap  = s_a * op9 + 17'd128;

always @(posedge clk) begin
	op9_1 <= op9;
	ae_1  <= ap[15:8];
	pm1   <= premul;
	{sr1, sg1, sb1} <= {s_r, s_g, s_b};
	{dr1, dg1, db1} <= {d_r, d_g, d_b};
end

// stage 2: weights
reg [8:0] ws2, wd2;
reg [7:0] sr2, sg2, sb2, dr2, dg2, db2;

wire [8:0] a9 = {1'b0, ae_1} + {8'd0, ae_1[7]};

always @(posedge clk) begin
	ws2 <= pm1 ? op9_1 : a9;
	wd2 <= 9'd256 - a9;
	{sr2, sg2, sb2} <= {sr1, sg1, sb1};
	{dr2, dg2, db2} <= {dr1, dg1, db1};
end

// stage 3: mix
function [7:0] mix;
	input [7:0] s;
	input [7:0] d;
	input [8:0] ws;
	input [8:0] wd;
	reg  [17:0] t;
	begin
		t = s * ws + d * wd + 18'd128;
		mix = t[17:16] ? 8'd255 : t[15:8];
	end
endfunction

always @(posedge clk) begin
	o_r <= mix(sr2, dr2, ws2, wd2);
	o_g <= mix(sg2, dg2, ws2, wd2);
	o_b <= mix(sb2, db2, ws2, wd2);
end

endmodule
