// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: the bilinear sampler, fed four raw texels a
// clock by the picture layers' line slots (mst_bg_layer). It knows nothing
// of where the texels come from: outside the layer, or when its lines are
// late, the feeder sends in = 0 (the pixel is left out, 0).
//
// Per pixel, the four texels (top line i0 and i1, bottom line i0 and i1)
// are decoded to {a, r, g, b}:
//
//   0 XRGB8888, 1 ARGB8888, 2 ARGB8888 premultiplied (u32 0xAARRGGBB),
//   3 RGB565, 4 ARGB1555 (u16), 5 - 7 nothing (0).
//
// swap exchanges red and blue in every format. Then each channel, alpha
// too:
//
//   ht  = A * 256 + (B - A) * fx      (top line)
//   hb  = C * 256 + (D - C) * fx      (bottom line)
//   out = (ht * 256 + (hb - ht) * fy + 32768) >> 16
//
// fx = fy = 0 gives A exactly (nearest). Latency from the texels' stage
// (the layers' stage 6): 9 clocks (out at stage 15). 0 when in = 0.
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_sampler
(
	input             clk,

	// the texels (stage 6), with the pixel's fractions and format
	input      [31:0] ta,           // top line, i0
	input      [31:0] tb,           // top line, i1
	input      [31:0] tc,           // bottom line, i0
	input      [31:0] td,           // bottom line, i1
	input       [7:0] fx,
	input       [7:0] fy,
	input       [2:0] fmt,
	input             swap,
	input             in,

	output reg  [7:0] o_r = 0,
	output reg  [7:0] o_g = 0,
	output reg  [7:0] o_b = 0,
	output reg  [7:0] o_a = 0
);

function [31:0] decode;
	input [31:0] p;
	input  [2:0] f;
	input        sw;
	reg    [7:0] r, g, b, a;
	begin
		r = 0; g = 0; b = 0; a = 0;
		case(f)
			3'd0, 3'd1, 3'd2: begin
				r = sw ? p[7:0]   : p[23:16];
				g = p[15:8];
				b = sw ? p[23:16] : p[7:0];
				a = (f == 3'd0) ? 8'd255 : p[31:24];
			end
			3'd3: begin
				r = sw ? {p[4:0], p[4:2]}     : {p[15:11], p[15:13]};
				g = {p[10:5], p[10:9]};
				b = sw ? {p[15:11], p[15:13]} : {p[4:0], p[4:2]};
				a = 8'd255;
			end
			3'd4: begin
				r = sw ? {p[4:0], p[4:2]}     : {p[14:10], p[14:12]};
				g = {p[9:5], p[9:7]};
				b = sw ? {p[14:10], p[14:12]} : {p[4:0], p[4:2]};
				a = p[15] ? 8'd255 : 8'd0;
			end
			default: ;
		endcase
		decode = {a, r, g, b};
	end
endfunction

// stage 7: decoded
reg [31:0] da7, db7, dc7, dd7;
reg  [7:0] fx7, fy7;
reg        in7;
always @(posedge clk) begin
	da7 <= decode(ta, fmt, swap);
	db7 <= decode(tb, fmt, swap);
	dc7 <= decode(tc, fmt, swap);
	dd7 <= decode(td, fmt, swap);
	fx7 <= fx;
	fy7 <= fy;
	in7 <= in;
end

// six stages of bilinear arithmetic, per channel (c = 0 b, 1 g, 2 r, 3 a)
// (stages 8 - 13)
reg signed  [8:0] dt1[0:3], db1[0:3];
reg         [7:0] at1[0:3], ab1[0:3], fx1;
reg         [7:0] fy1, fy2, fy3, fy4;
reg signed [17:0] pt2[0:3], pb2[0:3];
reg         [7:0] at2[0:3], ab2[0:3];
reg signed [17:0] ht3[0:3], hb3[0:3];
reg signed [17:0] d4[0:3], ht4[0:3];
reg signed [26:0] p5[0:3];
reg signed [17:0] ht5[0:3];
reg         [7:0] o6[0:3];
reg         [5:0] in_d;   // in_d[k] = bilinear stage 1 + k

function [7:0] sum6;
	input signed [17:0] ht;
	input signed [26:0] p;
	reg   signed [27:0] s;
	begin
		s = $signed({ht, 8'd0}) + p + 28'sd32768;
		sum6 = s[23:16];
	end
endfunction

always @(posedge clk) begin : bilin
	integer c;
	fx1  <= fx7;
	fy1  <= fy7;
	fy2  <= fy1;
	fy3  <= fy2;
	fy4  <= fy3;
	in_d <= {in_d[4:0], in7};
	for(c = 0; c < 4; c = c + 1) begin
		// 1: horizontal differences
		dt1[c] <= $signed({1'b0, db7[8*c +: 8]}) - $signed({1'b0, da7[8*c +: 8]});
		db1[c] <= $signed({1'b0, dd7[8*c +: 8]}) - $signed({1'b0, dc7[8*c +: 8]});
		at1[c] <= da7[8*c +: 8];
		ab1[c] <= dc7[8*c +: 8];
		// 2: horizontal products
		pt2[c] <= dt1[c] * $signed({1'b0, fx1});
		pb2[c] <= db1[c] * $signed({1'b0, fx1});
		at2[c] <= at1[c];
		ab2[c] <= ab1[c];
		// 3: horizontal results (0..65280)
		ht3[c] <= $signed({2'b00, at2[c], 8'd0}) + pt2[c];
		hb3[c] <= $signed({2'b00, ab2[c], 8'd0}) + pb2[c];
		// 4: vertical difference
		d4[c]  <= hb3[c] - ht3[c];
		ht4[c] <= ht3[c];
		// 5: vertical product
		p5[c]  <= d4[c] * $signed({1'b0, fy4});
		ht5[c] <= ht4[c];
		// 6: result
		o6[c]  <= sum6(ht5[c], p5[c]);
	end
end

// two more stages: 0 outside the layer, then the output registers
reg [31:0] o7;
always @(posedge clk) begin
	o7 <= in_d[5] ? {o6[3], o6[2], o6[1], o6[0]} : 32'd0;
	{o_a, o_r, o_g, o_b} <= o7;
end

endmodule
