// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: video layer pixel path. Planar YUV 4:2:0 (I420)
// sampled bilinearly, then converted to RGB with a programmable matrix:
//
//   luma:   acc(n)  = offs_x  + n * step_x     (n = x - dst_x, 16.16)
//   chroma: cacc(n) = coffs_x + n * cstep_x
//   i0 = clamp(acc >> 16, 0, w - 1), i1 = i0 + 1 (i0 at the edges), f = acc[15:8]
//
//   y' = Y - y_off, u' = U - 128, v' = V - 128
//   R  = clamp((c_ry*y' + c_ru*u' + c_rv*v' + 4096) >> 13, 0, 255)  (and G, B)
//
// The coefficients are signed Q13 (8192 = 1.0). Output latency: YUV_LAT
// clocks after hc.
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_yuv_layer
(
	input             clk,        // pixel clock
	input             wclk,       // memory side clock

	// line memory write port (from the fetcher, wclk)
	input       [1:0] wdest,      // 0 Y, 1 U, 2 V
	input             we,
	input       [1:0] wslot,
	input       [7:0] wword,
	input      [63:0] wdata,

	// configuration (static during a frame)
	input      [11:0] src_w,      // luma
	input      [11:0] src_cw,     // chroma: (src_w + 1) >> 1
	input      [11:0] dst_x,
	input      [12:0] dst_xe,
	input      [31:0] offs_x,
	input      [31:0] step_x,
	input      [31:0] coffs_x,
	input      [31:0] cstep_x,
	input      [15:0] c_ry, c_ru, c_rv,
	input      [15:0] c_gy, c_gu, c_gv,
	input      [15:0] c_by, c_bu, c_bv,
	input       [7:0] y_off,

	// per line (valid from hc == 0): slots of the top and bottom source lines
	input             line_ok,
	input       [1:0] ys_top, ys_bot,
	input       [1:0] cs_top, cs_bot,
	input       [2:0] off_yt, off_yb, off_ut, off_ub, off_vt, off_vb,
	input       [7:0] fy,
	input       [7:0] cfy,

	// pixel position (stage 0) and the next one
	input      [11:0] hc,
	input      [11:0] hc_n,

	// pixel out, YUV_LAT clocks after hc
	output reg  [7:0] o_r,
	output reg  [7:0] o_g,
	output reg  [7:0] o_b,
	output reg        o_in
);

localparam YUV_LAT = 15;

// stage 0: horizontal DDAs (the comparisons with hc are registered from hc_n)
reg         first = 0, inx = 0;
reg  [31:0] acc_r, cacc_r;
wire [31:0] acc0  = first ? offs_x  : acc_r;
wire [31:0] cacc0 = first ? coffs_x : cacc_r;
wire        in00  = line_ok && inx;

always @(posedge clk) begin
	first  <= (hc_n == dst_x);
	inx    <= ({1'b0, hc_n} >= {1'b0, dst_x}) && ({1'b0, hc_n} < dst_xe);
	acc_r  <= acc0  + step_x;
	cacc_r <= cacc0 + cstep_x;
end

// stage 1
reg [31:0] acc, cacc;
reg        in0;
always @(posedge clk) begin
	acc  <= acc0;
	cacc <= cacc0;
	in0  <= in00;
end

// stage 2: sample positions
reg [11:0] yi0, yi1, ci0, ci1;
reg  [7:0] yfx, cfx;
reg        in1;

wire [11:0] wm1  = src_w  - 1'd1;
wire [11:0] cwm1 = src_cw - 1'd1;

always @(posedge clk) begin
	in1 <= in0;
	yfx <= acc[15:8];
	cfx <= cacc[15:8];

	if(acc[31])                         begin yi0 <= 0;   yi1 <= 0;   end
	else if(acc[31:16] >= {4'd0, wm1})  begin yi0 <= wm1; yi1 <= wm1; end
	else                                begin yi0 <= acc[27:16]; yi1 <= acc[27:16] + 1'd1; end

	if(cacc[31])                        begin ci0 <= 0;    ci1 <= 0;    end
	else if(cacc[31:16] >= {4'd0, cwm1}) begin ci0 <= cwm1; ci1 <= cwm1; end
	else                                begin ci0 <= cacc[27:16]; ci1 <= cacc[27:16] + 1'd1; end
end

// planes (stage 2 -> stage 11)
wire [7:0] y10, u10, v10;

mst_bilin_plane #(.WW(8)) plane_y
(
	.clk(clk), .wclk(wclk),
	.we(we && wdest == 2'd0),
	.wslot(wslot), .wword(wword), .wdata(wdata),
	.slot_top(ys_top), .slot_bot(ys_bot), .off_top(off_yt), .off_bot(off_yb), .fy(fy),
	.i0(yi0), .i1(yi1), .fx(yfx),
	.o(y10)
);

mst_bilin_plane #(.WW(7)) plane_u
(
	.clk(clk), .wclk(wclk),
	.we(we && wdest == 2'd1),
	.wslot(wslot), .wword(wword[6:0]), .wdata(wdata),
	.slot_top(cs_top), .slot_bot(cs_bot), .off_top(off_ut), .off_bot(off_ub), .fy(cfy),
	.i0(ci0), .i1(ci1), .fx(cfx),
	.o(u10)
);

mst_bilin_plane #(.WW(7)) plane_v
(
	.clk(clk), .wclk(wclk),
	.we(we && wdest == 2'd2),
	.wslot(wslot), .wword(wword[6:0]), .wdata(wdata),
	.slot_top(cs_top), .slot_bot(cs_bot), .off_top(off_vt), .off_bot(off_vb), .fy(cfy),
	.i0(ci0), .i1(ci1), .fx(cfx),
	.o(v10)
);

// inside flag: stage 2 -> stage 15
reg [12:0] in_d;
always @(posedge clk) in_d <= {in_d[11:0], in1};   // in_d[k] = stage k + 3

// stage 12: centred components
reg signed [8:0] ys, us, vs;
always @(posedge clk) begin
	ys <= $signed({1'b0, y10}) - $signed({1'b0, y_off});
	us <= $signed({1'b0, u10}) - 9'sd128;
	vs <= $signed({1'b0, v10}) - 9'sd128;
end

// stage 13: products
reg signed [24:0] p_ry, p_ru, p_rv, p_gy, p_gu, p_gv, p_by, p_bu, p_bv;
always @(posedge clk) begin
	p_ry <= $signed(c_ry) * ys;
	p_ru <= $signed(c_ru) * us;
	p_rv <= $signed(c_rv) * vs;
	p_gy <= $signed(c_gy) * ys;
	p_gu <= $signed(c_gu) * us;
	p_gv <= $signed(c_gv) * vs;
	p_by <= $signed(c_by) * ys;
	p_bu <= $signed(c_bu) * us;
	p_bv <= $signed(c_bv) * vs;
end

// stage 14: sums
reg signed [26:0] s_r, s_g, s_b;
always @(posedge clk) begin
	s_r <= p_ry + p_ru + p_rv + 27'sd4096;
	s_g <= p_gy + p_gu + p_gv + 27'sd4096;
	s_b <= p_by + p_bu + p_bv + 27'sd4096;
end

function [7:0] clamp13;
	input signed [26:0] s;
	reg   signed [13:0] t;
	begin
		t = s[26:13];
		if(t < 0)          clamp13 = 8'd0;
		else if(t > 255)   clamp13 = 8'd255;
		else               clamp13 = t[7:0];
	end
endfunction

// stage 15: clamp
always @(posedge clk) begin
	o_in <= in_d[11];
	if(in_d[11]) begin
		o_r <= clamp13(s_r);
		o_g <= clamp13(s_g);
		o_b <= clamp13(s_b);
	end
	else begin
		o_r <= 0;
		o_g <= 0;
		o_b <= 0;
	end
end

endmodule
