// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: the bilinear sampler, fed four raw texels a
// clock by whatever holds them: the background's line slots
// (mst_bg_layer) or the sprite layer's row cache (mst_spr_layer, ABI 1.6).
// It knows nothing of where the texels come from: a texel quad that is not
// there (a late line, a cache entry still on its way) is the feeder's
// business, which then sends in = 0 (the pixel is left out, 0), as a late
// layer is left out of its line.
//
// Per pixel, the four texels (top line i0 and i1, bottom line i0 and i1)
// are decoded to {a, r, g, b}:
//
//   0 XRGB8888, 1 ARGB8888, 2 ARGB8888 premultiplied (u32 0xAARRGGBB),
//   3 RGB565, 4 ARGB1555 (u16), and with SPR (the sprite layer):
//   5 ARGB4444 (u16 AAAARRRRGGGGBBBB, 4-bit v as v << 4 | v),
//   6 / 7 an 8-bit index into palette pal (256 u32 0xAARRGGBB entries,
//   straight or premultiplied: the blend tells them apart).
//
// Without SPR, formats 5 - 7 decode to 0 (as the background always did);
// swap exchanges red and blue in every format. Then each channel, alpha
// too:
//
//   ht  = A * 256 + (B - A) * fx      (top line)
//   hb  = C * 256 + (D - C) * fx      (bottom line)
//   out = (ht * 256 + (hb - ht) * fy + 32768) >> 16
//
// fx = fy = 0 gives A exactly (nearest). Latency from the texels' stage
// (the layers' stage 6): 9 clocks (out at stage 15), 11 with SPR (the
// palette's address is registered on its own, then read: out at stage 17).
// 0 when in = 0.
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_sampler #(
	parameter SPR = 0               // sprite formats: ARGB4444 and palettes
)
(
	input             clk,

	// palette write port (wclk, SPR only): word {pal, index[7:1]} holds the
	// entries index (bits 31:0, even) and index + 1 (bits 63:32)
	input             wclk,
	input             pwe,
	input       [8:0] pwaddr,
	input      [63:0] pwdata,

	// the texels (stage 6), with the pixel's fractions and format
	input      [31:0] ta,           // top line, i0
	input      [31:0] tb,           // top line, i1
	input      [31:0] tc,           // bottom line, i0
	input      [31:0] td,           // bottom line, i1
	input       [7:0] fx,
	input       [7:0] fy,
	input       [2:0] fmt,
	input             swap,
	input       [1:0] pal,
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
	input        ext;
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
			3'd5: if(ext) begin
				r = sw ? {p[3:0], p[3:0]}   : {p[11:8], p[11:8]};
				g = {p[7:4], p[7:4]};
				b = sw ? {p[11:8], p[11:8]} : {p[3:0], p[3:0]};
				a = {p[15:12], p[15:12]};
			end
			default: ;
		endcase
		decode = {a, r, g, b};
	end
endfunction

// a palette entry, swapped as the other formats
function [31:0] entry;
	input [31:0] e;
	input        sw;
	begin
		entry = {e[31:24], sw ? e[7:0] : e[23:16], e[15:8], sw ? e[23:16] : e[7:0]};
	end
endfunction

// stage 7: decoded (the palette's entries are read meanwhile)
reg [31:0] da7, db7, dc7, dd7;
reg  [7:0] fx7, fy7;
reg        in7;
always @(posedge clk) begin
	da7 <= decode(ta, fmt, swap, SPR != 0);
	db7 <= decode(tb, fmt, swap, SPR != 0);
	dc7 <= decode(tc, fmt, swap, SPR != 0);
	dd7 <= decode(td, fmt, swap, SPR != 0);
	fx7 <= fx;
	fy7 <= fy;
	in7 <= in;
end

// the decoded texels and their fractions entering the bilinear stages
wire [31:0] da, db, dc, dd;
wire  [7:0] fxd, fyd;
wire        ind;

generate if(SPR) begin : palette
	// stage 7: the palette addresses, registered (the RAMs' own address
	// registers, so that the texels' selection does not end in them)
	(* preserve *) reg [8:0] aa7, ab7, ac7, ad7;
	reg  [3:0] lsb7;
	reg        pal7, sw7;
	always @(posedge clk) begin
		aa7  <= {pal, ta[7:1]};
		ab7  <= {pal, tb[7:1]};
		ac7  <= {pal, tc[7:1]};
		ad7  <= {pal, td[7:1]};
		lsb7 <= {td[0], tc[0], tb[0], ta[0]};
		pal7 <= fmt[2] & fmt[1];
		sw7  <= swap;
	end

	// four copies, one read each; the index's low bit picks the entry
	wire [63:0] qa, qb, qc, qd;
	mst_ram #(.AW(9), .DW(64)) pal_a(.wclk(wclk), .rclk(clk), .we(pwe), .waddr(pwaddr), .wdata(pwdata), .raddr(aa7), .q(qa));
	mst_ram #(.AW(9), .DW(64)) pal_b(.wclk(wclk), .rclk(clk), .we(pwe), .waddr(pwaddr), .wdata(pwdata), .raddr(ab7), .q(qb));
	mst_ram #(.AW(9), .DW(64)) pal_c(.wclk(wclk), .rclk(clk), .we(pwe), .waddr(pwaddr), .wdata(pwdata), .raddr(ac7), .q(qc));
	mst_ram #(.AW(9), .DW(64)) pal_d(.wclk(wclk), .rclk(clk), .we(pwe), .waddr(pwaddr), .wdata(pwdata), .raddr(ad7), .q(qd));

	// stage 8: the entries' words read; the rest waits
	reg [31:0] da8, db8, dc8, dd8;
	reg  [7:0] fx8, fy8;
	reg  [3:0] lsb8;
	reg        pal8, sw8, in8;
	always @(posedge clk) begin
		{da8, db8, dc8, dd8} <= {da7, db7, dc7, dd7};
		{fx8, fy8, lsb8, pal8, sw8, in8} <= {fx7, fy7, lsb7, pal7, sw7, in7};
	end

	// stage 9: the palette's entries, or the other formats two clocks later
	reg [31:0] da9, db9, dc9, dd9;
	reg  [7:0] fx9, fy9;
	reg        in9;
	always @(posedge clk) begin
		da9 <= pal8 ? entry(lsb8[0] ? qa[63:32] : qa[31:0], sw8) : da8;
		db9 <= pal8 ? entry(lsb8[1] ? qb[63:32] : qb[31:0], sw8) : db8;
		dc9 <= pal8 ? entry(lsb8[2] ? qc[63:32] : qc[31:0], sw8) : dc8;
		dd9 <= pal8 ? entry(lsb8[3] ? qd[63:32] : qd[31:0], sw8) : dd8;
		fx9 <= fx8;
		fy9 <= fy8;
		in9 <= in8;
	end
	assign {da, db, dc, dd, fxd, fyd, ind} = {da9, db9, dc9, dd9, fx9, fy9, in9};
end
else begin : no_palette
	assign {da, db, dc, dd, fxd, fyd, ind} = {da7, db7, dc7, dd7, fx7, fy7, in7};
end
endgenerate

// six stages of bilinear arithmetic, per channel (c = 0 b, 1 g, 2 r, 3 a)
// (stages 8 - 13 without SPR, 10 - 15 with)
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
	fx1  <= fxd;
	fy1  <= fyd;
	fy2  <= fy1;
	fy3  <= fy2;
	fy4  <= fy3;
	in_d <= {in_d[4:0], ind};
	for(c = 0; c < 4; c = c + 1) begin
		// 1: horizontal differences
		dt1[c] <= $signed({1'b0, db[8*c +: 8]}) - $signed({1'b0, da[8*c +: 8]});
		db1[c] <= $signed({1'b0, dd[8*c +: 8]}) - $signed({1'b0, dc[8*c +: 8]});
		at1[c] <= da[8*c +: 8];
		ab1[c] <= dc[8*c +: 8];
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
