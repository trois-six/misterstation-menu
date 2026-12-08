// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: the rasterizer's turned triangles (the AFFINE
// op, phase P3 of MiSTerStation's docs/research/mister-fpga-rasterizer.md;
// docs/rasterizer.md). For one AFFINE quad in one band, handed over by the
// sequencer once the pixel pipeline's queue is empty:
//
//   * the quad's row table entries of the band's rows (32 bytes a row: the
//     span [x0, x1) in page coordinates, the 32.32 texel coordinates at x0)
//     read in one burst into a small RAM;
//   * the band in column chunks of 64, 32 or 16 pixels (from the steps:
//     a chunk's rows span at most about 128 texels across, the cache's
//     reach), each row's pixels inside the chunk in order, its next
//     pixel's column and coordinates written back to the small RAM for
//     the next chunk: the rows of a band reuse the tiles the rows above
//     them read; the coordinates stepped by su and sv, pixel after pixel
//     of a row (64-bit adds, the software's i64 steps), the taps as the
//     software's
//     Sampler::taps (GL_LINEAR: (t >> 24) - 128 as 24.8, clamped; nearest:
//     t >> 32 clamped), the four texels from a 2D texel cache, handed to
//     the pixel pipeline's lerp stages (mst_rast_pix, stage 6), which tint,
//     blend and write them as a QUAD's;
//   * the texel cache: 128 tiles of 16 x 8 texels, direct mapped (the slot
//     is the tile's column's low 3 bits and its row's low 4: 128 texels
//     each way; the tag the quad's number and the high bits), each tile
//     in four banks by the texels'
//     column and row parities, so that a bilinear pixel's four texels (two
//     columns, two rows: one of each parity, or one texel twice where the
//     taps are clamped) are read in one clock, one from each bank. Four
//     copies of the tags, one per texel of a pixel. Cleared at each frame.
//   * a miss: the pixel and those behind it are dropped from the cache's
//     stages, the missing tile is read (its rows' bursts, 8 or 9 beats,
//     columns and rows past the texture's left out), its tag written, and
//     the pixel issued again. The tiles of a pixel lie in four different
//     slots: a pixel's own fill never evicts another of its tiles.
//
// A row starts only once no pixel of its band row is in the pixel
// pipeline (an earlier quad's), and the band copy is not being written
// out; the cache's own pixels of a row go back to back.
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_rast_aff
(
	input             clk,
	input             reset,
	input             clr,          // the frame starts: the tags cleared (256 clocks)
	output            clr_busy,

	// the quad and the band's rows, from the sequencer (go: one clock)
	input             go,
	output reg        busy = 0,     // from go until its last pixel has been handed over
	input       [7:0] q_id,         // the quad's number (the tags)
	input      [31:0] q_tab,        // the first row's entry (8-byte aligned)
	input       [4:0] q_rows,       // rows (1 - 16)
	input       [3:0] q_ry0,        // the first row's row in the band
	input      [11:0] q_px0,        // the box's columns [px0, px1), page coordinates
	input      [11:0] q_px1,
	input      [11:0] q_ax,         // the area's first column (page)
	input      [63:0] q_su,
	input      [63:0] q_sv,
	input      [31:0] q_base,
	input      [15:0] q_stride,
	input      [11:0] q_w,
	input      [11:0] q_h,
	input             q_lin,
	input             q_xrgb,

	// the pixel pipeline
	input      [15:0] row_busy,     // its band rows with a pixel in flight
	input             front_busy,   // its stages 1 - 5 hold a pixel
	input             band_busy,    // the band copy being drawn is being written out
	output reg        o_v = 0,      // a pixel for stage 6
	output reg  [3:0] o_ry = 0,
	output reg [10:0] o_x = 0,      // area-relative column
	output reg [31:0] o_t00 = 0,    // texels, 0xAARRGGBB: (a, r0), (b, r0), (a, r1), (b, r1)
	output reg [31:0] o_t01 = 0,
	output reg [31:0] o_t10 = 0,
	output reg [31:0] o_t11 = 0,
	output reg  [7:0] o_wx = 0,
	output reg  [7:0] o_wy = 0,
	output            st_wait,      // waiting for DDR (table, tiles)

	// a read master (behind a port's arbiter)
	output reg [28:0] m_addr = 0,
	output reg  [7:0] m_burst = 0,
	output reg        m_rd = 0,
	input             m_busy,
	input      [63:0] m_dout,
	input             m_dout_ready
);

////////////////////////////  the quad  ////////////////////////////

reg  [7:0] id = 0;
reg [11:0] px0 = 0, px1 = 0, ax = 0, w = 0, h = 0, wm1 = 0, hm1 = 0;
reg [63:0] su = 0, sv = 0;
reg [31:0] base = 0;
reg [15:0] stride = 0;
reg        lin = 0, xrgb = 0;
reg  [4:0] rows = 0;
reg  [3:0] ry0 = 0;

////////////////////////////  the tags  ////////////////////////////

// four copies, one per texel of a pixel: {valid, quad, tile x high, tile y high}
reg         tg_we = 0;
reg   [7:0] tg_wa = 0;
reg  [18:0] tg_wd = 0;
reg   [7:0] tg_ra[0:3];
wire [18:0] tg_q[0:3];

reg  [8:0] clr_n = 9'h100;   // tags left to clear (bit 8: done)
assign clr_busy = !clr_n[8];

genvar g;
generate
	for(g = 0; g < 4; g = g + 1) begin : tags
		mst_ram #(.AW(8), .DW(19)) ram
		(
			.wclk(clk), .we(tg_we || !clr_n[8]), .waddr(clr_n[8] ? tg_wa : clr_n[7:0]), .wdata(clr_n[8] ? tg_wd : 19'd0),
			.rclk(clk), .raddr(tg_ra[g]), .q(tg_q[g])
		);
	end
endgenerate

////////////////////////////  the texel banks  ////////////////////////////

// bank {row parity, column parity}: 256 tiles x 16 texels
reg         bk_we[0:3];
reg  [11:0] bk_wa[0:3];
reg  [31:0] bk_wd[0:3];
reg  [11:0] bk_ra[0:3];
wire [31:0] bk_q[0:3];

generate
	for(g = 0; g < 4; g = g + 1) begin : banks
		mst_ram #(.AW(12), .DW(32)) ram
		(
			.wclk(clk), .we(bk_we[g]), .waddr(bk_wa[g]), .wdata(bk_wd[g]),
			.rclk(clk), .raddr(bk_ra[g]), .q(bk_q[g])
		);
	end
endgenerate

////////////////////////////  the row table  ////////////////////////////

// the band's entries: row r's beats at 4 r: {x1, x0}, u, v (the fourth not kept)
reg         te_we = 0;
reg   [5:0] te_wa = 0;
reg  [63:0] te_wd = 0;
reg   [5:0] te_ra = 0;
wire [63:0] te_q;

mst_ram #(.AW(6), .DW(64)) table_ram
(
	.wclk(clk), .we(te_we), .waddr(te_wa), .wdata(te_wd),
	.rclk(clk), .raddr(te_ra), .q(te_q)
);

////////////////////////////  control  ////////////////////////////

localparam [4:0] A_IDLE = 0, A_TAB = 1, A_TWAIT = 2, A_ROW = 3, A_RD0 = 4, A_RD1 = 5, A_RD2 = 6, A_RD3 = 7,
                 A_HAZ = 8, A_RUN = 9, A_DRAIN = 10, A_FMUL = 11, A_FILL = 12, A_FWAIT = 13, A_NEXT = 14,
                 A_CHK = 15, A_WB1 = 16, A_WB2 = 17;
reg  [4:0] as = A_IDLE;

reg  [4:0] r = 0;                    // the row
reg [11:0] x = 0, xe = 0;            // the row's next pixel and its end (page)
reg [63:0] u = 0, v = 0;
reg        run = 0;                  // pixels issued into the cache's stages
reg  [6:0] t_left = 0;               // table beats still to land
reg        r_bad = 0;                // the row's span is empty or outside the box (registered)
reg  [3:0] r_band = 0;               // its row in the band (registered)
reg        r_skip = 0;               // no pixel of the row in the chunk
reg        r_more = 0;               // pixels of the row past the chunk
reg [11:0] se = 0;                   // the row's segment's end: min(xe, ce)
reg [11:0] ce = 0;                   // the chunk's end (page)
reg  [6:0] ch = 0;                   // the chunk's width
reg        more = 0;                 // a row has pixels past the chunk
reg [31:0] f_base2 = 0;              // the tile's column in its first row: base + tx * 64
// the landing beat, registered: its words, its row in the tile and the
// column of its first texel
reg        ld_v = 0;
reg [63:0] ld_d = 0;
reg  [2:0] ld_k = 0;
reg  [4:0] ld_c0 = 0;

// the miss being filled
reg  [8:0] f_tx = 0, f_ty = 0;       // the tile
reg  [7:0] f_slot = 0;
reg  [3:0] f_k = 0;                  // rows issued
reg  [3:0] f_land = 0;               // rows landed
reg  [3:0] f_rows = 0;               // rows of the tile inside the texture
reg  [4:0] f_cols = 0;               // its columns inside the texture (1 - 16)
reg [31:0] f_row = 0;                // the next row's first byte
reg [27:0] f_mp = 0;                 // (ty * 8) * stride
// the rows issued, in order: their first texel's offset in its word, beats
reg        fo_off[0:7];
reg  [3:0] fo_beats[0:7];
reg  [3:0] fl_beat = 0;              // beats of the landing row

// replay: the pixel that missed, its coordinates
reg [11:0] rp_x = 0;
reg [63:0] rp_u = 0, rp_v = 0;

assign st_wait = (as == A_TWAIT) || (as == A_FILL) || (as == A_FWAIT) || (as == A_FMUL);

// the cache's stages: 1 coordinates -> 2 taps -> 3 tag read -> 4 tags,
// bank addresses -> 5 compared (registered), bank read -> 6 banks -> 7
// texels out
reg        s1_v = 0, s2_v = 0, s3_v = 0, s4_v = 0, s5_v = 0, s6_v = 0;
reg [11:0] s1_x, s2_x, s3_x, s4_x, s5_x, s6_x;
reg [63:0] s1_u, s1_v_, s2_u, s2_v_, s3_u, s3_v_, s4_u, s4_v_;
reg  [3:0] s1_ry, s2_ry, s3_ry, s4_ry, s5_ry, s6_ry;
reg [31:0] s1_iu, s1_iv;
reg [11:0] s2_a, s2_b, s2_r0, s2_r1;
reg  [7:0] s2_wx, s2_wy, s3_wx, s3_wy, s4_wx, s4_wy, s5_wx, s5_wy, s6_wx, s6_wy;
reg [11:0] s3_a, s3_b, s3_r0, s3_r1, s4_a, s4_b, s4_r0, s4_r1;
reg  [7:0] s3_sl[0:3], s4_sl[0:3];
reg [17:0] s3_tg[0:3], s4_tg[0:3];
reg  [8:0] s3_tx[0:3], s3_ty[0:3], s4_tx[0:3], s4_ty[0:3];
reg        s5_a0, s5_b0, s5_r00, s5_r10, s6_a0, s6_b0, s6_r00, s6_r10;
// stage 5 keeps what a miss needs: the pixel's coordinates, its tiles
reg [63:0] s5_u, s5_v_;
reg  [7:0] s5_sl[0:3];
reg  [8:0] s5_tx[0:3], s5_ty[0:3];
reg  [3:0] hit5 = 0;             // the tags compared, registered
reg [11:0] n_left = 0;           // the row's pixels still to issue

wire flush;      // a miss at stage 5: stages 1 - 5 dropped
wire [3:0] miss_k;

// the taps of a 24.8 coordinate along an axis of m + 1 texels, clamped
function automatic [31:0] taps(input [31:0] t, input [11:0] m);
	reg signed [23:0] i;
	reg [11:0] a, b;
	begin
		i = t[31:8];
		if(i < 0) a = 12'd0;
		else if(i > $signed({12'd0, m})) a = m;
		else a = i[11:0];
		if(i < -24'sd1) b = 12'd0;
		else if(i >= $signed({12'd0, m})) b = m;
		else b = i[11:0] + 12'd1;
		taps = {a, b, t[7:0]};
	end
endfunction

// the nearest texel of a 32-bit integer coordinate along m + 1 texels,
// clamped
function automatic [11:0] near(input [31:0] t, input [11:0] m);
	reg signed [31:0] i;
	begin
		i = t;
		if(i < 0) near = 12'd0;
		else if(i > $signed({20'd0, m})) near = m;
		else near = i[11:0];
	end
endfunction

// |t| < 2^(n - 32): t's bits from n up all equal (a 32.32 step)
function automatic step_lt(input [63:0] t, input integer n);
	begin
		step_lt = (t >> n) == 64'd0 || (~t >> n) == 64'd0;
	end
endfunction

integer k;

// stage 5's compare
reg  [3:0] hit;
always @(*) begin
	for(k = 0; k < 4; k = k + 1)
		hit[k] = tg_q[k][18] && tg_q[k][17:0] == s4_tg[k];
end
assign flush  = s5_v && (hit5 != 4'hF);
assign miss_k = hit5;

always @(posedge clk) begin
	te_we <= 0;
	tg_we <= 0;
	ld_v  <= 0;
	for(k = 0; k < 4; k = k + 1) bk_we[k] <= 0;
	o_v <= 0;

	if(!clr_n[8]) clr_n <= clr_n + 1'd1;
	if(clr) clr_n <= 0;

	//////// the stages (1 - 4 dropped on a miss)
	s1_v <= run && !flush;
	s1_x <= x; s1_u <= u; s1_v_ <= v; s1_ry <= ry0 + r[3:0];
	s1_iu <= lin ? u[55:24] - 32'd128 : u[63:32];
	s1_iv <= lin ? v[55:24] - 32'd128 : v[63:32];

	s2_v <= s1_v && !flush;
	s2_x <= s1_x; s2_u <= s1_u; s2_v_ <= s1_v_; s2_ry <= s1_ry;
	if(lin) begin
		{s2_a, s2_b, s2_wx} <= taps(s1_iu, wm1);
		{s2_r0, s2_r1, s2_wy} <= taps(s1_iv, hm1);
	end
	else begin
		s2_a <= near(s1_iu, wm1); s2_b <= near(s1_iu, wm1); s2_wx <= 0;
		s2_r0 <= near(s1_iv, hm1); s2_r1 <= near(s1_iv, hm1); s2_wy <= 0;
	end

	// 2 -> 3: the tiles of (a, r0), (b, r0), (a, r1), (b, r1), their slots
	// and tags, the tags' read
	s3_v <= s2_v && !flush;
	s3_x <= s2_x; s3_u <= s2_u; s3_v_ <= s2_v_; s3_ry <= s2_ry;
	s3_a <= s2_a; s3_b <= s2_b; s3_r0 <= s2_r0; s3_r1 <= s2_r1; s3_wx <= s2_wx; s3_wy <= s2_wy;
	for(k = 0; k < 4; k = k + 1) begin : tl
		reg [11:0] c, rr;
		c  = k[0] ? s2_b : s2_a;
		rr = k[1] ? s2_r1 : s2_r0;
		s3_tx[k] <= {1'b0, c[11:4]};
		s3_ty[k] <= rr[11:3];
		s3_sl[k] <= {1'b0, rr[6:3], c[6:4]};
		s3_tg[k] <= {id, c[11:7], rr[11:7]};
		tg_ra[k] <= {1'b0, rr[6:3], c[6:4]};
	end

	// 3 -> 4: the tags' words arrive
	s4_v <= s3_v && !flush;
	s4_x <= s3_x; s4_u <= s3_u; s4_v_ <= s3_v_; s4_ry <= s3_ry;
	s4_a <= s3_a; s4_b <= s3_b; s4_r0 <= s3_r0; s4_r1 <= s3_r1; s4_wx <= s3_wx; s4_wy <= s3_wy;
	for(k = 0; k < 4; k = k + 1) begin
		s4_sl[k] <= s3_sl[k]; s4_tg[k] <= s3_tg[k]; s4_tx[k] <= s3_tx[k]; s4_ty[k] <= s3_ty[k];
	end

	// 4 -> 5: compared (flush on a miss); the banks' addresses: bank {row
	// parity, column parity} reads the texel of those parities among the
	// pixel's (the same texel twice where a tap is clamped)
	s5_v <= s4_v && !flush;
	s5_x <= s4_x; s5_ry <= s4_ry; s5_wx <= s4_wx; s5_wy <= s4_wy;
	s5_u <= s4_u; s5_v_ <= s4_v_; hit5 <= hit;
	for(k = 0; k < 4; k = k + 1) begin
		s5_sl[k] <= s4_sl[k]; s5_tx[k] <= s4_tx[k]; s5_ty[k] <= s4_ty[k];
	end
	s5_a0 <= s4_a[0]; s5_b0 <= s4_b[0]; s5_r00 <= s4_r0[0]; s5_r10 <= s4_r1[0];
	for(k = 0; k < 4; k = k + 1) begin : ba
		reg cb, rb;
		reg [11:0] c, rr;
		reg  [7:0] sl;
		// the column of parity k[0] (a, else b), the row of parity k[1]
		cb = (s4_a[0] == k[0]) ? 1'b0 : 1'b1;
		rb = (s4_r0[0] == k[1]) ? 1'b0 : 1'b1;
		c  = cb ? s4_b : s4_a;
		rr = rb ? s4_r1 : s4_r0;
		sl = s4_sl[{rb, cb}];
		bk_ra[k] <= {sl[6:0], rr[2:1], c[3:1]};
	end

	// 5 -> 6: the banks' words (a pixel that missed dropped)
	s6_v <= s5_v && !flush;
	s6_x <= s5_x; s6_ry <= s5_ry; s6_wx <= s5_wx; s6_wy <= s5_wy;
	s6_a0 <= s5_a0; s6_b0 <= s5_b0; s6_r00 <= s5_r00; s6_r10 <= s5_r10;

	// 6 -> out: the texels (XRGB: opaque), to the pixel pipeline's stage 6
	begin : out
		reg [31:0] t00, t01, t10, t11;
		t00 = bk_q[{s6_r00, s6_a0}];
		t01 = bk_q[{s6_r00, s6_b0}];
		t10 = bk_q[{s6_r10, s6_a0}];
		t11 = bk_q[{s6_r10, s6_b0}];
		if(xrgb) begin
			t00[31:24] = 8'hFF; t01[31:24] = 8'hFF; t10[31:24] = 8'hFF; t11[31:24] = 8'hFF;
		end
		o_v   <= s6_v;
		o_ry  <= s6_ry;
		o_x   <= s6_x[10:0] - ax[10:0];
		o_t00 <= t00; o_t01 <= t01; o_t10 <= t10; o_t11 <= t11;
		o_wx  <= s6_wx;
		o_wy  <= s6_wy;
	end

	//////// issue and control
	if(run) begin
		x <= x + 1'd1;
		u <= u + su;
		v <= v + sv;
		n_left <= n_left - 1'd1;
		if(n_left == 12'd1) run <= 0;
	end

	case(as)
	A_IDLE: if(go) begin
		id <= q_id; px0 <= q_px0; px1 <= q_px1; ax <= q_ax; w <= q_w; h <= q_h;
		wm1 <= q_w - 12'd1; hm1 <= q_h - 12'd1;
		su <= q_su; sv <= q_sv; base <= q_base; stride <= q_stride; lin <= q_lin; xrgb <= q_xrgb;
		rows <= q_rows; ry0 <= q_ry0;
		ch   <= (step_lt(q_su, 33) && step_lt(q_sv, 33)) ? 7'd64 : (step_lt(q_su, 34) && step_lt(q_sv, 34)) ? 7'd32 : 7'd16;
		more <= 0;
		busy <= 1;
		m_addr  <= q_tab[31:3];
		m_burst <= {1'b0, q_rows, 2'b00};
		m_rd    <= 1;
		t_left  <= {q_rows, 2'b00};
		te_wa   <= 6'h3F;
		as <= A_TAB;
	end

	// the table's burst
	A_TAB: if(!m_busy) begin
		m_rd <= 0;
		as <= A_TWAIT;
	end
	A_TWAIT: if(t_left == 7'd0) begin
		r  <= 0;
		ce <= px0 + {5'd0, ch};
		as <= A_ROW;
	end

	// a row: its entry (three words, two clocks each from the address)
	// the chunk's rows done: the next chunk, while a row has pixels left
	A_ROW: if(r == rows) begin
		if(more) begin
			more <= 0;
			r    <= 0;
			ce   <= ce + {5'd0, ch};
		end
		else as <= A_NEXT;
	end
	else begin
		te_ra <= {r[3:0], 2'd0};
		as <= A_RD0;
	end
	A_RD0: begin te_ra <= {r[3:0], 2'd1}; as <= A_RD1; end
	A_RD1: begin
		// {x1, x0}
		te_ra <= {r[3:0], 2'd2};
		x  <= te_q[11:0];
		xe <= te_q[27:16];
		as <= A_RD2;
	end
	A_RD2: begin u <= te_q; as <= A_RD3; end
	A_RD3: begin
		v      <= te_q;
		r_bad  <= x >= xe || x < px0 || xe > px1;
		r_skip <= x >= ce;
		r_more <= xe > ce;
		se     <= (xe < ce) ? xe : ce;
		r_band <= ry0 + r[3:0];
		as     <= A_CHK;
	end
	// a span outside the box, or empty: the next row; a row with no pixel
	// in the chunk (before it, or done): the next row
	A_CHK: if(r_bad || r_skip) begin
		if(!r_bad && r_more) more <= 1;
		r  <= r + 1'd1;
		as <= A_ROW;
	end
	else begin
		if(r_more) more <= 1;
		as <= A_HAZ;
	end
	A_HAZ: if(!row_busy[r_band] && !front_busy && !band_busy) begin
		run    <= 1;
		n_left <= se - x;
		as     <= A_RUN;
	end

	// the pixels; a miss at stage 5 stops them, the pixel goes again
	A_RUN: begin
		if(flush) begin
			run    <= 0;
			x      <= s5_x;
			u      <= s5_u;
			v      <= s5_v_;
			n_left <= se - s5_x;
			// the first tile missing
			if(!miss_k[0]) begin f_tx <= s5_tx[0]; f_ty <= s5_ty[0]; f_slot <= s5_sl[0]; end
			else if(!miss_k[1]) begin f_tx <= s5_tx[1]; f_ty <= s5_ty[1]; f_slot <= s5_sl[1]; end
			else if(!miss_k[2]) begin f_tx <= s5_tx[2]; f_ty <= s5_ty[2]; f_slot <= s5_sl[2]; end
			else begin f_tx <= s5_tx[3]; f_ty <= s5_ty[3]; f_slot <= s5_sl[3]; end
			as <= A_DRAIN;
		end
		else if(!run && !s1_v && !s2_v && !s3_v && !s4_v && !s5_v) begin
			// the segment's last pixel past the compare: the row's next
			// pixel and its coordinates back into the table RAM
			te_we <= 1;
			te_wa <= {r[3:0], 2'd0};
			te_wd <= {36'd0, xe, 4'd0, x};
			as    <= A_WB1;
		end
	end
	A_WB1: begin
		te_we <= 1;
		te_wa <= {r[3:0], 2'd1};
		te_wd <= u;
		as    <= A_WB2;
	end
	A_WB2: begin
		te_we <= 1;
		te_wa <= {r[3:0], 2'd2};
		te_wd <= v;
		r     <= r + 1'd1;
		as    <= A_ROW;
	end

	// the earlier pixels' bank reads done; then the tile's first row's
	// address: base + tx * 64 + (ty * 8) * stride
	A_DRAIN: if(!s6_v) begin
		f_mp    <= {f_ty, 3'd0} * stride;
		f_base2 <= base + {17'd0, f_tx, 6'd0};
		as      <= A_FMUL;
	end
	A_FMUL: begin : rc
		reg [11:0] hr, wr;
		hr = h - {f_ty, 3'd0};
		wr = w - {f_tx[7:0], 4'd0};
		f_row  <= f_base2 + {4'd0, f_mp};
		// rows and columns inside the texture
		f_rows <= (hr >= 12'd8) ? 4'd8 : hr[3:0];
		f_cols <= (wr >= 12'd16) ? 5'd16 : wr[4:0];
		f_k    <= 0;
		f_land <= 0;
		fl_beat <= 0;
		as     <= A_FILL;
	end

	// the tile's rows: a burst each (4 or 5 beats), up to 8 in flight
	A_FILL: begin
		if(m_rd && !m_busy) m_rd <= 0;
		else if(!m_rd && f_k != f_rows) begin : iss
			reg [31:0] last;
			last = f_row + {25'd0, f_cols, 2'b00} - 32'd1;
			m_addr  <= f_row[31:3];
			m_burst <= {5'd0, last[31:3] - f_row[31:3] + 3'd1};
			m_rd    <= 1;
			fo_off[f_k[2:0]]   <= f_row[2];
			fo_beats[f_k[2:0]] <= last[6:3] - f_row[6:3] + 4'd1;
			f_row <= f_row + {16'd0, stride};
			f_k   <= f_k + 1'd1;
		end
		if(f_land == f_rows && f_k == f_rows && !m_rd) begin
			tg_we <= 1;
			tg_wa <= f_slot;
			tg_wd <= {1'b1, id, f_tx[7:3], f_ty[8:4]};
			as    <= A_FWAIT;
		end
	end
	// (the tag written: the pixel goes again)
	A_FWAIT: begin
		run <= 1;
		as  <= A_RUN;
	end

	// the last pixels out of the banks
	A_NEXT: if(!s5_v && !s6_v && !o_v) begin
		busy <= 0;
		as   <= A_IDLE;
	end
	default: as <= A_IDLE;
	endcase

	//////// read data: the table's beats, or a tile's
	if(m_dout_ready) begin
		if(as == A_TAB || as == A_TWAIT) begin
			te_we  <= 1;
			te_wa  <= te_wa + 1'd1;
			te_wd  <= m_dout;
			t_left <= t_left - 1'd1;
		end
		else begin : land
			// the beat's texels: columns 2 j - off and 2 j - off + 1 of row
			// f_land (written a clock later)
			ld_v  <= 1;
			ld_d  <= m_dout;
			ld_k  <= f_land[2:0];
			ld_c0 <= {fl_beat, 1'b0} - {4'd0, fo_off[f_land[2:0]]};
			if(fl_beat + 1'd1 == fo_beats[f_land[2:0]]) begin
				fl_beat <= 0;
				f_land  <= f_land + 1'd1;
			end
			else fl_beat <= fl_beat + 1'd1;
		end
	end

	// a landed beat's texels into the banks
	if(ld_v) begin
		for(k = 0; k < 2; k = k + 1) begin : wtx
			reg [4:0] c;
			c = ld_c0 + k[4:0];
			if(!c[4] && c < f_cols) begin
				bk_we[{ld_k[0], c[0]}] <= 1;
				bk_wa[{ld_k[0], c[0]}] <= {f_slot[6:0], ld_k[2:1], c[3:1]};
				bk_wd[{ld_k[0], c[0]}] <= k ? ld_d[63:32] : ld_d[31:0];
			end
		end
	end

	if(reset) begin
		as <= A_IDLE; busy <= 0; run <= 0; m_rd <= 0; ld_v <= 0;
		s1_v <= 0; s2_v <= 0; s3_v <= 0; s4_v <= 0; s5_v <= 0; s6_v <= 0; o_v <= 0;
	end
end

endmodule
