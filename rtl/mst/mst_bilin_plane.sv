// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: one 8-bit plane of the video layer, sampled
// bilinearly from two source lines (top and bottom) held in four line
// slots.
//
// A source line is stored in the slot the fetcher chose (mst_compositor
// finds slots by tag), as 64-bit words (8 samples), even
// words in bank E and odd words in bank O, so that the two horizontal
// neighbours i and i + 1 are always read in the same clock (they are either
// in the same word or in two consecutive words, one even and one odd). Each
// line is written into two copies of the memories, one read for the top
// line and one for the bottom line.
//
//   h_top = A_top * 256 + (B_top - A_top) * fx
//   h_bot = A_bot * 256 + (B_bot - A_bot) * fx
//   out   = (h_top * 256 + (h_bot - h_top) * fy + 32768) >> 16
//
// where A/B are the samples at i0 and i1 (i1 = i0 + 1, or i0 at the right
// edge and left of the line), fx/fy the 8-bit fractions. Input at stage 1
// (i0, i1, fx registered by the caller), output at stage 10.
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_bilin_plane #(
	parameter WW = 8   // bits of the word index within a line (Y: 8, chroma: 7)
)
(
	input              clk,        // pixel clock
	input              wclk,       // memory side clock

	// write port (wclk): one 64-bit word into slot/word
	input              we,
	input        [1:0] wslot,
	input     [WW-1:0] wword,
	input       [63:0] wdata,

	// per line: slots of the top and bottom source lines
	input        [1:0] slot_top,
	input        [1:0] slot_bot,
	input        [2:0] off_top,   // byte offset of the line start in its first word
	input        [2:0] off_bot,
	input        [7:0] fy,

	// stage 1
	input       [11:0] i0,
	input       [11:0] i1,
	input        [7:0] fx,

	// stage 10
	output reg   [7:0] o
);

localparam AW = WW + 1;   // 2 bits of slot + WW - 1 bits of word pair

// stage 2: addresses
wire [12:0] pa_t = {1'b0, i0} + {10'd0, off_top};
wire [12:0] pb_t = {1'b0, i1} + {10'd0, off_top};
wire [12:0] pa_b = {1'b0, i0} + {10'd0, off_bot};
wire [12:0] pb_b = {1'b0, i1} + {10'd0, off_bot};

wire [9:0] wa_t = pa_t[12:3];
wire [9:0] wb_t = pb_t[12:3];
wire [9:0] wa_b = pa_b[12:3];
wire [9:0] wb_b = pb_b[12:3];

// the next word (off < 8, so off + 8 is {1, off}): one adder, not two
wire [12:0] pa_t8 = {1'b0, i0} + {9'd0, 1'b1, off_top};
wire [12:0] pa_b8 = {1'b0, i0} + {9'd0, 1'b1, off_bot};
wire [9:0] wa_t1 = pa_t8[12:3];
wire [9:0] wa_b1 = pa_b8[12:3];

reg [AW-1:0] ra_te, ra_to, ra_be, ra_bo;
reg    [3:0] sa_t2, sb_t2, sa_b2, sb_b2;   // {word parity, byte}
reg    [7:0] fx2;

always @(posedge clk) begin
	ra_te <= {slot_top, wa_t1[WW-1:1]};
	ra_to <= {slot_top, wa_t[WW-1:1]};
	ra_be <= {slot_bot, wa_b1[WW-1:1]};
	ra_bo <= {slot_bot, wa_b[WW-1:1]};
	sa_t2 <= {wa_t[0], pa_t[2:0]};
	sb_t2 <= {wb_t[0], pb_t[2:0]};
	sa_b2 <= {wa_b[0], pa_b[2:0]};
	sb_b2 <= {wb_b[0], pb_b[2:0]};
	fx2   <= fx;
end

wire [63:0] q_te, q_to, q_be, q_bo;

mst_ram #(.AW(AW), .DW(64)) ram_te(.wclk(wclk), .rclk(clk), .we(we & ~wword[0]), .waddr({wslot, wword[WW-1:1]}), .wdata(wdata), .raddr(ra_te), .q(q_te));
mst_ram #(.AW(AW), .DW(64)) ram_to(.wclk(wclk), .rclk(clk), .we(we &  wword[0]), .waddr({wslot, wword[WW-1:1]}), .wdata(wdata), .raddr(ra_to), .q(q_to));
mst_ram #(.AW(AW), .DW(64)) ram_be(.wclk(wclk), .rclk(clk), .we(we & ~wword[0]), .waddr({wslot, wword[WW-1:1]}), .wdata(wdata), .raddr(ra_be), .q(q_be));
mst_ram #(.AW(AW), .DW(64)) ram_bo(.wclk(wclk), .rclk(clk), .we(we &  wword[0]), .waddr({wslot, wword[WW-1:1]}), .wdata(wdata), .raddr(ra_bo), .q(q_bo));

// stage 3: q valid
reg [3:0] sa_t3, sb_t3, sa_b3, sb_b3;
reg [7:0] fx3;
always @(posedge clk) begin
	sa_t3 <= sa_t2;
	sb_t3 <= sb_t2;
	sa_b3 <= sa_b2;
	sb_b3 <= sb_b2;
	fx3   <= fx2;
end

function [7:0] pick;
	input [63:0] e;
	input [63:0] od;
	input  [3:0] s;
	reg   [63:0] w;
	begin
		w = s[3] ? od : e;
		pick = w[{s[2:0], 3'b000} +: 8];
	end
endfunction

// stage 4: samples
reg [7:0] at4, bt4, ab4, bb4, fx4;
always @(posedge clk) begin
	at4 <= pick(q_te, q_to, sa_t3);
	bt4 <= pick(q_te, q_to, sb_t3);
	ab4 <= pick(q_be, q_bo, sa_b3);
	bb4 <= pick(q_be, q_bo, sb_b3);
	fx4 <= fx3;
end

// stage 5: horizontal differences
reg signed [8:0] dt5, db5;
reg        [7:0] at5, ab5, fx5;
always @(posedge clk) begin
	dt5 <= $signed({1'b0, bt4}) - $signed({1'b0, at4});
	db5 <= $signed({1'b0, bb4}) - $signed({1'b0, ab4});
	at5 <= at4;
	ab5 <= ab4;
	fx5 <= fx4;
end

// stage 6: horizontal products
reg signed [17:0] pt6, pb6;
reg        [7:0]  at6, ab6;
always @(posedge clk) begin
	pt6 <= dt5 * $signed({1'b0, fx5});
	pb6 <= db5 * $signed({1'b0, fx5});
	at6 <= at5;
	ab6 <= ab5;
end

// stage 7: horizontal results (0..65280)
reg signed [17:0] ht7, hb7;
always @(posedge clk) begin
	ht7 <= $signed({2'b00, at6, 8'd0}) + pt6;
	hb7 <= $signed({2'b00, ab6, 8'd0}) + pb6;
end

// stage 8: vertical difference
reg signed [17:0] d8, ht8;
always @(posedge clk) begin
	d8  <= hb7 - ht7;
	ht8 <= ht7;
end

// stage 9: vertical product
reg signed [26:0] p9;
reg signed [17:0] ht9;
always @(posedge clk) begin
	p9  <= d8 * $signed({1'b0, fy});
	ht9 <= ht8;
end

// stage 10: result
wire signed [27:0] sum10 = $signed({ht9, 8'd0}) + p9 + 28'sd32768;
always @(posedge clk) o <= sum10[23:16];

endmodule
