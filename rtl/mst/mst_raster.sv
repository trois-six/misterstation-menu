// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: a textured-quad rasterizer (ABI 1.7-draft, the
// prototype P0 of MiSTerStation's docs/research/mister-fpga-rasterizer.md;
// docs/rasterizer.md). It draws a list of axis-aligned quads (solid or
// textured, nearest or bilinear, tinted, blended source-over or copied)
// into a rectangle of a page in DDR:
//
//   * the frame is cut into bands of 16 rows; each band is drawn in an
//     on-chip band buffer (two copies of 1,024 x 16 pixels: one is written
//     out while the next band is drawn), walking the whole list, then
//     written to the page once: each output pixel costs one 4-byte write,
//     whatever the overdraw, and blending reads no DDR;
//   * the sequencer walks the list per band and queues each quad's pixel
//     rows; the texel rows they need go into a row cache of four slots
//     (mst_rast_pix), fetched by two row fetchers (mst_rast_fetch), one
//     on each of the core's DDR ports, ram2 first;
//   * the pixel pipeline (mst_rast_pix) draws a pixel a clock;
//   * the write-out reads a band's copy into bursts on ram1, writes the
//     clear colour behind itself (the copy is clean for its next band) and
//     computes the CRC-32 of what it writes.
//
// P3: AFFINE quads (turned textured triangles: a row table of spans and
// 32.32 starts, the steps su and sv) are drawn by mst_rast_aff, a band at
// a time, once the pixel pipeline's queue is empty; it reads their tables
// and its 2D texel cache's tiles on ram2, behind fetcher 2 (an
// mst_rast_arb without pacing: the port's own arbiter paces both).
//
// Control: MiSTerStation writes the list, then the control block at
// DESC_ADDR + 0x400 with a new seq. The core reads the control block every
// 2^POLL_W clocks (123 us: 65 KB/s) while it is idle, and the status
// block it writes at DESC_ADDR + 0x180 tells which seq is done. At the
// core's load, once the DDR3 clear is done, it takes the seq it finds as
// done (a stale block in DDR is not drawn again) and writes the status.
// Everything it reads or writes is bounded to the regions
// (0x21801000 - 0x3FFFFFFF): a frame or a quad outside is refused, as the
// model's rules say (model/mst_raster.c).
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_raster #(
	parameter [31:0] DESC_ADDR = 32'h21800000,
	parameter        POLL_W    = 14
)
(
	input             clk,
	input             reset,      // the core's reset (synchronized)
	input             clr_done,   // the DDR3 clear is done

	// ram1: reads and writes (behind mst_rast_arb)
	output     [28:0] m1_addr,
	output      [7:0] m1_burst,
	output            m1_rd,
	output            m1_we,
	output     [63:0] m1_din,
	output      [7:0] m1_be,
	input             m1_busy,
	input      [63:0] m1_dout,
	input             m1_dout_ready,

	// ram2: reads (behind mst_rast_arb)
	output     [28:0] m2_addr,
	output      [7:0] m2_burst,
	output            m2_rd,
	input             m2_busy,
	input      [63:0] m2_dout,
	input             m2_dout_ready,

	output            active,     // a frame is being drawn
	output reg  [7:0] pace = 0    // the frame's rate cap (flags[15:8]) for both port arbiters
);

localparam [31:0] RC_ADDR   = DESC_ADDR + 32'h400;
localparam [31:0] RS_ADDR   = DESC_ADDR + 32'h180;
localparam [31:0] RC_MAGIC  = 32'h5254534D;   // "MSTR"
localparam [31:0] RS_MAGIC  = 32'h5352534D;   // "MSRS"
localparam [31:0] VERSION   = 32'h00020002;   // the core's, 2.2 (2.0: 1.8-draft without the sprite layer; 2.1: AFFINE; 2.2: the compositor's underrun events)
localparam [32:0] REG_MIN   = 33'h021801000;
localparam [32:0] REG_END   = 33'h040000000;

////////////////////////////  the shared multiplier  ////////////////////////////
// a (12 bits) x b (32 bits), 12 clocks, the low 44 bits: the control's
// bounds and the sequencer's first row of a quad in a band and texture
// rows' addresses (never at the same time)

reg         c_mul_go = 0, s_mul_go = 0;
reg  [11:0] c_mul_a = 0, s_mul_a = 0;
reg  [31:0] c_mul_b = 0, s_mul_b = 0;
wire        mul_go = c_mul_go | s_mul_go;
reg  [43:0] mul_p = 0;
reg  [11:0] mul_r = 0;
reg  [43:0] mul_s = 0;
reg   [3:0] mul_n = 0;
wire        mul_busy = (mul_n != 4'd0) || mul_go;

always @(posedge clk) begin
	if(mul_go) begin
		mul_r <= s_mul_go ? s_mul_a : c_mul_a;
		mul_s <= {12'd0, s_mul_go ? s_mul_b : c_mul_b};
		mul_p <= 0;
		mul_n <= 4'd12;
	end
	else if(mul_n != 4'd0) begin
		if(mul_r[0]) mul_p <= mul_p + mul_s;
		mul_r <= mul_r >> 1;
		mul_s <= mul_s << 1;
		mul_n <= mul_n - 1'd1;
	end
end

////////////////////////////  declarations  ////////////////////////////

localparam [3:0] C_WAIT = 0, C_ARM = 1, C_CHECK3 = 2, C_IDLE = 3, C_POLL = 4, C_CHECK = 5, C_CHECK2 = 6,
                 C_LOAD = 7, C_VALID = 8, C_FILL = 9, C_DRAW = 10, C_STAT = 11, C_STATW = 12;
reg  [3:0] cs = C_WAIT;
wire       draw = (cs == C_DRAW);
// ram1's owner in the draw (the write-out and fetcher 1) or not (the
// control), registered: the port's mux off the state's decode
reg        md = 0;
always @(posedge clk) md <= draw;
// the control's busy: the port's, or ram1 still the draw's
wire       c_busy = m1_busy || md;
assign active = (cs == C_LOAD) || (cs == C_VALID) || (cs == C_FILL) || draw;

// the control block
reg [31:0] rc_seq = 0, rc_list = 0, rc_count = 0, rc_target = 0, rc_clear = 0, rc_magic = 0;
reg [15:0] rc_stride = 0;
reg  [7:0] rc_pace = 0;            // flags[15:8]
reg [15:0] ax = 0, ay = 0, aw = 0, ah = 0;
reg  [8:0] nq = 0;                 // quads taken (0 - 256)
reg [31:0] last_seq = 0;
wire [11:0] a_end = ay[11:0] + ah[11:0];   // past the area's last row

// status
reg [31:0] s_busy = 0, s_wait = 0, s_starve = 0, s_bandw = 0, s_pixels = 0, s_rd = 0, s_wr = 0, s_frames = 0, s_crc = 0;
reg [15:0] s_quads = 0, s_refused = 0;
reg        s_refuse = 0;
// the watchdog: a frame that makes no progress (no pixel, no beat written
// or landed) for 2^WD_W clocks (126 ms at 133 MHz) is stopped and reported
// (state bit 1) instead of holding the rasterizer for good
localparam WD_W = 24;
reg [WD_W-1:0] wdog = 0;
reg        s_abort = 0;

// the control master on ram1
reg [28:0] c_addr = 0;
reg  [7:0] c_burst = 0;
reg        c_rd = 0, c_we = 0;
reg [63:0] c_din = 0;
reg  [3:0] c_beat = 0;
reg [11:0] c_issued = 0, c_landed = 0;   // the list's words

reg [POLL_W-1:0] poll = 0;
reg  [1:0] clr_r = 0;

// the band buffer's fill
reg [13:0] fill_a = 0;
wire       filling = (cs == C_FILL) && !fill_a[13];

// list RAM: 256 quads x 8 words (two clocks from an address register to
// its word)
reg         l_we = 0;
reg  [10:0] l_waddr = 0;
reg  [63:0] l_wdata = 0;
reg  [10:0] l_raddr_c = 0, l_raddr_s = 0;
wire [63:0] l_q;
mst_ram #(.AW(11), .DW(64)) list_ram
(
	.wclk(clk), .we(l_we), .waddr(l_waddr), .wdata(l_wdata),
	.rclk(clk), .raddr(draw ? l_raddr_s : l_raddr_c), .q(l_q)
);

// the quads drawn
reg [255:0] qv = 0;

// validation
reg  [8:0] vq = 0;
reg  [2:0] vk = 0;
reg [63:0] vb0 = 0, vb1 = 0, vb2 = 0, vb3 = 0;
reg        vmul = 0, vck = 0, v_ok1 = 0, v_ok2 = 0, v_ok3 = 0;
reg [32:0] v_endr = 0;
reg        ck_ok = 0;
reg [32:0] ck_end = 0;

// the area's first row
reg [31:0] row0 = 0;
reg        row0_ok = 0;

reg        seq_go = 0;
wire       pix_frame_done;
reg        frame_drawn = 0;
wire       wo_idle;

// the pixel pipeline's and the fetchers' activity (counters)
wire       st_issue, st_wait, st_band, st_empty;
wire       f1_cw_we, f2_cw_we;
wire       o_beat;                  // a write-out beat accepted
wire [31:0] crc;

////////////////////////////  control  ////////////////////////////

wire [31:0] cw0 = m1_dout[31:0], cw1 = m1_dout[63:32];
wire [32:0] t_end = {1'b0, rc_target} + mul_p[32:0] + {18'd0, {1'b0, ax[11:0]} + {1'b0, aw[11:0]}, 2'b00};
wire        rc_ok = (aw >= 16'd2) && (aw <= 16'd1024) && !aw[0] && !ax[0] && (ah != 16'd0)
                    && ({1'b0, ax} + {1'b0, aw} <= 17'd4096) && ({1'b0, ay} + {1'b0, ah} <= 17'd4096)
                    && (rc_target[2:0] == 3'd0) && (rc_stride[2:0] == 3'd0) && (rc_list[2:0] == 3'd0)
                    && ({1'b0, rc_target} >= REG_MIN) && ({1'b0, rc_list} >= REG_MIN)
                    && ({1'b0, rc_list} + {18'd0, nq, 6'd0} <= REG_END);

// the quad checks (beats 0 - 2)
wire [15:0] v_px0 = vb0[47:32], v_py0 = vb0[63:48], v_px1 = vb1[15:0], v_py1 = vb1[31:16];
wire [31:0] v_op = vb0[31:0], v_base = vb1[63:32];
wire [15:0] v_w = vb2[47:32], v_h = vb2[63:48];
wire        v_aff = (v_op[3:0] == 4'd2);   // P3: AFFINE
wire        v_isq = (v_op[3:0] == 4'd1) || v_aff;
wire [31:0] v_tab = vb3[31:0];
wire [32:0] v_tend = {1'b0, v_tab} + {16'd0, v_py1 - v_py0, 5'd0};
wire        v_aok = !v_aff || (v_tex && v_tab[2:0] == 3'd0 && {1'b0, v_tab} >= REG_MIN && v_tend <= REG_END);
wire        v_geo = (v_op[7:6] <= 2'd1) && (v_px0 < v_px1) && (v_py0 < v_py1) && (v_px0 >= ax) && (v_py0 >= ay)
                    && ({1'b0, v_px1} <= {1'b0, ax} + {1'b0, aw}) && ({1'b0, v_py1} <= {1'b0, ay} + {1'b0, ah});
wire        v_tex = v_op[4];
wire        v_tgeo = (v_w != 16'd0) && (v_h != 16'd0) && (v_w <= (v_aff ? 16'd4095 : 16'd2047)) && (v_h <= 16'd4095)
                     && (v_base[1:0] == 2'd0) && ({1'b0, v_base} >= REG_MIN);
wire [32:0] v_end = {1'b0, v_base} + mul_p[32:0] + {15'd0, v_w, 2'b00};

always @(posedge clk) begin
	l_we     <= 0;
	c_mul_go <= 0;
	seq_go   <= 0;
	clr_r    <= {clr_r[0], clr_done};

	case(cs)
	C_WAIT: if(clr_r[1]) begin
		c_addr  <= RC_ADDR[31:3];
		c_burst <= 8'd8;
		c_rd    <= 1;
		c_beat  <= 0;
		cs      <= C_ARM;
	end

	// read the control block (8 beats); at the arm, its seq is done
	C_ARM, C_POLL: begin
		if(c_rd && !c_busy) c_rd <= 0;
		if(m1_dout_ready) begin
			c_beat <= c_beat + 1'd1;
			case(c_beat)
			4'd0: begin rc_seq <= cw0; rc_list <= cw1; end
			4'd1: begin rc_count <= cw0; rc_target <= cw1; end
			4'd2: begin rc_stride <= cw0[15:0]; ax <= cw1[15:0]; ay <= cw1[31:16]; end
			4'd3: begin aw <= cw0[15:0]; ah <= cw0[31:16]; rc_pace <= cw1[15:8]; end
			4'd4: rc_clear <= cw0;
			4'd7: rc_magic <= cw1;
			default: ;
			endcase
			if(c_beat == 4'd7) begin
				if(cs == C_ARM) begin
					last_seq <= rc_seq;
					s_refuse <= 0;
					cs       <= C_STAT;
				end
				else cs <= C_CHECK;
			end
		end
	end

	C_IDLE: begin
		poll <= poll + 1'd1;
		if(&poll) begin
			c_addr  <= RC_ADDR[31:3];
			c_burst <= 8'd8;
			c_rd    <= 1;
			c_beat  <= 0;
			cs      <= C_POLL;
		end
	end

	// a new frame? its bounds: (ay + ah - 1) * stride
	C_CHECK: begin
		nq <= (rc_count > 32'd256) ? 9'd256 : rc_count[8:0];
		if(rc_magic != RC_MAGIC || rc_seq == last_seq) cs <= C_IDLE;
		else begin
			c_mul_a  <= a_end - 12'd1;
			c_mul_b  <= {16'd0, rc_stride};
			c_mul_go <= 1;
			s_busy <= 0; s_wait <= 0; s_starve <= 0; s_bandw <= 0; s_pixels <= 0; s_rd <= 0; s_wr <= 0;
			s_quads <= 0; s_refused <= 0; s_refuse <= 0; s_crc <= 0; s_abort <= 0;
			cs <= C_CHECK2;
		end
	end
	// (the bounds registered, then compared: two stages)
	C_CHECK2: if(!mul_busy) begin
		last_seq <= rc_seq;
		ck_ok    <= rc_ok;
		ck_end   <= t_end;
		cs       <= C_CHECK3;
	end
	C_CHECK3: begin
		pace <= rc_pace;
		if(!ck_ok || ck_end > REG_END) begin
			s_refuse <= 1;
			cs <= C_STAT;
		end
		else begin
			c_issued <= 0;
			c_landed <= 0;
			vq <= 0; vk <= 0; vmul <= 0; vck <= 0;
			cs <= (nq == 9'd0) ? C_VALID : C_LOAD;
		end
	end

	// the list into the list RAM: bursts of 64 words, at most 256 in flight
	C_LOAD: begin
		if(c_rd && !c_busy) c_rd <= 0;
		else if(!c_rd && c_issued != {nq, 3'd0} && c_issued - c_landed <= 12'd192) begin
			c_addr   <= rc_list[31:3] + {17'd0, c_issued};
			c_burst  <= ({nq, 3'd0} - c_issued > 12'd64) ? 8'd64 : ({nq, 3'd0} - c_issued);
			c_rd     <= 1;
			c_issued <= c_issued + (({nq, 3'd0} - c_issued > 12'd64) ? 12'd64 : ({nq, 3'd0} - c_issued));
		end
		if(m1_dout_ready) begin
			l_we     <= 1;
			l_waddr  <= c_landed[10:0];
			l_wdata  <= m1_dout;
			c_landed <= c_landed + 1'd1;
			s_rd     <= s_rd + 1'd1;
			if(c_landed + 1'd1 == {nq, 3'd0}) cs <= C_VALID;
		end
	end

	// the quads' checks: beats 0 - 2, then (h - 1) * stride for a texture
	C_VALID: begin
		if(vq == nq) begin
			fill_a   <= 0;
			c_mul_a  <= ay[11:0];
			c_mul_b  <= {16'd0, rc_stride};
			c_mul_go <= 1;
			row0_ok  <= 0;
			cs       <= C_FILL;
		end
		else if(!vmul) begin
			vk <= vk + 1'd1;
			l_raddr_c <= {vq[7:0], vk};
			if(vk == 3'd2) vb0 <= l_q;
			if(vk == 3'd3) vb1 <= l_q;
			if(vk == 3'd4) vb2 <= l_q;
			if(vk == 3'd5) begin
				vb3      <= l_q;
				c_mul_a  <= vb2[59:48] - 12'd1;   // h - 1 (h <= 4095)
				c_mul_b  <= {16'd0, vb2[15:0]};
				c_mul_go <= 1;
				vmul     <= 1;
			end
		end
		else if(!mul_busy && !vck) begin
			// (the checks registered, then decided)
			vck    <= 1;
			v_ok1  <= v_isq;
			v_ok2  <= v_geo && (!v_tex || v_tgeo) && v_aok;
			v_ok3  <= !v_tex;
			v_endr <= v_end;
		end
		else if(vck) begin
			vck <= 0;
			if(v_ok1) begin
				if(v_ok2 && (v_ok3 || v_endr <= REG_END)) begin
					qv[vq[7:0]] <= 1;
					s_quads     <= s_quads + 1'd1;
				end
				else begin
					qv[vq[7:0]] <= 0;
					s_refused   <= s_refused + 1'd1;
				end
			end
			else qv[vq[7:0]] <= 0;
			vq   <= vq + 1'd1;
			vk   <= 0;
			vmul <= 0;
		end
	end

	// both band copies to the clear colour (8,192 clocks); the area's
	// first row address meanwhile
	C_FILL: begin
		wdog <= 0;
		if(!fill_a[13]) fill_a <= fill_a + 1'd1;
		if(!mul_busy && !row0_ok) begin
			row0    <= rc_target + mul_p[31:0] + {18'd0, ax[11:0], 2'b00};
			row0_ok <= 1;
		end
		if(fill_a[13] && row0_ok) begin
			seq_go      <= 1;
			frame_drawn <= 0;
			cs          <= C_DRAW;
		end
	end

	C_DRAW: begin
		if(pix_frame_done) frame_drawn <= 1;
		if(frame_drawn && wo_idle && !seq_go) begin
			s_crc    <= ~crc;
			s_frames <= s_frames + 1'd1;
			cs       <= C_STAT;
		end
		// the watchdog: stopped with nothing on the port (no write burst
		// under way, no row being fetched), so that the status's burst is
		// the port's next one
		if(st_issue || o_beat || f1_cw_we || f2_cw_we || seq_go) wdog <= 0;
		else if(~&wdog) wdog <= wdog + 1'd1;
		else if(w_left == 8'd0 && f1_idle && f2_idle) begin
			s_abort <= 1;
			cs      <= C_STAT;
		end
		if(st_issue) s_pixels <= s_pixels + 1'd1;
		if(st_wait || aff_wait) s_wait <= s_wait + 1'd1;
		if(st_band)  s_bandw  <= s_bandw + 1'd1;
		if(st_empty && !frame_drawn) s_starve <= s_starve + 1'd1;
		s_rd <= s_rd + {31'd0, f1_cw_we} + {31'd0, f2_cw_we};
		if(o_beat) s_wr <= s_wr + 1'd1;
	end

	// the status block: 8 beats
	C_STAT: begin
		c_addr  <= RS_ADDR[31:3];
		c_burst <= 8'd8;
		c_we    <= 1;
		c_beat  <= 0;
		c_din   <= {VERSION, RS_MAGIC};
		cs      <= C_STATW;
	end
	C_STATW: if(!c_busy) begin
		c_beat <= c_beat + 1'd1;
		case(c_beat)
		4'd0: c_din <= {s_refused, 14'd0, s_abort, s_refuse, last_seq};
		4'd1: c_din <= {s_busy, 16'd0, s_quads};
		4'd2: c_din <= {s_crc, s_wait};
		4'd3: c_din <= {s_starve, s_pixels};
		4'd4: c_din <= {s_rd, s_bandw};
		4'd5: c_din <= {s_frames, s_wr};
		4'd6: c_din <= 64'd0;
		default: begin
			c_we <= 0;
			poll <= 0;
			cs   <= C_IDLE;
		end
		endcase
	end
	default: cs <= C_WAIT;
	endcase

	if(active) s_busy <= s_busy + 1'd1;

	if(reset) begin
		cs <= C_WAIT;
		c_rd <= 0; c_we <= 0;
		frame_drawn <= 0;
	end
end

////////////////////////////  the sequencer  ////////////////////////////

reg [11:0] by = 0, bend = 0;       // the band's rows [by, bend)
reg  [8:0] q = 0;
reg  [2:0] qk = 0;
// the quad's fields
reg [31:0] f_op = 0, f_base = 0, f_u0 = 0, f_du = 0, f_v0 = 0, f_dv = 0, f_col = 0, f_tab = 0;
reg [11:0] f_px0 = 0, f_py0 = 0, f_px1 = 0, f_py1 = 0;
reg        f_qv = 0;               // the quad is drawn (qv[q], registered while it is read)
reg [15:0] f_stride = 0;
reg [11:0] f_w = 0, f_h = 0;
wire       f_tex = f_op[4], f_lin = f_op[5];
// the row
reg [11:0] y = 0, yl = 0;
reg [31:0] v = 0;
reg [11:0] r0 = 0, r1 = 0;
reg        two = 0;
reg  [7:0] wy = 0;
reg  [1:0] st = 0, sb = 0;
reg        bot = 0;                // looking up the bottom row

// the row cache's slots
reg  [7:0] tag_q[0:3];
reg [11:0] tag_r[0:3];
reg  [3:0] tag_v = 0;
reg  [2:0] cnt[0:3];
reg  [3:0] rdy = 0;
reg  [3:0] off = 0;
reg  [1:0] rr = 0;
reg  [3:0] inc = 0;

// the fetch request
reg        fq_v = 0;
reg  [1:0] fq_slot = 0;
reg [28:0] fq_addr = 0;
reg [10:0] fq_words = 0;
wire       f1_ready, f2_ready, f1_ack, f2_ack, f1_done, f2_done, f1_idle, f2_idle;
wire [1:0] f1_dslot, f2_dslot;

// the pixel pipeline's queue
wire       j_full;
// P3: mst_rast_aff
reg        aff_go = 0;
wire       aff_busy, aff_clrb, aff_wait, pix_qidle;
wire       rel, rel_two;
wire [1:0] rel_t, rel_b;

localparam [4:0] S_IDLE = 0, S_BAND = 1, S_QRD = 2, S_QTEST = 3, S_QMUL = 4, S_ROW = 5, S_LOOK = 6,
                 S_AMUL = 7, S_FETCH = 8, S_PUSH = 9, S_NEXTQ = 10, S_EOB = 11, S_EOF = 12,
                 S_AWAIT = 13, S_AGO = 14, S_ADONE = 15, S_LOOK2 = 16;
reg  [4:0] ss = S_IDLE;
// the lookup's result, registered (S_LOOK computes, S_LOOK2 acts: the tag
// compare and the free slot's search off the allocation's paths)
reg        lk_hit = 0, lk_free = 0;
reg  [1:0] lk_hs = 0, lk_fs = 0;

wire j_push = !j_full && (ss == S_PUSH || ss == S_EOB || ss == S_EOF);
wire j_eob  = (ss == S_EOB || ss == S_EOF);
wire j_eof  = (ss == S_EOF);

// the row's texel rows: v >> 16 clamped
wire        vneg = v[31];
wire        vge = !vneg && ({1'b0, v[30:16]} >= {4'd0, f_h} - 16'd1);
wire [11:0] vr0 = vneg ? 12'd0 : vge ? f_h - 12'd1 : v[27:16];

// the slot of a row, if cached; a free slot from the round-robin pointer
wire [11:0] look_r = bot ? r1 : r0;
reg         hit, free;
reg   [1:0] hit_s, free_s, fs;
integer i;
always @(*) begin
	hit = 0; hit_s = 0;
	for(i = 0; i < 4; i = i + 1)
		if(tag_v[i] && tag_q[i] == q[7:0] && tag_r[i] == look_r) begin
			hit = 1; hit_s = i[1:0];
		end
	free = 0; free_s = 0;
	for(i = 3; i >= 0; i = i - 1) begin
		fs = rr + i[1:0];
		if(cnt[fs] == 3'd0 && !inc[fs]) begin
			free = 1; free_s = fs;
		end
	end
end

wire [31:0] fq_byte = f_base + mul_p[31:0];
wire [11:0] fq_w2 = {11'd0, fq_byte[2]} + {1'b0, f_w[10:0]} + 12'd1;

always @(posedge clk) begin
	s_mul_go <= 0;
	inc      <= 0;
	aff_go   <= 0;

	case(ss)
	S_IDLE: if(seq_go) begin
		by    <= ay[11:0];
		tag_v <= 0;
		rdy   <= 0;
		for(i = 0; i < 4; i = i + 1) cnt[i] <= 0;
		ss    <= S_BAND;
	end

	S_BAND: begin
		bend <= (a_end - by > 12'd16) ? by + 12'd16 : a_end;
		q    <= 0;
		qk   <= 0;
		ss   <= (nq == 9'd0) ? S_EOB : S_QRD;
	end

	// the quad's beats 0 - 5
	S_QRD: begin
		qk <= qk + 1'd1;
		l_raddr_s <= {q[7:0], qk};
		case(qk)
		3'd2: begin f_op <= l_q[31:0]; f_px0 <= l_q[43:32]; f_py0 <= l_q[59:48]; end
		3'd3: begin f_px1 <= l_q[11:0]; f_py1 <= l_q[27:16]; f_base <= l_q[63:32]; end
		3'd4: begin f_stride <= l_q[15:0]; f_w <= l_q[43:32]; f_h <= l_q[59:48]; end
		3'd5: begin f_tab <= l_q[31:0]; f_u0 <= l_q[63:32]; end
		3'd6: begin f_du <= l_q[31:0]; f_v0 <= l_q[63:32]; end
		3'd7: begin f_dv <= l_q[31:0]; f_col <= l_q[63:32]; f_qv <= qv[q[7:0]]; ss <= S_QTEST; end
		default: ;
		endcase
	end

	S_QTEST: begin
		if(!f_qv || f_py0 >= bend || f_py1 <= by) ss <= S_NEXTQ;
		else if(f_op[3:0] == 4'd2) begin
			// P3: an AFFINE quad's rows of the band, to mst_rast_aff
			y  <= (f_py0 > by) ? f_py0 : by;
			yl <= (f_py1 < bend) ? f_py1 : bend;
			ss <= S_AWAIT;
		end
		else begin
			y  <= (f_py0 > by) ? f_py0 : by;
			yl <= (f_py1 < bend) ? f_py1 : bend;
			s_mul_a  <= ((f_py0 > by) ? f_py0 : by) - f_py0;
			s_mul_b  <= f_dv;
			s_mul_go <= 1;
			ss <= S_QMUL;
		end
	end
	S_QMUL: if(!mul_busy) begin
		v  <= f_v0 + mul_p[31:0];
		ss <= S_ROW;
	end

	// the row's texel rows
	S_ROW: begin
		r0  <= vr0;
		r1  <= vr0 + 12'd1;
		two <= f_tex && f_lin && !vneg && !vge;
		wy  <= (f_tex && f_lin && !vneg && !vge) ? v[15:8] : 8'd0;
		bot <= 0;
		ss  <= f_tex ? S_LOOK : S_PUSH;
	end

	// a texel row: cached, or a free slot and its fetch
	S_LOOK: begin
		lk_hit  <= hit;
		lk_hs   <= hit_s;
		lk_free <= free;
		lk_fs   <= free_s;
		ss      <= S_LOOK2;
	end
	// (a slot found free stays free: only this state claims slots; one
	// freed meanwhile waits for the next lookup)
	S_LOOK2: begin
		if(lk_hit) begin
			inc[lk_hs] <= 1;
			if(bot) sb <= lk_hs; else begin st <= lk_hs; sb <= lk_hs; end
			if(!bot && two) begin bot <= 1; ss <= S_LOOK; end
			else ss <= S_PUSH;
		end
		else if(lk_free) begin
			inc[lk_fs]   <= 1;
			tag_q[lk_fs] <= q[7:0];
			tag_r[lk_fs] <= look_r;
			tag_v[lk_fs] <= 1;
			rdy[lk_fs]   <= 0;
			rr           <= lk_fs + 1'd1;
			fq_slot      <= lk_fs;
			if(bot) sb <= lk_fs; else begin st <= lk_fs; sb <= lk_fs; end
			s_mul_a  <= look_r;
			s_mul_b  <= {16'd0, f_stride};
			s_mul_go <= 1;
			ss <= S_AMUL;
		end
		else ss <= S_LOOK;
	end
	S_AMUL: if(!mul_busy) begin
		fq_addr  <= fq_byte[31:3];
		fq_words <= fq_w2[11:1];
		off[fq_slot] <= fq_byte[2];
		fq_v <= 1;
		ss   <= S_FETCH;
	end
	S_FETCH: if(f1_ack || f2_ack) begin
		fq_v <= 0;
		if(!bot && two) begin
			bot <= 1;
			ss  <= S_LOOK;
		end
		else ss <= S_PUSH;
	end

	S_PUSH: if(!j_full) begin
		y <= y + 1'd1;
		v <= v + f_dv;
		ss <= (y + 1'd1 == yl) ? S_NEXTQ : S_ROW;
	end

	// P3: the queue drained, then the affine quad's band handed over, then
	// waited for
	S_AWAIT: if(!j_full && pix_qidle && !aff_busy && !aff_clrb) begin
		aff_go <= 1;
		ss     <= S_AGO;
	end
	S_AGO: ss <= S_ADONE;   // (its busy rises a clock after go)
	S_ADONE: if(!aff_busy) ss <= S_NEXTQ;

	S_NEXTQ: begin
		q  <= q + 1'd1;
		qk <= 0;
		ss <= (q + 1'd1 == nq) ? S_EOB : S_QRD;
	end

	// the band's end, then the next band or the frame's end
	S_EOB: if(!j_full) begin
		by <= bend;
		ss <= (bend == a_end) ? S_EOF : S_BAND;
	end
	S_EOF: if(!j_full) ss <= S_IDLE;
	default: ss <= S_IDLE;
	endcase

	// the slots: claimed by the sequencer, released by the pixel pipeline,
	// ready when their row has landed
	for(i = 0; i < 4; i = i + 1)
		if(!(ss == S_IDLE && seq_go))
			cnt[i] <= cnt[i] + (inc[i] ? 3'd1 : 3'd0)
			          - ((rel && (rel_t == i[1:0] || (rel_two && rel_b == i[1:0]))) ? 3'd1 : 3'd0);
	if(f1_done) rdy[f1_dslot] <= 1;
	if(f2_done) rdy[f2_dslot] <= 1;

	if(reset || !draw) begin
		ss   <= S_IDLE;
		fq_v <= 0;
	end
end

////////////////////////////  the fetchers  ////////////////////////////

wire        f1_rd;
wire [28:0] f1_addr;
wire  [7:0] f1_burst;
wire  [1:0] f1_cw_slot, f2_cw_slot;
wire  [9:0] f1_cw_addr, f2_cw_addr;
wire [63:0] f1_cw_data, f2_cw_data;

reg  g_wo = 0;                      // ram1's grant in the draw: the write-out, else fetcher 1
wire f1_busy = m1_busy || g_wo || !md;

mst_rast_fetch fetch1
(
	.clk(clk), .reset(reset || !draw),
	.req(fq_v && !f2_ready), .req_slot(fq_slot), .req_addr(fq_addr), .req_words(fq_words),
	.req_ack(f1_ack), .req_ready(f1_ready),
	.ddr_addr(f1_addr), .ddr_burst(f1_burst), .ddr_rd(f1_rd), .ddr_busy(f1_busy),
	.ddr_dout(m1_dout), .ddr_dout_ready(m1_dout_ready && draw),
	.cw_we(f1_cw_we), .cw_slot(f1_cw_slot), .cw_addr(f1_cw_addr), .cw_data(f1_cw_data),
	.done(f1_done), .done_slot(f1_dslot), .idle(f1_idle)
);

// fetcher 2 and (P3) mst_rast_aff share ram2: fetcher 2 first (an
// mst_rast_arb without pacing; the port's own arbiter paces both)
wire [28:0] g2_addr, a2_addr;
wire  [7:0] g2_burst, a2_burst;
wire        g2_rd, g2_busy, g2_dr, a2_rd, a2_busy, a2_dr;
wire [63:0] r2_dout;
wire        r2_we_unused;
wire [63:0] r2_din_unused;
wire  [7:0] r2_be_unused;

mst_rast_fetch fetch2
(
	.clk(clk), .reset(reset || !draw),
	.req(fq_v), .req_slot(fq_slot), .req_addr(fq_addr), .req_words(fq_words),
	.req_ack(f2_ack), .req_ready(f2_ready),
	.ddr_addr(g2_addr), .ddr_burst(g2_burst), .ddr_rd(g2_rd), .ddr_busy(g2_busy),
	.ddr_dout(r2_dout), .ddr_dout_ready(g2_dr),
	.cw_we(f2_cw_we), .cw_slot(f2_cw_slot), .cw_addr(f2_cw_addr), .cw_data(f2_cw_data),
	.done(f2_done), .done_slot(f2_dslot), .idle(f2_idle)
);

mst_rast_arb #(.PACE(0)) arb_aff
(
	.clk(clk),
	.a_addr(g2_addr), .a_burst(g2_burst), .a_rd(g2_rd), .a_we(1'b0), .a_din(64'd0), .a_be(8'hFF),
	.a_busy(g2_busy), .a_dout_ready(g2_dr),
	.b_addr(a2_addr), .b_burst(a2_burst), .b_rd(a2_rd), .b_we(1'b0), .b_din(64'd0), .b_be(8'hFF),
	.b_busy(a2_busy), .b_dout_ready(a2_dr), .dout(r2_dout), .b_pace(8'd0), .b_stop(1'b0),
	.ddr_addr(m2_addr), .ddr_burst(m2_burst), .ddr_rd(m2_rd), .ddr_we(r2_we_unused), .ddr_din(r2_din_unused),
	.ddr_be(r2_be_unused), .ddr_busy(m2_busy), .ddr_dout(m2_dout), .ddr_dout_ready(m2_dout_ready)
);

// P3: the turned triangles
wire        aw_v;
wire  [3:0] aw_ry;
wire [10:0] aw_x;
wire [31:0] aw_t00, aw_t01, aw_t10, aw_t11;
wire  [7:0] aw_wx, aw_wy;
wire [15:0] p_rowbusy;
wire        p_front, p_band;
reg         aff_clr = 0;
always @(posedge clk) aff_clr <= (cs == C_VALID) && (vq == nq);

mst_rast_aff aff
(
	.clk(clk), .reset(reset || !draw), .clr(aff_clr), .clr_busy(aff_clrb),
	.go(aff_go), .busy(aff_busy),
	.q_id(q[7:0]), .q_tab(f_tab + {15'd0, y - f_py0, 5'd0}), .q_rows(yl[4:0] - y[4:0]),
	.q_ry0(y[3:0] - by[3:0]),
	.q_px0(f_px0), .q_px1(f_px1), .q_ax(ax[11:0]),
	.q_su({f_du, f_u0}), .q_sv({f_dv, f_v0}),
	.q_base(f_base), .q_stride(f_stride), .q_w(f_w), .q_h(f_h), .q_lin(f_lin), .q_xrgb(f_op[9]),
	.row_busy(p_rowbusy), .front_busy(p_front), .band_busy(p_band),
	.o_v(aw_v), .o_ry(aw_ry), .o_x(aw_x), .o_t00(aw_t00), .o_t01(aw_t01), .o_t10(aw_t10), .o_t11(aw_t11),
	.o_wx(aw_wx), .o_wy(aw_wy), .st_wait(aff_wait),
	.m_addr(a2_addr), .m_burst(a2_burst), .m_rd(a2_rd), .m_busy(a2_busy), .m_dout(r2_dout), .m_dout_ready(a2_dr)
);

////////////////////////////  the pixel pipeline and the band buffer  ////////////////////////////

wire [12:0] p_raddr, p_waddr;
wire [31:0] p_wdata;
wire        p_we_e, p_we_o, dcopy, band_done;
reg   [1:0] copy_busy = 0;

// the write-out's read of a copy, its clear behind
reg         o_act = 0;
reg         o_copy = 0;
reg   [1:0] o_own = 0;              // the copy the write-out owns, registered (the RAMs' address muxes)
reg   [3:0] o_r = 0;
reg   [8:0] o_k = 0;
wire [12:0] o_raddr = {o_r, o_k};
reg  [12:0] o_waddr = 0;
reg         o_we = 0;

wire [31:0] be_q[0:1], bo_q[0:1];
genvar g;
generate
	for(g = 0; g < 2; g = g + 1) begin : band
		wire own_o = o_own[g];
		wire [12:0] ra = own_o ? o_raddr : p_raddr;
		wire        we_e = filling | (own_o ? o_we : (dcopy == g) && p_we_e);
		wire        we_o = filling | (own_o ? o_we : (dcopy == g) && p_we_o);
		wire [12:0] wa = filling ? fill_a[12:0] : own_o ? o_waddr : p_waddr;
		wire [31:0] wd = (filling || own_o) ? rc_clear : p_wdata;
		mst_ram #(.AW(13), .DW(32)) even
		(
			.wclk(clk), .we(we_e), .waddr(wa), .wdata(wd),
			.rclk(clk), .raddr(ra), .q(be_q[g])
		);
		mst_ram #(.AW(13), .DW(32)) odd
		(
			.wclk(clk), .we(we_o), .waddr(wa), .wdata(wd),
			.rclk(clk), .raddr(ra), .q(bo_q[g])
		);
	end
endgenerate

mst_rast_pix pix
(
	.clk(clk), .reset(reset || !draw),
	.j_push(j_push), .j_eob(j_eob), .j_eof(j_eof),
	.j_ry(y[3:0] - by[3:0]),
	.j_x0(f_px0[10:0] - ax[10:0]), .j_x1(f_px1[10:0] - ax[10:0]),
	.j_u0(f_u0), .j_du(f_du), .j_tex(f_tex), .j_lin(f_lin), .j_copy(f_op[7:6] == 2'd1), .j_keep(f_op[8]),
	.j_xrgb(f_op[9]), .j_col(f_col), .j_tw(f_w), .j_st(st), .j_sb(sb), .j_two(two), .j_wy(wy),
	.j_full(j_full),
	.slot_rdy(rdy), .slot_off(off),
	.rel(rel), .rel_t(rel_t), .rel_b(rel_b), .rel_two(rel_two),
	.cw1_we(f1_cw_we), .cw1_slot(f1_cw_slot), .cw1_addr(f1_cw_addr), .cw1_data(f1_cw_data),
	.cw2_we(f2_cw_we), .cw2_slot(f2_cw_slot), .cw2_addr(f2_cw_addr), .cw2_data(f2_cw_data),
	.b_raddr(p_raddr), .b_rdata0({bo_q[0], be_q[0]}), .b_rdata1({bo_q[1], be_q[1]}),
	.b_we_e(p_we_e), .b_we_o(p_we_o), .b_waddr(p_waddr), .b_wdata(p_wdata),
	.dcopy(dcopy), .copy_busy(copy_busy),
	.band_done(band_done), .frame_done(pix_frame_done),
	.st_issue(st_issue), .st_wait(st_wait), .st_band(st_band), .st_empty(st_empty),
	.a_v(aw_v), .a_ry(aw_ry), .a_x(aw_x), .a_t00(aw_t00), .a_t01(aw_t01), .a_t10(aw_t10), .a_t11(aw_t11),
	.a_wx(aw_wx), .a_wy(aw_wy), .a_col(f_col), .a_cpy(f_op[7:6] == 2'd1), .a_keep(f_op[8]),
	.row_busy(p_rowbusy), .front_busy(p_front), .q_idle(pix_qidle), .band_busy(p_band)
);

////////////////////////////  the write-out  ////////////////////////////

// The bands come out in order, band b from row ay + 16 b, each from the
// copy it was drawn in. Reads a word (two pixels) a clock into an 8-word
// FIFO, writing the clear colour behind; bursts of up to 64 beats a row
// leave as the FIFO fills (a gap when it runs dry: the burst keeps the
// port).

reg        o_pend = 0;              // a band waits for the write-out
reg        o_pcopy = 0;
reg [11:0] o_by = 0;                // the next band's first row
reg  [4:0] o_rows = 0;
reg [31:0] o_row = 0;               // the byte address of the row being written
reg  [4:0] o_wr = 0;                // rows written
reg  [9:0] o_wk = 0;                // words of the row in bursts
wire [9:0] o_words = aw[10:1];
reg        o_rv = 0;                // a read issued last clock
reg        o_rv2 = 0;               // its words registered
reg [63:0] o_q0 = 0, o_q1 = 0;
reg  [3:0] o_n = 0;                 // the FIFO's words
reg [63:0] o_f[0:7];
reg  [2:0] o_fw = 0, o_fr = 0;
reg        o_rdone = 0;
reg [28:0] w_addr = 0;
reg  [7:0] w_burst = 0;
reg  [7:0] w_left = 0;              // beats of the burst still to send
reg [31:0] crc_r = 32'hFFFFFFFF;
reg [63:0] o_crc_d = 0;
reg        o_crc_v = 0;

assign crc = crc_r;
assign wo_idle = !o_act && !o_pend;

wire w_we = (w_left != 8'd0) && (o_n != 4'd0);
assign o_beat = md && g_wo && w_we && !m1_busy;
wire o_can_read = o_act && o_own[o_copy] && !o_rdone && ({1'b0, o_n} + {4'd0, o_rv} + {4'd0, o_rv2} < 5'd7);
wire [9:0] o_nb = (o_words - o_wk > 10'd64) ? 10'd64 : (o_words - o_wk);

function automatic [31:0] crc64(input [31:0] c, input [63:0] d);
	integer b;
	reg [31:0] r;
	begin
		r = c;
		for(b = 0; b < 64; b = b + 1)
			r = (r >> 1) ^ ((r[0] ^ d[b]) ? 32'hEDB88320 : 32'd0);
		crc64 = r;
	end
endfunction

always @(posedge clk) begin
	o_we    <= 0;
	o_rv    <= 0;
	o_rv2   <= o_rv;
	o_own   <= {o_act && o_copy, o_act && !o_copy};
	o_crc_v <= 0;

	// a band drawn (dcopy has already moved to the next copy): its copy
	// busy until written out
	if(band_done) begin
		copy_busy[~dcopy] <= 1;
		o_pend  <= 1;
		o_pcopy <= ~dcopy;
	end

	if(!o_act && o_pend && !band_done) begin
		o_act   <= 1;
		o_pend  <= 0;
		o_copy  <= o_pcopy;
		o_rows  <= (a_end - o_by > 12'd16) ? 5'd16 : (a_end - o_by);
		o_by    <= o_by + 12'd16;
		o_r     <= 0;
		o_k     <= 0;
		o_wr    <= 0;
		o_wk    <= 0;
		o_rdone <= 0;
	end

	// read the copy, a word a clock, the clear colour written behind
	if(o_can_read) begin
		o_rv    <= 1;
		o_we    <= 1;
		o_waddr <= o_raddr;
		if({1'b0, o_k} + 10'd1 == o_words) begin
			o_k <= 0;
			o_r <= o_r + 1'd1;
			if({1'b0, o_r} + 5'd1 == o_rows) o_rdone <= 1;
		end
		else o_k <= o_k + 1'd1;
	end
	// the copies' words registered as they leave the RAMs, then the one
	// read into the FIFO
	o_q0 <= {bo_q[0], be_q[0]};
	o_q1 <= {bo_q[1], be_q[1]};
	if(o_rv2) begin
		o_f[o_fw] <= o_copy ? o_q1 : o_q0;
		o_fw      <= o_fw + 1'd1;
		o_crc_d   <= o_copy ? o_q1 : o_q0;
		o_crc_v   <= 1;
	end
	if(o_crc_v) crc_r <= crc64(crc_r, o_crc_d);
	o_n <= o_n + (o_rv2 ? 4'd1 : 4'd0) - (o_beat ? 4'd1 : 4'd0);
	if(o_beat) o_fr <= o_fr + 1'd1;

	// the bursts: one at a time, up to 64 beats, within a row
	if(o_beat) begin
		w_left <= w_left - 1'd1;
		if(w_left == 8'd1 && o_wk == o_words) begin
			o_wk  <= 0;
			o_wr  <= o_wr + 1'd1;
			o_row <= o_row + {16'd0, rc_stride};
			if(o_wr + 1'd1 == o_rows) begin
				o_act <= 0;
				copy_busy[o_copy] <= 0;
			end
		end
	end
	else if(o_act && w_left == 8'd0 && o_wr != o_rows && o_n != 4'd0) begin
		w_addr  <= o_row[31:3] + {19'd0, o_wk};
		w_burst <= o_nb[7:0];
		w_left  <= o_nb[7:0];
		o_wk    <= o_wk + o_nb;
	end

	if(cs == C_FILL) begin
		o_row  <= row0;
		o_by   <= ay[11:0];
		crc_r  <= 32'hFFFFFFFF;
		copy_busy <= 0;
		o_act  <= 0;
		o_pend <= 0;
		w_left <= 0;
		o_n    <= 0;
		o_fw   <= 0;
		o_fr   <= 0;
	end
	if(reset) begin
		o_act <= 0; o_pend <= 0; w_left <= 0; o_n <= 0; o_fw <= 0; o_fr <= 0; o_rv2 <= 0;
	end
end

////////////////////////////  ram1: the control, the write-out, fetcher 1  ////////////////////////////

// in the draw: the write-out and fetcher 1; a write burst never split, a
// read command never withdrawn
wire wo_req = (w_left != 8'd0);

always @(posedge clk) begin
	if(!md) g_wo <= 0;
	else if(g_wo) begin
		if(!wo_req && f1_rd) g_wo <= 0;
	end
	else begin
		if(!f1_rd && wo_req) g_wo <= 1;
	end
end

assign m1_addr  = !md ? c_addr  : g_wo ? w_addr  : f1_addr;
assign m1_burst = !md ? c_burst : g_wo ? w_burst : f1_burst;
assign m1_rd    = !md ? c_rd    : g_wo ? 1'b0    : f1_rd;
assign m1_we    = !md ? c_we    : g_wo ? w_we    : 1'b0;
assign m1_din   = !md ? c_din   : o_f[o_fr];
assign m1_be    = 8'hFF;

endmodule
