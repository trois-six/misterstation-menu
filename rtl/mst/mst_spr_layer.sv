// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: the sprite layer's pixel side (ABI 1.6).
//
// Memories (written by the memory side, mst_spr_fetch and the compositor):
//
//   * the span table: 4 lines x 8 spans, the records of the lines the
//     fetcher has prepared (destination, horizontal DDA, format, opacity,
//     the cache entries of the top and bottom rows, their pixel offsets,
//     fy);
//   * the row cache's data: 32 entries of 128 64-bit words, even and odd
//     words in two banks (the horizontal neighbours i and i + 1 read in
//     one clock, as mst_bg_layer), and two copies, one read for the top row
//     and one for the bottom row;
//   * the sprites' palettes (in mst_sampler).
//
// When a line's state arrives (ld_go, in the horizontal blank before it),
// its spans are loaded from the span table into a shift register, the
// first span at its head. At the line's start the walker is armed if the
// line has sprites (line_en) and the load is complete. Then at each pixel
// x of the line:
//
//   * when the head span's dst_x <= x, it becomes the current span (the
//     shift register moves on: one span a pixel), its DDA starts at its
//     offs_x and it draws from x on until its dst_x + dst_w, cutting the
//     span before it;
//   * else the current span goes on: acc += step_x.
//
// (The compares are registered from hc_n, for the head and the next span:
// a span starting right after another one needs no extra clock.) The
// pixel's span gives the rest: the columns i0, i1 and fx from acc (the
// background's rules, src_w from the span), the cache words of both rows,
// the four raw texels, and the sampler decodes and interpolates them with
// the span's format, swap, palette and fy. A span whose rows have not
// landed (its bit of the line's mask clear) draws nothing (in = 0): the
// cache never stalls the line, a late sprite is left out of it.
//
// Output, 17 clocks after the pixel's stage 0: {a, r, g, b}, the span's
// opacity and whether it is premultiplied (formats 2 and 7); all 0 outside
// the spans.
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_spr_layer
(
	input             clk,          // pixel clock
	input             wclk,         // memory side clock

	// the row cache's data (wclk): {entry, word}
	input             we,
	input      [11:0] waddr,
	input      [63:0] wdata,

	// the span table (wclk): {line[1:0], span}
	input             swe,
	input       [4:0] swaddr,
	input     [139:0] swdata,

	// palettes (wclk): {palette, index[7:1]}
	input             pwe,
	input       [8:0] pwaddr,
	input      [63:0] pwdata,

	// a line's state has arrived (clk): load its spans
	input             ld_go,
	input       [1:0] ld_slot,      // its line, modulo 4
	input       [3:0] ld_n,         // its spans
	input       [7:0] ld_mask,      // the spans whose rows have landed

	// a line starts (the clock before its first pixel's stage 0)
	input             lstart,
	input             line_en,      // the loaded state is this line's, with sprites
	input             act,          // stage 0 is an active pixel (de0)
	input      [11:0] hc_n,         // position of the next pixel

	// stage 17
	output      [7:0] o_r,
	output      [7:0] o_g,
	output      [7:0] o_b,
	output      [7:0] o_a,
	output reg  [7:0] o_op = 0,
	output reg        o_pm = 0
);

////////////////////////////  span records  ////////////////////////////

localparam SW = 140;

// record fields
function [11:0] f_x0;   input [SW-1:0] r; f_x0   = r[11:0];    endfunction
function [12:0] f_x1;   input [SW-1:0] r; f_x1   = r[24:12];   endfunction
function [31:0] f_ox;   input [SW-1:0] r; f_ox   = r[56:25];   endfunction
function [31:0] f_sx;   input [SW-1:0] r; f_sx   = r[88:57];   endfunction

// the per-pixel part of a record: wm1, fmt, swap, bil, pal, op, e_t, e_b,
// poff_t, poff_b, fy (bits 139:89)
localparam PW = SW - 89;

wire [SW-1:0] sq;
reg     [4:0] sra = 0;
mst_ram #(.AW(5), .DW(SW)) spans
(
	.wclk(wclk), .rclk(clk),
	.we(swe), .waddr(swaddr), .wdata(swdata),
	.raddr(sra), .q(sq)
);

// the shift register: record, valid (k < n), ready (mask[k])
reg [SW-1:0] sr[0:7];
reg    [7:0] sv = 0, sk = 0;

// loader: 8 reads, the data two clocks after each
reg  [3:0] lc = 4'd15;
reg  [3:0] ln = 0;
reg  [7:0] lm = 0;
reg        loaded = 0;
reg  [1:0] lslot = 0;

////////////////////////////  walker (stage 0)  ////////////////////////////

reg          on = 0;
reg          cmp0 = 0, cmp1 = 0, shf = 0;
reg   [13:0] dd0 = 0, dd1 = 0;      // dst_x + dst_w - x, signed, for the head and the next span
reg   [13:0] rem = 0;               // pixels left in the current span, from this one
reg   [31:0] acc_r = 0;
reg   [31:0] csx = 0;               // the current span's step_x
reg [PW-1:0] cpx = 0;               // and its per-pixel fields
reg          crd = 0;               // its rows have landed

wire        sw0  = on && act && (shf ? cmp1 : cmp0);
wire [13:0] dsel = shf ? dd1 : dd0;

// stage 1
reg   [31:0] acc1 = 0;
reg [PW-1:0] px1 = 0;
reg          in1 = 0;

always @(posedge clk) begin : walker
	integer i;
	reg shift_w, shift_l;

	shift_w = sw0;
	shift_l = 0;

	// the line's state: load its spans (a line being shown has its own)
	if(ld_go) begin
		lc     <= 0;
		ln     <= ld_n;
		lm     <= ld_mask;
		lslot  <= ld_slot;
		loaded <= 0;
	end
	else if(lc != 4'd15) begin
		if(lc < 4'd8) sra <= {lslot, lc[2:0]};
		if(lc >= 4'd2 && lc < 4'd10) shift_l = 1;
		if(lc == 4'd11) loaded <= 1;
		lc <= lc + 1'd1;
	end

	if(shift_w || shift_l) begin
		for(i = 0; i < 7; i = i + 1) begin
			sr[i] <= sr[i+1];
			sv[i] <= sv[i+1];
			sk[i] <= sk[i+1];
		end
		sr[7] <= sq;
		sv[7] <= shift_l && ({1'b0, lc - 4'd2} < {1'b0, ln});
		sk[7] <= shift_l && lm[lc - 4'd2];
	end

	// the compares for the next pixel (x = hc_n), for the head and, if it
	// moves on now, for the span after it
	cmp0 <= sv[0] && f_x0(sr[0]) <= hc_n;
	cmp1 <= sv[1] && f_x0(sr[1]) <= hc_n;
	dd0  <= {1'b0, f_x1(sr[0])} - {2'b00, hc_n};
	dd1  <= {1'b0, f_x1(sr[1])} - {2'b00, hc_n};
	shf  <= shift_w;

	if(lstart) begin
		on  <= line_en && loaded;
		rem <= 0;
		crd <= 0;
	end
	else if(sw0) begin
		// the head span starts at this pixel
		acc1  <= f_ox(sr[0]);
		acc_r <= f_ox(sr[0]) + f_sx(sr[0]);
		csx   <= f_sx(sr[0]);
		cpx   <= sr[0][SW-1:89];
		crd   <= sk[0];
		px1   <= sr[0][SW-1:89];
		in1   <= !dsel[13] && dsel != 14'd0 && sk[0];
		rem   <= dsel - 1'd1;
	end
	else begin
		acc1  <= acc_r;
		acc_r <= acc_r + csx;
		px1   <= cpx;
		in1   <= on && act && crd && !rem[13] && rem != 14'd0;
		if(!rem[13] && rem != 14'd0) rem <= rem - 1'd1;
	end
end

////////////////////////////  sampling (stages 2 - 6)  ////////////////////////////

// per-pixel fields
function [11:0] p_wm1;  input [PW-1:0] p; p_wm1  = p[11:0];   endfunction
function  [2:0] p_fmt;  input [PW-1:0] p; p_fmt  = p[14:12];  endfunction
function        p_swap; input [PW-1:0] p; p_swap = p[15];     endfunction
function        p_bil;  input [PW-1:0] p; p_bil  = p[16];     endfunction
function  [1:0] p_pal;  input [PW-1:0] p; p_pal  = p[18:17];  endfunction
function  [7:0] p_op;   input [PW-1:0] p; p_op   = p[26:19];  endfunction
function  [4:0] p_et;   input [PW-1:0] p; p_et   = p[31:27];  endfunction
function  [4:0] p_eb;   input [PW-1:0] p; p_eb   = p[36:32];  endfunction
function  [2:0] p_ot;   input [PW-1:0] p; p_ot   = p[39:37];  endfunction
function  [2:0] p_ob;   input [PW-1:0] p; p_ob   = p[42:40];  endfunction
function  [7:0] p_fy;   input [PW-1:0] p; p_fy   = p[50:43];  endfunction

// pixel size: 2 32-bit, 1 16-bit, 0 8-bit
function [1:0] psz;
	input [2:0] f;
	begin
		psz = (f <= 3'd2) ? 2'd2 : (f <= 3'd5) ? 2'd1 : 2'd0;
	end
endfunction

// stage 2: the two columns, the horizontal fraction, the rows' offsets plus
// a word's pixels (the next word's first pixel)
reg   [11:0] i0, i1;
reg    [7:0] fx2;
reg    [3:0] pw_t, pw_b;
reg [PW-1:0] px2;
reg          in2;
always @(posedge clk) begin
	in2  <= in1;
	px2  <= px1;
	fx2  <= p_bil(px1) ? acc1[15:8] : 8'd0;
	if(acc1[31])                               begin i0 <= 0;           i1 <= 0;           end
	else if(acc1[31:16] >= {4'd0, p_wm1(px1)}) begin i0 <= p_wm1(px1);  i1 <= p_wm1(px1);  end
	else                                       begin i0 <= acc1[27:16]; i1 <= acc1[27:16] + 1'd1; end
	case(psz(p_fmt(px1)))
		2'd2:    begin pw_t <= {1'b0, p_ot(px1)} + 4'd2; pw_b <= {1'b0, p_ob(px1)} + 4'd2; end
		2'd1:    begin pw_t <= {1'b0, p_ot(px1)} + 4'd4; pw_b <= {1'b0, p_ob(px1)} + 4'd4; end
		default: begin pw_t <= {1'b0, p_ot(px1)} + 4'd8; pw_b <= {1'b0, p_ob(px1)} + 4'd8; end
	endcase
end

// stage 3: the pixels' positions in their rows; pn = i0 + offset + a
// word's pixels lies in the word after i0's
reg   [12:0] pa_t, pb_t, pa_b, pb_b, pn_t, pn_b;
reg    [7:0] fx3;
reg [PW-1:0] px3;
reg          in3;
always @(posedge clk) begin
	pa_t <= {1'b0, i0} + {10'd0, p_ot(px2)};
	pb_t <= {1'b0, i1} + {10'd0, p_ot(px2)};
	pa_b <= {1'b0, i0} + {10'd0, p_ob(px2)};
	pb_b <= {1'b0, i1} + {10'd0, p_ob(px2)};
	pn_t <= {1'b0, i0} + {9'd0, pw_t};
	pn_b <= {1'b0, i0} + {9'd0, pw_b};
	fx3  <= fx2;
	px3  <= px2;
	in3  <= in2;
end

// stage 4: cache addresses {entry, word >> 1}: bank O holds word w0 of
// i0 when it is odd, else w0 + 1; bank E the even one of w0 and w0 + 1
function [6:0] word;            // word of pixel p in its row
	input [12:0] p;
	input  [1:0] z;
	begin
		word = (z == 2'd2) ? p[7:1] : (z == 2'd1) ? p[8:2] : p[9:3];
	end
endfunction

function [3:0] sel;             // {word parity, pixel in the word}
	input [12:0] p;
	input  [1:0] z;
	begin
		sel = (z == 2'd2) ? {p[1], 2'b00, p[0]} : (z == 2'd1) ? {p[2], 1'b0, p[1:0]} : {p[3], p[2:0]};
	end
endfunction

wire [1:0] z3 = psz(p_fmt(px3));
wire [6:0] wa_t = word(pa_t, z3), wn_t = word(pn_t, z3);
wire [6:0] wa_b = word(pa_b, z3), wn_b = word(pn_b, z3);

reg  [10:0] ra_te, ra_to, ra_be, ra_bo;
reg   [3:0] sa_t4, sb_t4, sa_b4, sb_b4;
reg   [7:0] fx4;
reg [PW-1:0] px4;
reg         in4;
always @(posedge clk) begin
	ra_te <= {p_et(px3), wn_t[6:1]};
	ra_to <= {p_et(px3), wa_t[6:1]};
	ra_be <= {p_eb(px3), wn_b[6:1]};
	ra_bo <= {p_eb(px3), wa_b[6:1]};
	sa_t4 <= sel(pa_t, z3);
	sb_t4 <= sel(pb_t, z3);
	sa_b4 <= sel(pa_b, z3);
	sb_b4 <= sel(pb_b, z3);
	fx4   <= fx3;
	px4   <= px3;
	in4   <= in3;
end

wire [63:0] q_te, q_to, q_be, q_bo;
wire        we_e = we & ~waddr[0];
wire        we_o = we &  waddr[0];
wire [10:0] wa   = {waddr[11:7], waddr[6:1]};

mst_ram #(.AW(11), .DW(64)) ram_te(.wclk(wclk), .rclk(clk), .we(we_e), .waddr(wa), .wdata(wdata), .raddr(ra_te), .q(q_te));
mst_ram #(.AW(11), .DW(64)) ram_to(.wclk(wclk), .rclk(clk), .we(we_o), .waddr(wa), .wdata(wdata), .raddr(ra_to), .q(q_to));
mst_ram #(.AW(11), .DW(64)) ram_be(.wclk(wclk), .rclk(clk), .we(we_e), .waddr(wa), .wdata(wdata), .raddr(ra_be), .q(q_be));
mst_ram #(.AW(11), .DW(64)) ram_bo(.wclk(wclk), .rclk(clk), .we(we_o), .waddr(wa), .wdata(wdata), .raddr(ra_bo), .q(q_bo));

// stage 5: q valid
reg   [3:0] sa_t5, sb_t5, sa_b5, sb_b5;
reg   [7:0] fx5;
reg [PW-1:0] px5;
reg         in5;
always @(posedge clk) begin
	sa_t5 <= sa_t4;
	sb_t5 <= sb_t4;
	sa_b5 <= sa_b4;
	sb_b5 <= sb_b4;
	fx5   <= fx4;
	px5   <= px4;
	in5   <= in4;
end

// stage 6: the four raw texels
function [31:0] pick;
	input [63:0] e;
	input [63:0] od;
	input  [3:0] s;
	input  [1:0] z;
	reg   [63:0] w;
	begin
		w = s[3] ? od : e;
		if(z == 2'd2)      pick = s[0] ? w[63:32] : w[31:0];
		else if(z == 2'd1) pick = {16'd0, w[{s[1:0], 4'b0000} +: 16]};
		else               pick = {24'd0, w[{s[2:0], 3'b000} +: 8]};
	end
endfunction

wire [1:0] z5 = psz(p_fmt(px5));
reg  [31:0] ta6, tb6, tc6, td6;
reg   [7:0] fx6;
reg [PW-1:0] px6;
reg         in6;
always @(posedge clk) begin
	ta6 <= pick(q_te, q_to, sa_t5, z5);
	tb6 <= pick(q_te, q_to, sb_t5, z5);
	tc6 <= pick(q_be, q_bo, sa_b5, z5);
	td6 <= pick(q_be, q_bo, sb_b5, z5);
	fx6 <= fx5;
	px6 <= px5;
	in6 <= in5;
end

// stages 7 - 17: decoded and interpolated
mst_sampler #(.SPR(1)) sampler
(
	.clk(clk),
	.wclk(wclk), .pwe(pwe), .pwaddr(pwaddr), .pwdata(pwdata),
	.ta(ta6), .tb(tb6), .tc(tc6), .td(td6),
	.fx(fx6), .fy(p_fy(px6)), .fmt(p_fmt(px6)), .swap(p_swap(px6)), .pal(p_pal(px6)), .in(in6),
	.o_r(o_r), .o_g(o_g), .o_b(o_b), .o_a(o_a)
);

// the opacity and the premultiplied flag beside the sampler (stage 7 -
// 17); 0 outside the spans
(* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg [8:0] opd[0:9];
always @(posedge clk) begin : opdelay
	integer i;
	opd[0] <= in6 ? {p_fmt(px6) == 3'd2 || p_fmt(px6) == 3'd7, p_op(px6)} : 9'd0;
	for(i = 1; i < 10; i = i + 1) opd[i] <= opd[i-1];
	{o_pm, o_op} <= opd[9];
end

endmodule
