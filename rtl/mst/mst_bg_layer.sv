// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: background layer pixel path, nearest or (ABI
// 1.5) bilinear.
//
// Holds four line slots of up to 1024 64-bit words each (2048 32-bit or
// 4096 16-bit pixels), written by the background's fetcher
// (mst_bg_fetch), as the video's planes hold theirs (mst_bilin_plane):
// even words in bank E and odd words in bank O, so that the horizontal
// neighbours i and i + 1 are read in the same clock (they are in the
// same word or in two consecutive words, one even and one odd), and two
// copies of both banks, one read for the top source line and one for the
// bottom one. Per output pixel:
//
//   acc(n) = offs_x + n * step_x                    (n = x - dst_x, 16.16)
//   i0 = clamp(acc >> 16, 0, src_w - 1), i1 = i0 + 1, except i1 = i0 when
//   acc < 0 or i0 = src_w - 1;  fx = bil ? (acc >> 8) & 255 : 0
//
// the four pixels decoded (formats as mst_rgb_layer: 0 XRGB8888,
// 1 ARGB8888, 2 ARGB8888 premultiplied, 3 RGB565, 4 ARGB1555; swap
// exchanges red and blue), then each channel, alpha too:
//
//   ht  = A * 256 + (B - A) * fx      (top line, i0 and i1)
//   hb  = C * 256 + (D - C) * fx      (bottom line)
//   out = (ht * 256 + (hb - ht) * fy + 32768) >> 16
//
// With fx = fy = 0 (nearest: the fetcher gives fy = 0 and the bottom
// line's slot = the top one's) out = A exactly: i0 is the nearest index of
// mst_rgb_layer, so the nearest layer of ABI 1.4 and earlier is drawn
// bit for bit. Output latency: 15 clocks after the pixel's stage 0 (the
// video's), 0 outside the layer.
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_bg_layer
(
	input             clk,        // pixel clock
	input             wclk,       // memory side clock

	// line memory write port (from the fetcher, wclk)
	input             we,
	input       [1:0] wslot,
	input       [9:0] wword,
	input      [63:0] wdata,

	// configuration (static during a frame)
	input       [2:0] fmt,
	input             swap,
	input             bil,        // bilinear (horizontal fraction used)
	input      [11:0] src_w,
	input      [11:0] dst_x,
	input      [12:0] dst_xe,     // dst_x + dst_w
	input      [31:0] offs_x,
	input      [31:0] step_x,

	// per line (valid from hc == 0)
	input             line_ok,    // layer enabled, line inside the layer, slots ready
	input       [1:0] slot_t,     // slots of the top and bottom source lines
	input       [1:0] slot_b,
	input       [2:0] poff_t,     // pixel offset of each line's start in its first word
	input       [2:0] poff_b,
	input       [7:0] fy,         // vertical fraction (0 when nearest)

	// position of the next pixel (0 when it starts a line)
	input      [11:0] hc_n,

	// pixel out, 15 clocks after stage 0
	output reg  [7:0] o_r,
	output reg  [7:0] o_g,
	output reg  [7:0] o_b,
	output reg  [7:0] o_a
);

wire b32 = ~fmt[2] & ~(fmt[1] & fmt[0]);   // 0, 1, 2

// stage 0: horizontal DDA (the comparisons are registered from hc_n)
reg         first = 0, inx = 0;
reg  [31:0] acc_r;
wire [31:0] acc = first ? offs_x : acc_r;
wire        in0 = line_ok && inx;

always @(posedge clk) begin
	first <= (hc_n == dst_x);
	inx   <= ({1'b0, hc_n} >= {1'b0, dst_x}) && ({1'b0, hc_n} < dst_xe);
	acc_r <= acc + step_x;
end

// stage 1
reg [31:0] acc1;
reg        in1;
always @(posedge clk) begin
	acc1 <= acc;
	in1  <= in0;
end

// stage 2: the two columns and the horizontal fraction; the per-line
// offsets plus a word's pixels (the next word's first pixel)
wire [11:0] wm1 = src_w - 1'd1;
reg  [11:0] i0, i1;
reg   [7:0] fx2;
reg   [3:0] pw_t, pw_b;
reg         in2;
always @(posedge clk) begin
	in2 <= in1;
	fx2 <= bil ? acc1[15:8] : 8'd0;
	if(acc1[31])                        begin i0 <= 0;   i1 <= 0;   end
	else if(acc1[31:16] >= {4'd0, wm1}) begin i0 <= wm1; i1 <= wm1; end
	else                                begin i0 <= acc1[27:16]; i1 <= acc1[27:16] + 1'd1; end
	pw_t <= {1'b0, poff_t} + (b32 ? 4'd2 : 4'd4);
	pw_b <= {1'b0, poff_b} + (b32 ? 4'd2 : 4'd4);
end

// stage 3: the pixels' positions in the lines. Pixel p = i + poff lies in
// word p >> sh (sh = 1 for 32-bit pixels, 2 for 16-bit ones); pn = i0 +
// poff + pixels per word lies in the word after i0's.
reg  [12:0] pa_t, pb_t, pa_b, pb_b, pn_t, pn_b;
reg   [7:0] fx3;
reg         in3;
always @(posedge clk) begin
	pa_t <= {1'b0, i0} + {10'd0, poff_t};
	pb_t <= {1'b0, i1} + {10'd0, poff_t};
	pa_b <= {1'b0, i0} + {10'd0, poff_b};
	pb_b <= {1'b0, i1} + {10'd0, poff_b};
	pn_t <= {1'b0, i0} + {9'd0, pw_t};
	pn_b <= {1'b0, i0} + {9'd0, pw_b};
	fx3  <= fx2;
	in3  <= in2;
end

// stage 4: RAM addresses (the M10K blocks' own address registers). Bank O
// holds word w0 >> 1 of the pair with i0's word w0 when it is odd, else
// w0 + 1; bank E the even one of w0 and w0 + 1: word (w0 + 1) >> 1.
function [10:0] word;           // word of pixel p
	input [12:0] p;
	input        w32;
	begin
		word = w32 ? p[11:1] : p[12:2];
	end
endfunction

function [2:0] sel;              // {word parity, pixel in the word}
	input [12:0] p;
	input        w32;
	begin
		sel = w32 ? {p[1], 1'b0, p[0]} : {p[2], p[1:0]};
	end
endfunction

wire [10:0] wa_t = word(pa_t, b32), wn_t = word(pn_t, b32);
wire [10:0] wa_b = word(pa_b, b32), wn_b = word(pn_b, b32);

reg  [10:0] ra_te, ra_to, ra_be, ra_bo;
reg   [2:0] sa_t4, sb_t4, sa_b4, sb_b4;
reg   [7:0] fx4;
reg         in4;
always @(posedge clk) begin
	ra_te <= {slot_t, wn_t[9:1]};
	ra_to <= {slot_t, wa_t[9:1]};
	ra_be <= {slot_b, wn_b[9:1]};
	ra_bo <= {slot_b, wa_b[9:1]};
	sa_t4 <= sel(pa_t, b32);
	sb_t4 <= sel(pb_t, b32);
	sa_b4 <= sel(pa_b, b32);
	sb_b4 <= sel(pb_b, b32);
	fx4   <= fx3;
	in4   <= in3;
end

wire [63:0] q_te, q_to, q_be, q_bo;
wire        we_e = we & ~wword[0];
wire        we_o = we &  wword[0];
wire [10:0] wa   = {wslot, wword[9:1]};

mst_ram #(.AW(11), .DW(64)) ram_te(.wclk(wclk), .rclk(clk), .we(we_e), .waddr(wa), .wdata(wdata), .raddr(ra_te), .q(q_te));
mst_ram #(.AW(11), .DW(64)) ram_to(.wclk(wclk), .rclk(clk), .we(we_o), .waddr(wa), .wdata(wdata), .raddr(ra_to), .q(q_to));
mst_ram #(.AW(11), .DW(64)) ram_be(.wclk(wclk), .rclk(clk), .we(we_e), .waddr(wa), .wdata(wdata), .raddr(ra_be), .q(q_be));
mst_ram #(.AW(11), .DW(64)) ram_bo(.wclk(wclk), .rclk(clk), .we(we_o), .waddr(wa), .wdata(wdata), .raddr(ra_bo), .q(q_bo));

// stage 5: q valid
reg  [2:0] sa_t5, sb_t5, sa_b5, sb_b5;
reg  [7:0] fx5;
reg        in5;
always @(posedge clk) begin
	sa_t5 <= sa_t4;
	sb_t5 <= sb_t4;
	sa_b5 <= sa_b4;
	sb_b5 <= sb_b4;
	fx5   <= fx4;
	in5   <= in4;
end

// stage 6: the four raw pixels
function [31:0] pick;
	input [63:0] e;
	input [63:0] od;
	input  [2:0] s;
	input        w32;
	reg   [63:0] w;
	begin
		w = s[2] ? od : e;
		if(w32) pick = s[0] ? w[63:32] : w[31:0];
		else    pick = {16'd0, w[{s[1:0], 4'b0000} +: 16]};
	end
endfunction

reg [31:0] pa6, pb6, pc6, pd6;
reg  [7:0] fx6;
reg        in6;
always @(posedge clk) begin
	pa6 <= pick(q_te, q_to, sa_t5, b32);
	pb6 <= pick(q_te, q_to, sb_t5, b32);
	pc6 <= pick(q_be, q_bo, sa_b5, b32);
	pd6 <= pick(q_be, q_bo, sb_b5, b32);
	fx6 <= fx5;
	in6 <= in5;
end

// stage 7: decoded to {a, r, g, b}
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

reg [31:0] da7, db7, dc7, dd7;
reg  [7:0] fx7;
reg        in7;
always @(posedge clk) begin
	da7 <= decode(pa6, fmt, swap);
	db7 <= decode(pb6, fmt, swap);
	dc7 <= decode(pc6, fmt, swap);
	dd7 <= decode(pd6, fmt, swap);
	fx7 <= fx6;
	in7 <= in6;
end

// stages 8 - 13: bilinear, per channel (c = 0 b, 1 g, 2 r, 3 a)
reg signed  [8:0] dt8[0:3], db8[0:3];
reg         [7:0] at8[0:3], ab8[0:3], fx8;
reg signed [17:0] pt9[0:3], pb9[0:3];
reg         [7:0] at9[0:3], ab9[0:3];
reg signed [17:0] ht10[0:3], hb10[0:3];
reg signed [17:0] d11[0:3], ht11[0:3];
reg signed [26:0] p12[0:3];
reg signed [17:0] ht12[0:3];
reg         [7:0] o13[0:3];
reg         [5:0] in_d;   // in_d[k] = stage 8 + k

always @(posedge clk) begin : bilin
	integer c;
	fx8  <= fx7;
	in_d <= {in_d[4:0], in7};
	for(c = 0; c < 4; c = c + 1) begin
		// 8: horizontal differences
		dt8[c] <= $signed({1'b0, db7[8*c +: 8]}) - $signed({1'b0, da7[8*c +: 8]});
		db8[c] <= $signed({1'b0, dd7[8*c +: 8]}) - $signed({1'b0, dc7[8*c +: 8]});
		at8[c] <= da7[8*c +: 8];
		ab8[c] <= dc7[8*c +: 8];
		// 9: horizontal products
		pt9[c] <= dt8[c] * $signed({1'b0, fx8});
		pb9[c] <= db8[c] * $signed({1'b0, fx8});
		at9[c] <= at8[c];
		ab9[c] <= ab8[c];
		// 10: horizontal results (0..65280)
		ht10[c] <= $signed({2'b00, at9[c], 8'd0}) + pt9[c];
		hb10[c] <= $signed({2'b00, ab9[c], 8'd0}) + pb9[c];
		// 11: vertical difference
		d11[c]  <= hb10[c] - ht10[c];
		ht11[c] <= ht10[c];
		// 12: vertical product
		p12[c]  <= d11[c] * $signed({1'b0, fy});
		ht12[c] <= ht11[c];
		// 13: result
		o13[c]  <= sum13(ht12[c], p12[c]);
	end
end

function [7:0] sum13;
	input signed [17:0] ht;
	input signed [26:0] p;
	reg   signed [27:0] s;
	begin
		s = $signed({ht, 8'd0}) + p + 28'sd32768;
		sum13 = s[23:16];
	end
endfunction

// stages 14 - 15: aligned with the video's output; 0 outside the layer
reg [31:0] o14;
always @(posedge clk) begin
	o14 <= in_d[5] ? {o13[3], o13[2], o13[1], o13[0]} : 32'd0;
	{o_a, o_r, o_g, o_b} <= o14;
end

endmodule
