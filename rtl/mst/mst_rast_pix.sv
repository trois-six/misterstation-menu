// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: the rasterizer's pixel pipeline (ABI
// 1.7-draft, P0): a pixel a clock, from the row jobs the sequencer queues
// (one quad's pixel row in the band) to the band buffer.
//
//   issue   the job's pixels left to right, the 16.16 column stepped
//   1       the column's taps clamped to the texture, the bilinear weight
//   2       the taps' positions in the row cache (the row's first word's
//           offset), the banks' read addresses
//   3 - 4   the row cache's read (4 slots x even / odd banks of 1,024 x 32
//           bits: the four texels of a bilinear pixel in one clock), its
//           words registered
//   5       the texels selected, decoded (XRGB, untextured: white); the
//           job's slots released after its last pixel
//   6 - 7   the two rows' horizontal lerps, a + floor((b - a) * w / 256)
//   8 - 9   the vertical lerp
//   10 - 11 the tint, mul255 per channel; the band's pixel read (its words
//           registered as they leave the RAM)
//   12 - 14 the blend: source-over, mul255(s, a) + mul255(d, 255 - a), the
//           kept alpha a + mul255(d_a, 255 - a), or the copy
//   15      the band's write
//
// P3: the turned triangles' pixels (mst_rast_aff) come in at stage 6 with
// their four texels and both weights, while no job of the queue is being
// issued; the stages after are the same.
//
// The arithmetic is the software renderer's (the model's mst_r_lerp,
// mst_r_mul255, mst_r_blend). The multipliers are 9 x 4 and 8 x 4 bit
// partial products in logic (multstyle), no DSP block: the core keeps its
// DSP blocks for the compositor's layers.
//
// A job is loaded when its rows have landed, its band copy is not being
// written out, and no pixel of its band row is still in the pipeline (a
// later quad's pixel must read what an earlier one wrote): consecutive
// jobs on different rows issue back to back.
//
// Copyright (C) 2026 MiSTerStation contributors

(* multstyle = "logic" *)
module mst_rast_pix
(
	input             clk,
	input             reset,

	// the row jobs (queue of 4)
	input             j_push,
	input             j_eob,        // a band's end: no pixels
	input             j_eof,        // the frame's end, after its last band's end
	input       [3:0] j_ry,         // the row in the band
	input      [10:0] j_x0,         // area-relative pixels [x0, x1)
	input      [10:0] j_x1,
	input      [31:0] j_u0,
	input      [31:0] j_du,
	input             j_tex,
	input             j_lin,
	input             j_copy,
	input             j_keep,
	input             j_xrgb,
	input      [31:0] j_col,        // 0xRRGGBBAA
	input      [11:0] j_tw,         // texture width, 1 - 2,047
	input       [1:0] j_st,         // the slots of the top and bottom texel rows
	input       [1:0] j_sb,
	input             j_two,        // the bottom row is another slot (else wy is 0)
	input       [7:0] j_wy,
	output            j_full,

	// the row cache's slots
	input       [3:0] slot_rdy,
	input       [3:0] slot_off,     // the row's first texel is the second of its first word
	output reg        rel = 0,      // a job's slots released (one clock)
	output reg  [1:0] rel_t = 0,
	output reg  [1:0] rel_b = 0,
	output reg        rel_two = 0,

	// the fetchers' writes
	input             cw1_we,
	input       [1:0] cw1_slot,
	input       [9:0] cw1_addr,
	input      [63:0] cw1_data,
	input             cw2_we,
	input       [1:0] cw2_slot,
	input       [9:0] cw2_addr,
	input      [63:0] cw2_data,

	// the band buffer, the copy being drawn (even pixels in 31:0)
	output     [12:0] b_raddr,
	input      [63:0] b_rdata0,     // the two copies' words
	input      [63:0] b_rdata1,
	output reg        b_we_e = 0,
	output reg        b_we_o = 0,
	output reg [12:0] b_waddr = 0,
	output reg [31:0] b_wdata = 0,
	output reg        dcopy = 0,
	input       [1:0] copy_busy,    // a copy's write-out is pending or running

	output reg        band_done = 0,    // the pipeline drained at a band's end (one clock)
	output reg        frame_done = 0,   // and at the frame's end
	output            st_issue,     // a pixel issued this clock
	output            st_wait,      // waiting for texture rows
	output            st_band,      // waiting for the copy's write-out
	output            st_empty,     // no job

	// P3: the turned triangles' pixels, into stage 6 (mst_rast_aff)
	input             a_v,
	input       [3:0] a_ry,
	input      [10:0] a_x,
	input      [31:0] a_t00,
	input      [31:0] a_t01,
	input      [31:0] a_t10,
	input      [31:0] a_t11,
	input       [7:0] a_wx,
	input       [7:0] a_wy,
	input      [31:0] a_col,        // the triangle's tint, blend (static while it is drawn)
	input             a_cpy,
	input             a_keep,
	output reg [15:0] row_busy = 0, // the band rows with a pixel in flight (a clock late)
	output            front_busy,   // a job being issued, or a pixel in stages 1 - 5
	output            q_idle,       // no job queued or being issued
	output            band_busy     // the copy being drawn is being written out
);

localparam NS = 15;

// ---- the job queue --------------------------------------------------------

reg        q_eob[0:3], q_eof[0:3], q_tex[0:3], q_lin[0:3], q_copy[0:3], q_keep[0:3], q_xrgb[0:3], q_two[0:3];
reg  [3:0] q_ry[0:3];
reg [10:0] q_x0[0:3], q_x1[0:3];
reg [31:0] q_u0[0:3], q_du[0:3], q_col[0:3];
reg [11:0] q_tw[0:3];
reg  [1:0] q_st[0:3], q_sb[0:3];
reg  [7:0] q_wy[0:3];
reg  [1:0] q_w = 0, q_r = 0;
reg  [2:0] q_n = 0;

assign j_full = (q_n == 3'd4);

// ---- issue -------------------------------------------------------------------

reg        act = 0;
reg [10:0] x = 0, x1 = 0;
reg [31:0] u = 0, du = 0, col = 0;
reg  [3:0] ry = 0;
reg        tex = 0, lin = 0, cpy = 0, keep = 0, xrgb = 0, two = 0;
reg [11:0] tw = 0;
reg  [1:0] st = 0, sb = 0;
reg  [7:0] wy = 0;
reg        offt = 0, offb = 0;

// the stages' valid bits and band rows (the hazard check)
reg        v[1:NS];
reg  [3:0] vry[1:NS];

wire head = (q_n != 3'd0);
wire h_eob = q_eob[q_r];
wire h_ready = !q_tex[q_r] || (slot_rdy[q_st[q_r]] && (!q_two[q_r] || slot_rdy[q_sb[q_r]]));
wire last_px = act && (x + 1'd1 == x1);
reg  haz;
reg  pipe_busy;
integer k;
always @(*) begin
	haz = act && (ry == q_ry[q_r]);
	pipe_busy = act;
	for(k = 1; k <= NS; k = k + 1) begin
		if(v[k] && vry[k] == q_ry[q_r]) haz = 1;
		if(v[k]) pipe_busy = 1;
	end
end

// The head job's conditions, registered (a clock late: the hazard and
// the slots' readiness only get better meanwhile; a head popped or not
// there yet is not taken)
reg  ok_r = 0;
wire load = head && (!act || last_px) && ok_r && !reset;
// (not the clock after a band's end: the write-out takes a band a clock
// after its band_done and sees the copy busy a clock after that; two band
// ends in a row, the second an empty band's, gave the write-out the
// second band only, the first one's copy busy for good: the rasterizer's
// hang of 2026-12-10)
wire mark = head && h_eob && !pipe_busy && !copy_busy[dcopy] && !band_done && !reset;

assign st_issue = act || a_v;
assign q_idle   = (q_n == 3'd0) && !act;
assign band_busy = copy_busy[dcopy];
reg    fb;
integer kk;
always @(*) begin
	fb = act;
	for(kk = 1; kk <= 5; kk = kk + 1) if(v[kk]) fb = 1;
end
assign front_busy = fb;
assign st_wait  = !act && head && !h_eob && !h_ready;
assign st_band  = !act && head && !h_eob && h_ready && copy_busy[dcopy];
assign st_empty = !act && !head;

always @(posedge clk) begin
	band_done  <= 0;
	frame_done <= 0;

	if(j_push) begin
		q_eob[q_w] <= j_eob; q_eof[q_w] <= j_eof; q_ry[q_w] <= j_ry; q_x0[q_w] <= j_x0; q_x1[q_w] <= j_x1;
		q_u0[q_w] <= j_u0; q_du[q_w] <= j_du; q_tex[q_w] <= j_tex; q_lin[q_w] <= j_lin; q_copy[q_w] <= j_copy;
		q_keep[q_w] <= j_keep; q_xrgb[q_w] <= j_xrgb; q_col[q_w] <= j_col; q_tw[q_w] <= j_tw;
		q_st[q_w] <= j_st; q_sb[q_w] <= j_sb; q_two[q_w] <= j_two; q_wy[q_w] <= j_wy;
		q_w <= q_w + 1'd1;
	end
	q_n <= q_n + (j_push ? 3'd1 : 3'd0) - ((load || mark) ? 3'd1 : 3'd0);
	if(load || mark) q_r <= q_r + 1'd1;
	ok_r <= head && !h_eob && h_ready && !haz && !copy_busy[dcopy] && !(load || mark) && !reset;

	if(act) begin
		x <= x + 1'd1;
		u <= u + du;
		if(last_px) act <= 0;
	end
	if(load) begin
		act  <= 1;
		x    <= q_x0[q_r];
		x1   <= q_x1[q_r];
		u    <= q_u0[q_r];
		du   <= q_du[q_r];
		col  <= q_col[q_r];
		ry   <= q_ry[q_r];
		tex  <= q_tex[q_r];
		lin  <= q_lin[q_r];
		cpy  <= q_copy[q_r];
		keep <= q_keep[q_r];
		xrgb <= q_xrgb[q_r];
		two  <= q_two[q_r];
		tw   <= q_tw[q_r];
		st   <= q_st[q_r];
		sb   <= q_sb[q_r];
		wy   <= q_wy[q_r];
		offt <= slot_off[q_st[q_r]];
		offb <= slot_off[q_sb[q_r]];
	end
	if(mark) begin
		if(q_eof[q_r]) frame_done <= 1;
		else begin
			band_done <= 1;
			dcopy     <= ~dcopy;
		end
	end

	if(reset) begin
		act <= 0; q_n <= 0; q_w <= 0; q_r <= 0; dcopy <= 0; ok_r <= 0;
	end
end

// ---- the stages ------------------------------------------------------------------

// carried to the end: the band row, the column, the tint, the vertical
// weight, the blend
reg  [3:0] r_ry[1:NS];
reg [10:0] r_x[1:NS];
reg [31:0] r_col[1:NS];
reg  [7:0] r_wy[1:NS];
reg        r_cpy[1:NS], r_keep[1:NS];

// carried to stage 5: the slots, the offsets, the job's last pixel, the
// decoding
reg  [1:0] e_st[1:5], e_sb[1:5];
reg        e_two[1:5], e_last[1:5], e_tex[1:5], e_xrgb[1:5], e_offt[1:2], e_offb[1:2];

// stage 1
reg [31:0] u1 = 0;
reg [11:0] tw1 = 0;
reg        lin1 = 0;
// stage 2
reg [10:0] a2 = 0;
reg  [7:0] wx2 = 0;
// stages 3 - 5: the row cache's read, its words registered as they come
reg  [9:0] ra_e[0:3], ra_o[0:3];
reg        sw_t[3:5], sw_b[3:5];
reg  [7:0] wx3 = 0, wx4 = 0, wx5 = 0;
wire [31:0] qe[0:3], qo[0:3];
// the top and bottom rows' slots' words, selected as they leave the RAMs
reg  [31:0] qt_e = 0, qt_o = 0, qb_e = 0, qb_o = 0;
// stage 6
reg  [7:0] A6[0:7], B6[0:7];
reg  [7:0] wx6 = 0;
// stage 7
reg  [7:0] A7[0:7];
reg signed [12:0] plo7[0:7], phi7[0:7];
// stage 8
reg  [7:0] H8[0:7];
// stage 9
reg  [7:0] A9[0:3];
reg signed [12:0] plo9[0:3], phi9[0:3];
// stage 10
reg  [7:0] T10[0:3];
// stage 11: the band's words of both copies, registered as they come
reg [11:0] mlo11[0:3], mhi11[0:3];
reg [63:0] dr0 = 0, dr1 = 0;
// stage 12
reg  [7:0] S12[0:3];
reg [31:0] D12 = 0;
// stage 13
reg  [7:0] S13[0:3];
reg [31:0] D13 = 0;
reg [11:0] plo13[0:6], phi13[0:6];
// stage 14
reg  [7:0] S14[0:3];
reg [31:0] D14 = 0;
reg  [7:0] m14[0:6];

function automatic [7:0] lerp_end(input [7:0] a, input signed [12:0] plo, input signed [12:0] phi);
	reg signed [17:0] s;
	begin
		s = {{5{plo[12]}}, plo} + {{1{phi[12]}}, phi, 4'd0};
		lerp_end = a + s[15:8];
	end
endfunction

function automatic [7:0] mul255_end(input [11:0] plo, input [11:0] phi);
	reg [15:0] t;
	begin
		t = {4'd0, plo} + {phi, 4'd0} + 16'd128;
		mul255_end = (t + {8'd0, t[15:8]}) >> 8;
	end
endfunction

integer c, s;
always @(posedge clk) begin
	// valid bits and the hazard's rows
	v[1]   <= act;
	vry[1] <= ry;
	for(k = 2; k <= NS; k = k + 1) begin
		v[k]   <= v[k-1];
		vry[k] <= vry[k-1];
	end
	for(k = 2; k <= NS; k = k + 1) begin
		r_ry[k] <= r_ry[k-1]; r_x[k] <= r_x[k-1]; r_col[k] <= r_col[k-1]; r_wy[k] <= r_wy[k-1];
		r_cpy[k] <= r_cpy[k-1]; r_keep[k] <= r_keep[k-1];
	end
	// P3: a turned triangle's pixel at stage 6 (stages 1 - 5 are empty then)
	if(a_v) begin
		v[6] <= 1; vry[6] <= a_ry;
		r_ry[6] <= a_ry; r_x[6] <= a_x; r_col[6] <= a_col; r_wy[6] <= a_wy; r_cpy[6] <= a_cpy; r_keep[6] <= a_keep;
	end
	begin : rb
		reg [15:0] m;
		m = 0;
		for(k = 1; k <= NS; k = k + 1) if(v[k]) m[vry[k]] = 1'b1;
		row_busy <= m;
	end
	r_ry[1] <= ry; r_x[1] <= x; r_col[1] <= col; r_wy[1] <= two ? wy : 8'd0; r_cpy[1] <= cpy; r_keep[1] <= keep;
	for(k = 2; k <= 5; k = k + 1) begin
		e_st[k] <= e_st[k-1]; e_sb[k] <= e_sb[k-1]; e_two[k] <= e_two[k-1]; e_last[k] <= e_last[k-1];
		e_tex[k] <= e_tex[k-1]; e_xrgb[k] <= e_xrgb[k-1];
	end
	e_offt[2] <= e_offt[1]; e_offb[2] <= e_offb[1];
	e_st[1] <= st; e_sb[1] <= sb; e_two[1] <= two; e_last[1] <= last_px; e_tex[1] <= tex; e_xrgb[1] <= xrgb;
	e_offt[1] <= offt; e_offb[1] <= offb;

	// issue -> 1
	u1   <= u;
	tw1  <= tw;
	lin1 <= lin;

	// 1 -> 2: the taps clamped (b is a or a + 1: equal at the edges, where
	// the weight goes to 0, which gives the software's lerp of two equal
	// texels)
	begin : taps
		reg neg, ge;
		neg = u1[31];
		ge  = !neg && ({1'b0, u1[30:16]} >= {4'd0, tw1} - 16'd1);
		a2  <= neg ? 11'd0 : ge ? tw1[10:0] - 11'd1 : u1[26:16];
		wx2 <= (lin1 && !neg && !ge) ? u1[15:8] : 8'd0;
	end

	// 2 -> 3: positions in the slots, the banks' addresses
	begin : addr
		reg [11:0] pt, pb;
		reg  [9:0] et, ot, eb, ob;
		pt = {1'b0, a2} + {11'd0, e_offt[2]};
		pb = {1'b0, a2} + {11'd0, e_offb[2]};
		ot = pt[10:1];
		et = pt[10:1] + {9'd0, pt[0]};
		ob = pb[10:1];
		eb = pb[10:1] + {9'd0, pb[0]};
		for(s = 0; s < 4; s = s + 1) begin
			ra_e[s] <= (e_st[2] == s[1:0]) ? et : eb;
			ra_o[s] <= (e_st[2] == s[1:0]) ? ot : ob;
		end
		sw_t[3] <= pt[0];
		sw_b[3] <= pb[0];
	end
	wx3 <= wx2;
	sw_t[4] <= sw_t[3]; sw_b[4] <= sw_b[3]; wx4 <= wx3;
	sw_t[5] <= sw_t[4]; sw_b[5] <= sw_b[4]; wx5 <= wx4;

	// 4 -> 5: the top and bottom rows' slots' words as they leave the RAMs
	qt_e <= qe[e_st[4]];
	qt_o <= qo[e_st[4]];
	qb_e <= qe[e_sb[4]];
	qb_o <= qo[e_sb[4]];

	// 5 -> 6: the texels
	begin : sel
		reg [31:0] at, bt, ab, bb;
		at = sw_t[5] ? qt_o : qt_e;
		bt = sw_t[5] ? qt_e : qt_o;
		ab = sw_b[5] ? qb_o : qb_e;
		bb = sw_b[5] ? qb_e : qb_o;
		if(!e_tex[5]) begin
			at = 32'hFFFFFFFF; bt = 32'hFFFFFFFF; ab = 32'hFFFFFFFF; bb = 32'hFFFFFFFF;
		end
		else if(e_xrgb[5]) begin
			at[31:24] = 8'hFF; bt[31:24] = 8'hFF; ab[31:24] = 8'hFF; bb[31:24] = 8'hFF;
		end
		// P3: a turned triangle's texels (decoded by mst_rast_aff)
		if(a_v) begin
			at = a_t00; bt = a_t01; ab = a_t10; bb = a_t11;
		end
		// channels r, g, b, a of the top row, then of the bottom row
		for(c = 0; c < 4; c = c + 1) begin
			A6[c]     <= at[(c == 3 ? 24 : 16 - 8 * c) +: 8];
			B6[c]     <= bt[(c == 3 ? 24 : 16 - 8 * c) +: 8];
			A6[c + 4] <= ab[(c == 3 ? 24 : 16 - 8 * c) +: 8];
			B6[c + 4] <= bb[(c == 3 ? 24 : 16 - 8 * c) +: 8];
		end
	end
	wx6 <= a_v ? a_wx : wx5;

	// 6 -> 7: horizontal partial products
	for(c = 0; c < 8; c = c + 1) begin
		A7[c]   <= A6[c];
		plo7[c] <= ($signed({1'b0, B6[c]}) - $signed({1'b0, A6[c]})) * $signed({1'b0, wx6[3:0]});
		phi7[c] <= ($signed({1'b0, B6[c]}) - $signed({1'b0, A6[c]})) * $signed({1'b0, wx6[7:4]});
	end

	// 7 -> 8
	for(c = 0; c < 8; c = c + 1) H8[c] <= lerp_end(A7[c], plo7[c], phi7[c]);

	// 8 -> 9: vertical partial products
	for(c = 0; c < 4; c = c + 1) begin
		A9[c]   <= H8[c];
		plo9[c] <= ($signed({1'b0, H8[c + 4]}) - $signed({1'b0, H8[c]})) * $signed({1'b0, r_wy[8][3:0]});
		phi9[c] <= ($signed({1'b0, H8[c + 4]}) - $signed({1'b0, H8[c]})) * $signed({1'b0, r_wy[8][7:4]});
	end

	// 9 -> 10
	for(c = 0; c < 4; c = c + 1) T10[c] <= lerp_end(A9[c], plo9[c], phi9[c]);

	// 10 -> 11: the tint's partial products (the colour is r, g, b, a from
	// the top byte down); the band's words, read from stage 9's address
	for(c = 0; c < 4; c = c + 1) begin
		mlo11[c] <= T10[c] * r_col[10][(24 - 8 * c) +: 4];
		mhi11[c] <= T10[c] * r_col[10][(28 - 8 * c) +: 4];
	end
	dr0 <= b_rdata0;
	dr1 <= b_rdata1;

	// 11 -> 12
	for(c = 0; c < 4; c = c + 1) S12[c] <= mul255_end(mlo11[c], mhi11[c]);
	begin : dsel
		reg [63:0] w;
		w = dcopy ? dr1 : dr0;
		D12 <= r_x[11][0] ? w[63:32] : w[31:0];
	end

	// 12 -> 13: the blend's partial products: s * a (r, g, b), d * (255 - a)
	// (r, g, b, a)
	begin : bl
		reg [7:0] a, ia;
		reg [7:0] d[0:3];
		a  = S12[3];
		ia = 8'd255 - S12[3];
		d[0] = D12[23:16]; d[1] = D12[15:8]; d[2] = D12[7:0]; d[3] = D12[31:24];
		for(c = 0; c < 3; c = c + 1) begin
			plo13[c] <= S12[c] * a[3:0];
			phi13[c] <= S12[c] * a[7:4];
		end
		for(c = 0; c < 4; c = c + 1) begin
			plo13[c + 3] <= d[c] * ia[3:0];
			phi13[c + 3] <= d[c] * ia[7:4];
		end
	end
	for(c = 0; c < 4; c = c + 1) S13[c] <= S12[c];
	D13 <= D12;

	// 13 -> 14
	for(c = 0; c < 7; c = c + 1) m14[c] <= mul255_end(plo13[c], phi13[c]);
	for(c = 0; c < 4; c = c + 1) S14[c] <= S13[c];
	D14 <= D13;

	// 14 -> 15: the pixel, written into the band
	begin : out
		reg [31:0] p;
		reg  [7:0] a;
		a = S14[3];
		if(r_cpy[14]) p = {8'hFF, S14[0], S14[1], S14[2]};
		else if(!r_keep[14] && a == 8'd0) p = D14;
		else p = {r_keep[14] ? a + m14[6] : 8'hFF, m14[0] + m14[3], m14[1] + m14[4], m14[2] + m14[5]};
		b_wdata <= p;
		b_waddr <= {r_ry[14], r_x[14][9:1]};
		b_we_e  <= v[14] && !r_x[14][0];
		b_we_o  <= v[14] && r_x[14][0];
	end

	// the job's slots released once its last pixel has read them
	rel     <= v[5] && e_last[5] && e_tex[5];
	rel_t   <= e_st[5];
	rel_b   <= e_sb[5];
	rel_two <= e_two[5];

	if(reset) begin
		for(k = 1; k <= NS; k = k + 1) v[k] <= 0;
		b_we_e <= 0; b_we_o <= 0; rel <= 0;
	end
end

// the band's read, from stage 9 (its words in stage 10, registered for 11)
assign b_raddr = {r_ry[9], r_x[9][9:1]};

// ---- the row cache: 4 slots, even and odd banks -------------------------------

genvar g;
generate
	for(g = 0; g < 4; g = g + 1) begin : slot
		wire w1 = cw1_we && cw1_slot == g;
		wire w2 = cw2_we && cw2_slot == g;
		mst_ram #(.AW(10), .DW(32)) even
		(
			.wclk(clk), .we(w1 | w2), .waddr(w1 ? cw1_addr : cw2_addr), .wdata(w1 ? cw1_data[31:0] : cw2_data[31:0]),
			.rclk(clk), .raddr(ra_e[g]), .q(qe[g])
		);
		mst_ram #(.AW(10), .DW(32)) odd
		(
			.wclk(clk), .we(w1 | w2), .waddr(w1 ? cw1_addr : cw2_addr), .wdata(w1 ? cw1_data[63:32] : cw2_data[63:32]),
			.rclk(clk), .raddr(ra_o[g]), .q(qo[g])
		);
	end
endgenerate

endmodule
