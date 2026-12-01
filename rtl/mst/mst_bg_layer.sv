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
// exchanges red and blue), then each channel, alpha too (mst_sampler, which
// the sprite layer's row cache feeds too, ABI 1.6):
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
	output      [7:0] o_r,
	output      [7:0] o_g,
	output      [7:0] o_b,
	output      [7:0] o_a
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

// stages 7 - 15: decoded and interpolated (mst_sampler, without the
// sprite formats: 5 - 7 decode to 0, as they always did here)
mst_sampler #(.SPR(0)) sampler
(
	.clk(clk),
	.wclk(wclk), .pwe(1'b0), .pwaddr(9'd0), .pwdata(64'd0),
	.ta(pa6), .tb(pb6), .tc(pc6), .td(pd6),
	.fx(fx6), .fy(fy), .fmt(fmt), .swap(swap), .pal(2'd0), .in(in6),
	.o_r(o_r), .o_g(o_g), .o_b(o_b), .o_a(o_a)
);

endmodule
