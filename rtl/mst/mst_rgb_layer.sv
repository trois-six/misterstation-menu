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
// RRRRRGGGGGGBBBBB); swap = 1: red and blue exchanged. With PAL (the UI
// layer), pal = 1 selects 8-bit indices into a 256-entry palette of
// 0x00RRGGBB (Main's 8 bpp framebuffer, as the scaler shows it: opaque,
// no swap), written two entries per word as the Template's sys_top
// loads it into ascal.
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_rgb_layer #(
	parameter PAL = 0
)
(
	input             clk,        // pixel clock
	input             wclk,       // memory side clock

	// line memory write port (from the fetcher, wclk)
	input             we,
	input       [1:0] wslot,
	input       [9:0] wword,
	input      [63:0] wdata,

	// palette write port (wclk, PAL only): entries 2 * pwaddr (bits 23:0)
	// and 2 * pwaddr + 1 (bits 47:24)
	input             pwe,
	input       [6:0] pwaddr,
	input      [47:0] pwdata,

	// configuration (static during a frame)
	input       [2:0] fmt,
	input             pal,
	input             swap,
	input      [11:0] src_w,
	input      [11:0] dst_x,
	input      [12:0] dst_xe,     // dst_x + dst_w
	input      [31:0] offs_x,
	input      [31:0] step_x,

	// per line (valid from hc == 0)
	input             line_ok,    // layer enabled, line inside the layer, slot ready
	input       [1:0] slot,
	input       [2:0] poff,       // pixel offset of the line start in its first word

	// pixel position (stage 0) and the next one
	input      [11:0] hc,
	input      [11:0] hc_n,

	// pixel out, RGB_LAT clocks after hc
	output reg  [7:0] o_r,
	output reg  [7:0] o_g,
	output reg  [7:0] o_b,
	output reg  [7:0] o_a
);

// RGB_LAT = 7

wire pal8  = (PAL != 0) && pal;
wire bpp32 = ~pal8 & ~fmt[2] & ~(fmt[1] & fmt[0]); // 0, 1, 2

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
wire [12:0] pix2 = {1'b0, idx1} + {10'd0, poff};
reg        in2;
reg  [2:0] sub2;
reg [11:0] raddr;
always @(posedge clk) begin
	in2  <= in1;
	sub2 <= pal8 ? pix2[2:0] : bpp32 ? {2'b00, pix2[0]} : {1'b0, pix2[1:0]};
	raddr <= {slot, pal8 ? pix2[12:3] : bpp32 ? pix2[10:1] : pix2[11:2]};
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
reg  [2:0] sub3;
always @(posedge clk) begin
	in3  <= in2;
	sub3 <= sub2;
end

reg [31:0] px4;
reg        in4;
always @(posedge clk) begin
	in4 <= in3;
	if(pal8) px4 <= {24'd0, q[{sub3, 3'b000} +: 8]};
	else if(bpp32) px4 <= sub3[0] ? q[63:32] : q[31:0];
	else case(sub3[1:0])
		2'd0: px4 <= {16'd0, q[15:0]};
		2'd1: px4 <= {16'd0, q[31:16]};
		2'd2: px4 <= {16'd0, q[47:32]};
		2'd3: px4 <= {16'd0, q[63:48]};
	endcase
end

// stage 4: the palette entry of an 8-bit pixel (read in stage 4, valid in
// stage 5), the other formats wait a clock
reg [31:0] px5;
reg        in5, lsb5;
always @(posedge clk) begin
	in5  <= in4;
	px5  <= px4;
	lsb5 <= px4[0];
end

wire [47:0] pq;
generate if(PAL) begin : palette
	mst_ram #(.AW(7), .DW(48)) pram
	(
		.wclk(wclk), .rclk(clk),
		.we(pwe), .waddr(pwaddr), .wdata(pwdata),
		.raddr(px4[7:1]), .q(pq)
	);
end
else begin : no_palette
	assign pq = 48'd0;
end
endgenerate

// stage 5: decode
reg [7:0] r, g, b, a;
always @(*) begin
	r = 0; g = 0; b = 0; a = 0;
	if(pal8) begin
		{r, g, b} = lsb5 ? pq[47:24] : pq[23:0];
		a = 8'd255;
	end
	else case(fmt)
		3'd0, 3'd1, 3'd2: begin
			r = swap ? px5[7:0]   : px5[23:16];
			g = px5[15:8];
			b = swap ? px5[23:16] : px5[7:0];
			a = (fmt == 3'd0) ? 8'd255 : px5[31:24];
		end
		3'd3: begin
			r = swap ? {px5[4:0], px5[4:2]}     : {px5[15:11], px5[15:13]};
			g = {px5[10:5], px5[10:9]};
			b = swap ? {px5[15:11], px5[15:13]} : {px5[4:0], px5[4:2]};
			a = 8'd255;
		end
		3'd4: begin
			r = swap ? {px5[4:0], px5[4:2]}     : {px5[14:10], px5[14:12]};
			g = {px5[9:5], px5[9:7]};
			b = swap ? {px5[14:10], px5[14:12]} : {px5[4:0], px5[4:2]};
			a = px5[15] ? 8'd255 : 8'd0;
		end
		default: ;
	endcase
end

always @(posedge clk) begin
	if(in5) begin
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
