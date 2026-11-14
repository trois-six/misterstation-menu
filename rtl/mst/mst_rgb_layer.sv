// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: RGB layer pixel path (UI and background layers).
//
// Holds four line slots of up to 1024 64-bit words each, written by the
// fetcher, and produces one pixel per clock with nearest-neighbour
// horizontal sampling:
//
//   acc(n) = offs_x + n * step_x            (n = x - dst_x, 16.16 fixed)
//   i      = clamp(acc >> 16, 0, src_w - 1) (acc < 0 gives 0)
//
// The vertical position (which source line sits in the slot) is the
// fetcher's business. Output latency: RGB_LAT clocks after hc.
//
// Formats (fmt): 0 XRGB8888, 1 ARGB8888, 2 ARGB8888 premultiplied,
// 3 RGB565, 4 ARGB1555. swap = 0: red in the high bits (0xAARRGGBB,
// RRRRRGGGGGGBBBBB); swap = 1: red and blue exchanged.
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_rgb_layer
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
	input      [11:0] src_w,
	input      [11:0] dst_x,
	input      [12:0] dst_xe,     // dst_x + dst_w
	input      [31:0] offs_x,
	input      [31:0] step_x,

	// per line (valid from hc == 0)
	input             line_ok,    // layer enabled, line inside the layer, slot ready
	input       [1:0] slot,
	input       [1:0] poff,       // pixel offset of the line start in its first word

	// pixel position (stage 0) and the next one
	input      [11:0] hc,
	input      [11:0] hc_n,

	// pixel out, RGB_LAT clocks after hc
	output reg  [7:0] o_r,
	output reg  [7:0] o_g,
	output reg  [7:0] o_b,
	output reg  [7:0] o_a
);

localparam RGB_LAT = 6;

wire bpp32 = ~fmt[2] & ~(fmt[1] & fmt[0]); // 0, 1, 2

// stage 0: horizontal DDA (the comparisons with hc are registered from hc_n)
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
reg        in1a;
always @(posedge clk) begin
	acc1 <= acc;
	in1a <= in0;
end

// stage 2: clamp to the source line
reg [11:0] idx1;
reg        in1;
always @(posedge clk) begin
	in1 <= in1a;
	if(acc1[31])                           idx1 <= 12'd0;
	else if(acc1[31:16] >= {4'd0, src_w})  idx1 <= src_w - 1'd1;
	else                                   idx1 <= acc1[27:16];
end

// stage 2: word address
wire [12:0] pix2 = {1'b0, idx1} + {11'd0, poff};
reg        in2;
reg  [1:0] sub2;
reg [11:0] raddr;
always @(posedge clk) begin
	in2  <= in1;
	sub2 <= bpp32 ? {1'b0, pix2[0]} : pix2[1:0];
	raddr <= {slot, bpp32 ? pix2[10:1] : pix2[11:2]};
end

wire [63:0] q;
mst_ram #(.AW(12), .DW(64)) ram
(
	.wclk(wclk), .rclk(clk),
	.we(we),
	.waddr({wslot, wword}),
	.wdata(wdata),
	.raddr(raddr),
	.q(q)
);

// stage 3: q valid; select the pixel
reg        in3;
reg  [1:0] sub3;
always @(posedge clk) begin
	in3  <= in2;
	sub3 <= sub2;
end

reg [31:0] px4;
reg        in4;
always @(posedge clk) begin
	in4 <= in3;
	if(bpp32) px4 <= sub3[0] ? q[63:32] : q[31:0];
	else case(sub3)
		2'd0: px4 <= {16'd0, q[15:0]};
		2'd1: px4 <= {16'd0, q[31:16]};
		2'd2: px4 <= {16'd0, q[47:32]};
		2'd3: px4 <= {16'd0, q[63:48]};
	endcase
end

// stage 4: decode
reg [7:0] r, g, b, a;
always @(*) begin
	r = 0; g = 0; b = 0; a = 0;
	case(fmt)
		3'd0, 3'd1, 3'd2: begin
			r = swap ? px4[7:0]   : px4[23:16];
			g = px4[15:8];
			b = swap ? px4[23:16] : px4[7:0];
			a = (fmt == 3'd0) ? 8'd255 : px4[31:24];
		end
		3'd3: begin
			r = swap ? {px4[4:0], px4[4:2]}     : {px4[15:11], px4[15:13]};
			g = {px4[10:5], px4[10:9]};
			b = swap ? {px4[15:11], px4[15:13]} : {px4[4:0], px4[4:2]};
			a = 8'd255;
		end
		3'd4: begin
			r = swap ? {px4[4:0], px4[4:2]}     : {px4[14:10], px4[14:12]};
			g = {px4[9:5], px4[9:7]};
			b = swap ? {px4[14:10], px4[14:12]} : {px4[4:0], px4[4:2]};
			a = px4[15] ? 8'd255 : 8'd0;
		end
		default: ;
	endcase
end

always @(posedge clk) begin
	if(in4) begin
		o_r <= r;
		o_g <= g;
		o_b <= b;
		o_a <= a;
	end
	else begin
		o_r <= 0;
		o_g <= 0;
		o_b <= 0;
		o_a <= 0;
	end
end

endmodule
