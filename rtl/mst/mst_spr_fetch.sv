// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: the sprite layer's memory side (ABI 1.6). It
// holds the frame's sprite list, finds each output line's spans, keeps the
// sprites' source rows in a row cache and fetches the missing ones through
// whichever of the core's two DDR ports has room.
//
// * The list: the compositor reads the sprite descriptors into list_ram
//   (64 sprites x 8 words) in the vertical blank; parse then checks every
//   sprite (enabled, a source size, inside the regions, its rows at most
//   1024 bytes with their first word's offset, its palette loaded): ok[].
//
// * Lines (fetch side, line P, up to 3 output lines ahead of the display
//   Ld, as the other fetchers): the first 8 ok sprites (list order) whose
//   destination rows hold P are the line's spans. For each, its vertical
//   position ay = offs_y + (P - dst_y) * step_y gives its top source row
//   and, bilinear, the bottom one (the background's rule) and fy. Each
//   row is looked up in the cache; a missing one gets a free entry and a
//   fetch job. The span's record (its destination, horizontal DDA, format,
//   opacity, cache entries, the rows' pixel offsets and fy) goes to the
//   pixel side's span table (mst_spr_layer), 4 lines x 8 spans.
//
// * The row cache: 32 entries of 128 words (1 KiB: 256 pixels of 32 bits,
//   512 of 16, 1024 of 8), tagged {sprite, row}, in the pixel side's
//   memory. An entry is free when no line from Ld on needs it (its last
//   user sl_u is below Ld), its row was wholly issued and its data has
//   landed. A sprite row needed by several output lines (upscaling, or the
//   bilinear bottom row of one line being the top row of the next) is
//   fetched once. The cache is non-blocking: the fetcher goes on with the
//   other rows while a row is on its way, and the display side tells, per
//   span, whether its rows have landed; a late span is left out of its
//   line (the sampler gets in = 0), the others are drawn.
//
// * Fetching: jobs (a row: an entry, a word address, a length) queue for
//   the issuer, which cuts them in bursts of up to 64 beats and merges
//   consecutive jobs into one burst when the second starts where the first
//   ends (a sprite whose stride is its row's length: its rows lie end to
//   end): a burst then carries the end of one row and the start of the
//   next, at most two destinations, the beat at which it changes being in
//   its record. Each burst goes to the port that has room (ram2 first, then
//   ram1; mst_spr_arb says when a burst would go on the port at once), at
//   most INFLIGHT bursts in flight per port. A burst the port's primary
//   master keeps waiting (not granted a clock after it was presented) is
//   withdrawn, never having been on the port, and goes to whichever port
//   has room then. Each port's data lands in a
//   FIFO of 256 words (a port takes a burst only while the beats it owes
//   fit in it), and both FIFOs drain into the cache at a word a clock.
//
// * Display side (line Ld, registered, three clocks after line_adv):
//   whether the line's records are there (lok), their number (n), which
//   spans' rows have landed (mask), and rdy (no sprites this frame, or the
//   records there and every span ready).
//
// The compositor starts it with the frame's configuration (start) and
// stops it at the vertical sync (abort): it issues no more bursts and is
// idle once those in flight have drained into the cache.
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_spr_fetch #(
	parameter INFLIGHT = 3          // bursts in flight per port, at most 7
)
(
	input             clk,

	// the sprite list, from the compositor's read path: word {sprite, word}
	input             lw_en,
	input       [8:0] lw_addr,
	input      [63:0] lw_data,

	// configuration (static from parse to idle)
	input       [6:0] count,        // sprites (0 - 64)
	input       [2:0] npal,         // palettes loaded (0 - 4)
	input      [11:0] H,            // the frame's height

	// control
	input             parse,        // the list has landed: check it
	output            parse_busy,
	output            rej,          // a sprite was left out (once parsed)
	input             start,        // the frame's configuration is applied
	input             abort,        // vertical sync: stop fetching
	output            idle,
	input      [11:0] Ld,           // the displayed line (the compositor's)
	input             line_adv,     // Ld advances at this clock

	// line Ld's state
	output            rdy,          // no sprites, or line Ld's spans all ready
	output            lok,          // line Ld's records are there
	output      [3:0] n,            // its spans
	output      [7:0] mask,         // which spans' rows have landed

	// span records for the pixel side (mst_spr_layer)
	output            sw_en,
	output      [4:0] sw_addr,      // {line[1:0], span}
	output    [139:0] sw_data,

	// row cache writes (mst_spr_layer): {entry, word}
	output            wr_en,
	output     [11:0] wr_addr,
	output     [63:0] wr_data,

	// port 1 (ram1, through mst_spr_arb) and port 2 (ram2)
	output     [28:0] p1_addr,
	output      [7:0] p1_burst,
	output            p1_rd,
	input             p1_busy,
	input             p1_free,
	input             p1_gnt,
	input             p1_dout_ready,
	input      [63:0] p1_dout,

	output     [28:0] p2_addr,
	output      [7:0] p2_burst,
	output            p2_rd,
	input             p2_busy,
	input             p2_free,
	input             p2_gnt,
	input             p2_dout_ready,
	input      [63:0] p2_dout
);

localparam [32:0] LAYER_MIN = 33'h021801000;
localparam [32:0] LAYER_END = 33'h040000000;
localparam        NE        = 32;   // cache entries
localparam        FDEPTH    = 256;  // words of each port's data FIFO

// Output registers with their power-up values in the body (the project
// allows power-up don't care, Quartus ignores "output reg x = 0").
reg        rd1_r = 0, rd2_r = 0;
reg [28:0] a1_r = 0, a2_r = 0;
reg  [7:0] b1_r = 0, b2_r = 0;
reg        sw_en_r = 0;
reg  [4:0] sw_addr_r = 0;
reg [139:0] sw_data_r = 0;
reg        wr_en_r = 0;
reg [11:0] wr_addr_r = 0;
reg [63:0] wr_data_r = 0;
reg        rdy_r = 1, lok_r = 0;
reg  [3:0] n_r = 0;
reg  [7:0] mask_r = 0;
reg        pbusy_r = 0, rej_r = 0;

assign p1_rd = rd1_r;  assign p1_addr = a1_r;  assign p1_burst = b1_r;
assign p2_rd = rd2_r;  assign p2_addr = a2_r;  assign p2_burst = b2_r;
assign sw_en = sw_en_r;  assign sw_addr = sw_addr_r;  assign sw_data = sw_data_r;
assign wr_en = wr_en_r;  assign wr_addr = wr_addr_r;  assign wr_data = wr_data_r;
assign rdy = rdy_r;  assign lok = lok_r;  assign n = n_r;  assign mask = mask_r;
assign parse_busy = pbusy_r;  assign rej = rej_r;

function in_rng;
	input [11:0] y;
	input [11:0] y0;
	input [12:0] y1;
	begin
		in_rng = ({1'b0, y} >= {1'b0, y0}) && ({1'b0, y} < y1);
	end
endfunction

function [11:0] clamp0;
	input [31:0] acc;
	input [11:0] h;
	begin
		if(acc[31])                             clamp0 = 12'd0;
		else if(acc[31:16] >= {4'd0, h - 1'd1}) clamp0 = h - 1'd1;
		else                                    clamp0 = acc[27:16];
	end
endfunction

function [11:0] clamp1;
	input [31:0] acc;
	input [11:0] h;
	begin
		if(acc[31])                             clamp1 = 12'd0;
		else if(acc[31:16] >= {4'd0, h - 1'd1}) clamp1 = h - 1'd1;
		else                                    clamp1 = acc[27:16] + 1'd1;
	end
endfunction

// bytes per pixel as a shift: 2 (32-bit formats 0 - 2), 1 (16-bit 3 - 5),
// 0 (8-bit palettized 6, 7)
function [1:0] bshift;
	input [2:0] f;
	begin
		bshift = (f <= 3'd2) ? 2'd2 : (f <= 3'd5) ? 2'd1 : 2'd0;
	end
endfunction

////////////////////////////  the list  ////////////////////////////

reg   [8:0] lr_a = 0;
wire [63:0] lq;
mst_ram #(.AW(9), .DW(64)) list_ram
(
	.wclk(clk), .rclk(clk),
	.we(lw_en), .waddr(lw_addr), .wdata(lw_data),
	.raddr(lr_a), .q(lq)
);

reg [63:0] ok = 0;      // sprite i is drawn

// one multiplier for the parse and the lines: a 12-bit by a 32-bit
// operand, the product two clocks after the operands are set
reg  [11:0] mul_a = 0;
reg  [31:0] mul_b = 0;
reg  [43:0] mul_p = 0;
always @(posedge clk) mul_p <= mul_a * mul_b;

////////////////////////////  the cache's state  ////////////////////////////

reg [17:0] sl_tag[0:NE-1];   // {sprite, row}
reg [11:0] sl_u[0:NE-1];     // the last output line that needs the entry
reg  [2:0] sl_m[0:NE-1];     // pixel offset of the row's start in its first word
reg [NE-1:0] sl_tv = 0;      // tag valid (allocated this frame)
reg [NE-1:0] sl_v = 0;       // every burst of the row issued
reg  [3:0] sl_cnt[0:NE-1];   // bursts (or parts of merged bursts) not yet in the cache

initial begin : cnt_init
	integer i;
	for(i = 0; i < NE; i = i + 1) sl_cnt[i] = 0;
end

// free entries and the first of them (registered twice: the scan waits at
// least three clocks between a change and its next use)
reg [NE-1:0] fr_v = 0;
reg          fr_any = 0;
reg    [4:0] fr_idx = 0;
always @(posedge clk) begin : free
	integer i;
	reg       any;
	reg [4:0] idx;
	for(i = 0; i < NE; i = i + 1)
		fr_v[i] <= !sl_tv[i] || (sl_u[i] < Ld && sl_v[i] && sl_cnt[i] == 4'd0);
	any = 0;
	idx = 0;
	for(i = NE - 1; i >= 0; i = i - 1)
		if(fr_v[i]) begin
			any = 1;
			idx = i[4:0];
		end
	fr_any <= any;
	fr_idx <= idx;
end

// rows whose data is in the cache
reg [NE-1:0] rdyv = 0;
always @(posedge clk) begin : ready
	integer i;
	for(i = 0; i < NE; i = i + 1) rdyv[i] <= sl_v[i] && sl_cnt[i] == 4'd0;
end

// lookup of a row: tag lt, match vector, then the entry
reg  [17:0] lt = 0;
reg [NE-1:0] lm = 0;
reg          lhit = 0;
reg    [4:0] lidx = 0;
always @(posedge clk) begin : lookup
	integer i;
	reg       any;
	reg [4:0] idx;
	for(i = 0; i < NE; i = i + 1) lm[i] <= sl_tv[i] && sl_tag[i] == lt;
	any = 0;
	idx = 0;
	for(i = NE - 1; i >= 0; i = i - 1)
		if(lm[i]) begin
			any = 1;
			idx = i[4:0];
		end
	lhit <= any;
	lidx <= idx;
end

////////////////////////////  the line records  ////////////////////////////

reg [11:0] rec_line[0:3];
reg  [3:0] rec_v = 0;
reg  [3:0] rec_n[0:3];
reg  [9:0] rec_e[0:31];      // {line[1:0], span}: {bottom entry, top entry}

////////////////////////////  the job queue  ////////////////////////////

(* ramstyle = "logic" *) reg  [4:0] jq_e[0:15];
(* ramstyle = "logic" *) reg [28:0] jq_a[0:15];
(* ramstyle = "logic" *) reg  [7:0] jq_l[0:15];       // words, 1 - 128
reg  [3:0] jq_w = 0, jq_r = 0;
reg  [4:0] jq_n = 0;
wire       jq_full = jq_n >= 5'd15;


////////////////////////////  scan: line P  ////////////////////////////

localparam SC_STOP = 5'd0,  SC_WAIT = 5'd1,  SC_SPR  = 5'd2,  SC_SPR1 = 5'd3,
           SC_TEST = 5'd4,  SC_TST2 = 5'd5,  SC_RA   = 5'd6,  SC_RB   = 5'd7,
           SC_RC   = 5'd8,  SC_RD   = 5'd9,  SC_RE   = 5'd10, SC_RF   = 5'd11,
           SC_ROWS = 5'd12, SC_LK   = 5'd13, SC_LK1  = 5'd14, SC_LK2  = 5'd15,
           SC_LK3  = 5'd16, SC_AD1  = 5'd17, SC_AD2  = 5'd18, SC_AD3  = 5'd19,
           SC_REC  = 5'd20, SC_EOL  = 5'd21;

reg  [4:0] sc = SC_STOP;
reg [11:0] P = 0;
reg        settle = 0;
reg        f_behind = 0, f_more = 0, f_room = 0;
always @(posedge clk) begin
	f_behind <= P < Ld && Ld <= H;
	f_more   <= P < H;
	f_room   <= {1'b0, P} < {1'b0, Ld} + 13'd4;
end

reg  [6:0] s = 0;            // sprite
reg  [3:0] k = 0;            // spans of line P so far
reg [63:0] w0, w1, w2, w3, w4;
reg        act = 0;
reg [31:0] ay;
reg [11:0] r_top, r_bot;
reg  [7:0] r_fy;
reg        j = 0;            // 0 top row, 1 bottom row
reg  [4:0] e_t, e_b;
reg  [2:0] o_t, o_b;
reg [31:0] ra;
reg  [4:0] ae;               // the entry being filled
reg  [1:0] bsh;
reg [13:0] rbytes;

// parse
reg  [3:0] ps_st = 0;
reg  [6:0] ps = 0;
reg [32:0] ps_sum = 0;
reg        ps_okw = 0, ps_okp = 0;

wire [11:0] w2_dx = w2[11:0],  w2_dy = w2[27:16], w2_dw = w2[43:32], w2_dh = w2[59:48];
wire  [2:0] w0_fmt = w0[6:4];
wire        w0_bil = w0[9];
wire [11:0] w1_w = w1[43:32], w1_h = w1[59:48];
wire [15:0] w1_stride = w1[15:0];

////////////////////////////  issue  ////////////////////////////

localparam IS_LOAD = 3'd0, IS_SET = 3'd1, IS_DEC = 3'd2, IS_ACC = 3'd3, IS_UPD = 3'd4;

reg  [2:0] is = IS_LOAD;
reg        hc = 0;                 // a current job
reg  [4:0] ce = 0;
reg [28:0] ca = 0;
reg  [7:0] cl = 0;                 // words left
reg  [6:0] cw = 0;                 // its next word in the entry
reg        mg = 0;                 // the next job continues it: merge
reg  [7:0] nb = 0;                 // the next job's words in the merged burst
reg  [7:0] nbu = 0;                // the burst
reg        pport = 0;              // the port presented on: 0 ram1, 1 ram2
reg        wt = 0;                 // a clock after presenting: granted?
reg        mgl = 0;                // mg and nb of the burst presented
reg  [7:0] nbl = 0;

// per port: bursts in flight {eA, wA, nA, eB, nB} (registers: their head
// is read in the clock a beat lands), and the data FIFO
(* ramstyle = "logic" *) reg [4:0] f1_ea[0:7];
(* ramstyle = "logic" *) reg [4:0] f2_ea[0:7];
(* ramstyle = "logic" *) reg [4:0] f1_eb[0:7];
(* ramstyle = "logic" *) reg [4:0] f2_eb[0:7];
(* ramstyle = "logic" *) reg [6:0] f1_wa[0:7];
(* ramstyle = "logic" *) reg [6:0] f2_wa[0:7];
(* ramstyle = "logic" *) reg [7:0] f1_na[0:7];
(* ramstyle = "logic" *) reg [7:0] f2_na[0:7];
(* ramstyle = "logic" *) reg [7:0] f1_nt[0:7];   // the burst's beats (na + nb)
(* ramstyle = "logic" *) reg [7:0] f2_nt[0:7];
reg  [2:0] f1_w = 0, f1_r = 0, f2_w = 0, f2_r = 0;
// each FIFO's head record, registered (the landing reads it, not the
// FIFO's 8:1 multiplexers: those paths failed clk_mem beside the
// rasterizer)
reg  [4:0] h1_ea = 0, h2_ea = 0, h1_eb = 0, h2_eb = 0;
reg  [6:0] h1_wa = 0, h2_wa = 0;
reg  [7:0] h1_na = 0, h2_na = 0, h1_nt = 0, h2_nt = 0;
reg  [3:0] f1_n = 0, f2_n = 0;
reg  [7:0] c1 = 0, c2 = 0;         // beats of the head burst already landed
reg  [8:0] cred1 = 0, cred2 = 0;   // beats accepted, not yet drained

wire ok1 = p1_free && f1_n < INFLIGHT[3:0] && cred1 <= FDEPTH - 64;
wire ok2 = p2_free && f2_n < INFLIGHT[3:0] && cred2 <= FDEPTH - 64;

////////////////////////////  landing and draining  ////////////////////////////

// one data FIFO per port: {data, entry, word, done, done entry}
localparam DW = 64 + 12 + 1 + 5;
reg            dw1 = 0, dw2 = 0;
reg   [DW-1:0] dd1, dd2;
reg      [7:0] wp1 = 0, wp2 = 0, rp1 = 0, rp2 = 0;
reg      [8:0] dn1 = 0, dn2 = 0;
reg      [7:0] ra1 = 0, ra2 = 0;
wire  [DW-1:0] dq1, dq2;
mst_ram #(.AW(8), .DW(DW)) dfifo1(.wclk(clk), .rclk(clk), .we(dw1), .waddr(wp1), .wdata(dd1), .raddr(ra1), .q(dq1));
mst_ram #(.AW(8), .DW(DW)) dfifo2(.wclk(clk), .rclk(clk), .we(dw2), .waddr(wp2), .wdata(dd2), .raddr(ra2), .q(dq2));

reg  [1:0] dv1 = 0, dv2 = 0;       // a pop of port 1 / 2, one and two clocks ago

// each port's read data, registered as it comes from the port
reg        r1v = 0, r2v = 0;
reg [63:0] r1d = 0, r2d = 0;
always @(posedge clk) begin
	r1v <= p1_dout_ready;
	r2v <= p2_dout_ready;
	r1d <= p1_dout;
	r2d <= p2_dout;
end
reg        rr = 0;

// arrival: the beat's destination from its burst's record
function [DW-1:0] land;
	input [63:0] d;
	input  [4:0] ea;
	input  [6:0] wa;
	input  [7:0] na;
	input  [4:0] eb;
	input  [7:0] nt;
	input  [7:0] c;
	reg          ina;
	begin
		ina  = c < na;
		land = {d,
		        ina ? {ea, wa + c[6:0]} : {eb, c[6:0] - na[6:0]},
		        ina ? (c + 1'd1 == na) : (c + 1'd1 == nt),
		        ina ? ea : eb};
	end
endfunction

wire last1 = (c1 + 1'd1 == h1_nt);
wire last2 = (c2 + 1'd1 == h2_nt);

assign idle = (sc == SC_STOP) && !rd1_r && !rd2_r && is != IS_UPD && !f1_n && !f2_n && !r1v && !r2v &&
              !dn1 && !dn2 && !dv1 && !dv2 && !dw1 && !dw2;

////////////////////////////  control  ////////////////////////////

always @(posedge clk) begin : ctl
	integer i;
	reg       acc1, acc2;
	reg [4:0] inc_a, inc_b, dec_e;
	reg       inc_av, inc_bv, dec_v;
	// the scan's pushes and the issuer's pops
	reg        jq_push;
	reg  [4:0] jq_pe;
	reg [28:0] jq_pa;
	reg  [7:0] jq_pl;
	reg        jq_pop;
	// a FIFO record written this clock, and the read pointers after it
	reg        fw1, fw2;
	reg  [2:0] f1_rn, f2_rn;

	fw1    = 0;
	fw2    = 0;
	acc1   = rd1_r && !p1_busy;
	acc2   = rd2_r && !p2_busy;
	inc_av = 0; inc_bv = 0; dec_v = 0;
	inc_a  = 0; inc_b = 0; dec_e = 0;

	sw_en_r <= 0;
	jq_push  = 0;
	jq_pop   = 0;
	jq_pe    = 0;
	jq_pa    = 0;
	jq_pl    = 0;

	//////// parse: ok[] from the list
	case(ps_st)
		4'd0: if(parse) begin
			pbusy_r <= 1;
			rej_r   <= 0;
			ok      <= 0;
			ps      <= 0;
			ps_st   <= 4'd1;
		end
		4'd1: if(ps == count) begin
			pbusy_r <= 0;
			ps_st   <= 4'd0;
		end
		else begin
			lr_a  <= {ps[5:0], 3'd0};
			ps_st <= 4'd2;
		end
		4'd2: begin lr_a <= {ps[5:0], 3'd1}; ps_st <= 4'd3; end
		4'd3: begin w0 <= lq; ps_st <= 4'd4; end
		4'd4: begin
			w1    <= lq;
			mul_a <= lq[59:48] - 1'd1;
			mul_b <= {16'd0, lq[15:0]};
			ps_st <= 4'd5;
		end
		4'd5: begin
			bsh    <= bshift(w0_fmt);
			ps_st  <= 4'd6;
		end
		4'd6: begin
			rbytes <= {2'b00, w1_w} << bsh;
			ps_okp <= (w0_fmt < 3'd6) || ({1'b0, w0[11:10]} < npal);
			ps_sum <= {1'b0, w0[63:32]} + {5'd0, mul_p[27:0]};
			ps_st  <= 4'd7;
		end
		4'd7: begin
			ps_okw <= {1'b0, rbytes} + ((w1_stride[2:0] != 3'd0) ? 15'd7 : {12'd0, w0[34:32]}) <= 15'd1024;
			ps_sum <= ps_sum + {19'd0, rbytes};
			ps_st  <= 4'd8;
		end
		default: begin
			if(w0[0]) begin
				if(ps_okw && ps_okp && w1_w != 12'd0 && w1_h != 12'd0 &&
				   {1'b0, w0[63:32]} >= LAYER_MIN && ps_sum <= LAYER_END)
					ok[ps[5:0]] <= 1;
				else rej_r <= 1;
			end
			ps    <= ps + 1'd1;
			ps_st <= 4'd1;
		end
	endcase

	//////// scan: line P's spans, rows and records
	case(sc)
		SC_STOP: ;

		SC_WAIT:
			if(abort) sc <= SC_STOP;
			else if(settle) settle <= 0;
			else if(f_behind) begin
				// behind the display: its lines are shown (or missed) already
				P      <= Ld;
				settle <= 1;
			end
			else if(f_more && f_room) begin
				s  <= 0;
				k  <= 0;
				sc <= SC_SPR;
			end

		SC_SPR:
			if(abort) sc <= SC_STOP;
			else if(s == count) sc <= SC_EOL;
			else if(!ok[s[5:0]]) s <= s + 1'd1;
			else begin
				lr_a <= {s[5:0], 3'd2};
				sc   <= SC_SPR1;
			end

		SC_SPR1: sc <= SC_TEST;

		SC_TEST: begin
			w2 <= lq;
			sc <= SC_TST2;
		end

		SC_TST2:
			if(!in_rng(P, w2_dy, {1'b0, w2_dy} + {1'b0, w2_dh})) begin
				s  <= s + 1'd1;
				sc <= SC_SPR;
			end
			else if(k == 4'd8) sc <= SC_EOL;      // the line's ninth sprite: left out, and the rest
			else begin
				lr_a <= {s[5:0], 3'd0};
				sc   <= SC_RA;
			end

		SC_RA: begin lr_a <= {s[5:0], 3'd1}; sc <= SC_RB; end
		SC_RB: begin w0 <= lq; lr_a <= {s[5:0], 3'd3}; sc <= SC_RC; end
		SC_RC: begin w1 <= lq; lr_a <= {s[5:0], 3'd4}; sc <= SC_RD; end
		SC_RD: begin
			w3    <= lq;
			mul_a <= P - w2_dy;
			mul_b <= lq[63:32];             // step_y
			sc    <= SC_RE;
		end
		SC_RE: begin
			w4     <= lq;
			bsh    <= bshift(w0_fmt);
			sc     <= SC_RF;
		end
		SC_RF: begin
			ay     <= w4[63:32] + mul_p[31:0];
			rbytes <= {2'b00, w1_w} << bsh;
			sc     <= SC_ROWS;
		end
		SC_ROWS: begin
			r_top <= clamp0(ay, w1_h);
			r_bot <= w0_bil ? clamp1(ay, w1_h) : clamp0(ay, w1_h);
			r_fy  <= w0_bil ? ay[15:8] : 8'd0;
			j     <= 0;
			sc    <= SC_LK;
		end

		// a row: in the cache, or a free entry and a job
		SC_LK: begin
			lt <= {s[5:0], j ? r_bot : r_top};
			sc <= SC_LK1;
		end
		SC_LK1: sc <= SC_LK2;   // match vector
		SC_LK2: sc <= SC_LK3;   // hit, entry
		SC_LK3:
			if(abort) sc <= SC_STOP;
			else if(lhit) begin
				sl_u[lidx] <= P;
				if(j) begin e_b <= lidx; o_b <= sl_m[lidx]; end
				else  begin e_t <= lidx; o_t <= sl_m[lidx]; end
				sc <= SC_AD3;
				ae <= lidx;
			end
			else if(fr_any && !jq_full) begin
				ae          <= fr_idx;
				sl_tv[fr_idx] <= 1;
				sl_v[fr_idx]  <= 0;
				sl_tag[fr_idx] <= lt;
				sl_u[fr_idx]  <= P;
				if(j) e_b <= fr_idx; else e_t <= fr_idx;
				mul_a <= lt[11:0];
				mul_b <= {16'd0, w1_stride};
				sc    <= SC_AD1;
			end
			// else: no free entry until the display moves on

		SC_AD1: sc <= SC_AD2;
		SC_AD2: begin
			ra  <= w0[63:32] + mul_p[31:0];
			act <= 1;    // a new row: its job is pushed in SC_AD3
			sc  <= SC_AD3;
		end
		SC_AD3: begin
			if(act) begin
				// the row's words and its first pixel's offset in its first word
				jq_push = 1;
				jq_pe   = ae;
				jq_pa   = ra[31:3];
				jq_pl   = ({5'd0, ra[2:0]} + rbytes[10:0] + 11'd7) >> 3;
				sl_m[ae] <= (bsh == 2'd2) ? {2'b00, ra[2]} : (bsh == 2'd1) ? {1'b0, ra[2:1]} : ra[2:0];
				if(j) o_b <= (bsh == 2'd2) ? {2'b00, ra[2]} : (bsh == 2'd1) ? {1'b0, ra[2:1]} : ra[2:0];
				else  o_t <= (bsh == 2'd2) ? {2'b00, ra[2]} : (bsh == 2'd1) ? {1'b0, ra[2:1]} : ra[2:0];
			end
			act <= 0;
			if(!j && w0_bil) begin
				j  <= 1;
				sc <= SC_LK;
			end
			else sc <= SC_REC;
		end

		SC_REC: begin
			// nearest: the bottom row is the top one
			sw_en_r   <= 1;
			sw_addr_r <= {P[1:0], k[2:0]};
			sw_data_r <= {w0_bil ? r_fy : 8'd0,
			              w0_bil ? o_b : o_t, o_t,
			              w0_bil ? e_b : e_t, e_t,
			              w0[23:16], w0[11:10], w0_bil, w0[8], w0_fmt,
			              w1_w - 1'd1, w3[31:0], w4[31:0],
			              {1'b0, w2_dx} + {1'b0, w2_dw}, w2_dx};
			rec_e[{P[1:0], k[2:0]}] <= {w0_bil ? e_b : e_t, e_t};
			k  <= k + 1'd1;
			s  <= s + 1'd1;
			sc <= SC_SPR;
		end

		SC_EOL: begin
			rec_line[P[1:0]] <= P;
			rec_n[P[1:0]]    <= k;
			rec_v[P[1:0]]    <= 1;
			P      <= P + 1'd1;
			settle <= 1;
			sc     <= abort ? SC_STOP : SC_WAIT;
		end

		default: sc <= SC_STOP;
	endcase

	//////// issue: the queue's jobs in bursts, merged when they follow on
	// the candidates of the next burst, registered (cur and the queue's
	// head change only on a load or an accepted burst, IS_SET waits)
	mg  <= hc && cl < 8'd64 && jq_n != 5'd0 && jq_a[jq_r] == ca + {21'd0, cl};
	nb  <= (jq_l[jq_r] > 8'd64 - cl) ? 8'd64 - cl : jq_l[jq_r];
	case(is)
		IS_LOAD:
			if(jq_n != 5'd0 && !abort) begin
				jq_pop = 1;
				hc <= 1;
				ce <= jq_e[jq_r];
				ca <= jq_a[jq_r];
				cl <= jq_l[jq_r];
				cw <= 0;
				is <= IS_SET;
			end
		IS_SET: is <= IS_DEC;
		IS_DEC:
			if(!abort && (ok1 || ok2)) begin
				nbu   <= mg ? cl + nb : (cl > 8'd64) ? 8'd64 : cl;
				mgl   <= mg;
				nbl   <= nb;
				wt    <= 0;
				pport <= ok2;
				if(ok2) begin
					rd2_r <= 1;
					a2_r  <= ca;
					b2_r  <= mg ? cl + nb : (cl > 8'd64) ? 8'd64 : cl;
				end
				else begin
					rd1_r <= 1;
					a1_r  <= ca;
					b1_r  <= mg ? cl + nb : (cl > 8'd64) ? 8'd64 : cl;
				end
				is <= IS_ACC;
			end
		IS_ACC:
			if(acc1 || acc2) begin
				// accepted: the request ends now, the books a clock later
				rd1_r <= 0;
				rd2_r <= 0;
				is    <= IS_UPD;
			end
			// not granted a clock after it was presented (the port's
			// primary master went first): withdrawn, the ports picked again
			else if(!wt) wt <= 1;
			else if(!(pport ? p2_gnt : p1_gnt)) begin
				rd1_r <= 0;
				rd2_r <= 0;
				is    <= IS_DEC;
			end

		default: // IS_UPD: the burst accepted last clock
			begin
				inc_av = 1;
				inc_a  = ce;
				if(pport) begin
					f2_ea[f2_w] <= ce; f2_wa[f2_w] <= cw; f2_na[f2_w] <= mgl ? cl : nbu;
					f2_eb[f2_w] <= jq_e[jq_r]; f2_nt[f2_w] <= nbu;
					f2_w <= f2_w + 1'd1;
					fw2 = 1;
				end
				else begin
					f1_ea[f1_w] <= ce; f1_wa[f1_w] <= cw; f1_na[f1_w] <= mgl ? cl : nbu;
					f1_eb[f1_w] <= jq_e[jq_r]; f1_nt[f1_w] <= nbu;
					f1_w <= f1_w + 1'd1;
					fw1 = 1;
				end
				if(mgl) begin
					// the current row is wholly issued; the next one goes on
					sl_v[ce] <= 1;
					inc_bv = 1;
					inc_b  = jq_e[jq_r];
					jq_pop = 1;
					ce <= jq_e[jq_r];
					ca <= jq_a[jq_r] + {21'd0, nbl};
					cl <= jq_l[jq_r] - nbl;
					cw <= nbl[6:0];
					if(jq_l[jq_r] == nbl) begin
						sl_v[jq_e[jq_r]] <= 1;
						hc <= 0;
						is <= IS_LOAD;
					end
					else is <= IS_SET;
				end
				else begin
					ca <= ca + {21'd0, nbu};
					cl <= cl - nbu;
					cw <= cw + nbu[6:0];
					if(cl == nbu) begin
						sl_v[ce] <= 1;
						hc <= 0;
						is <= IS_LOAD;
					end
					else is <= IS_SET;
				end
			end
	endcase

	//////// landing: each port's beats into its FIFO, with their destination
	dw1 <= 0;
	dw2 <= 0;
	if(r1v) begin
		dw1 <= 1;
		dd1 <= land(r1d, h1_ea, h1_wa, h1_na, h1_eb, h1_nt, c1);
		if(last1) begin c1 <= 0; f1_r <= f1_r + 1'd1; end
		else c1 <= c1 + 1'd1;
	end
	if(r2v) begin
		dw2 <= 1;
		dd2 <= land(r2d, h2_ea, h2_wa, h2_na, h2_eb, h2_nt, c2);
		if(last2) begin c2 <= 0; f2_r <= f2_r + 1'd1; end
		else c2 <= c2 + 1'd1;
	end
	if(dw1) wp1 <= wp1 + 1'd1;
	if(dw2) wp2 <= wp2 + 1'd1;

	//////// draining: a word a clock into the cache, the ports in turn
	dv1 <= {dv1[0], 1'b0};
	dv2 <= {dv2[0], 1'b0};
	if(dn1 != 9'd0 && (dn2 == 9'd0 || rr)) begin
		ra1    <= rp1;
		rp1    <= rp1 + 1'd1;
		dv1[0] <= 1;
		rr     <= 0;
	end
	else if(dn2 != 9'd0) begin
		ra2    <= rp2;
		rp2    <= rp2 + 1'd1;
		dv2[0] <= 1;
		rr     <= 1;
	end
	wr_en_r <= dv1[1] | dv2[1];
	if(dv1[1] | dv2[1]) begin
		{wr_data_r, wr_addr_r} <= dv1[1] ? dq1[DW-1:6] : dq2[DW-1:6];
		if(dv1[1] ? dq1[5] : dq2[5]) begin
			dec_v = 1;
			dec_e = dv1[1] ? dq1[4:0] : dq2[4:0];
		end
	end

	dn1 <= dn1 + (dw1 ? 9'd1 : 9'd0) - ((dn1 != 9'd0 && (dn2 == 9'd0 || rr)) ? 9'd1 : 9'd0);
	dn2 <= dn2 + (dw2 ? 9'd1 : 9'd0) - ((!(dn1 != 9'd0 && (dn2 == 9'd0 || rr)) && dn2 != 9'd0) ? 9'd1 : 9'd0);
	cred1 <= cred1 + ((is == IS_UPD && !pport) ? {1'b0, b1_r} : 9'd0) - ((dn1 != 9'd0 && (dn2 == 9'd0 || rr)) ? 9'd1 : 9'd0);
	cred2 <= cred2 + ((is == IS_UPD && pport) ? {1'b0, b2_r} : 9'd0) - ((!(dn1 != 9'd0 && (dn2 == 9'd0 || rr)) && dn2 != 9'd0) ? 9'd1 : 9'd0);
	// the heads after this clock's pops and writes: on a pop the record
	// after the head (its multiplexers on the pointer alone, the pop only
	// selects), else the head, unless a record is written at the read
	// pointer (taken as written)
	f1_rn = f1_r + 3'd1;
	f2_rn = f2_r + 3'd1;
	if(fw1 && ((r1v && last1) ? f1_rn : f1_r) == f1_w) begin
		h1_ea <= ce; h1_wa <= cw; h1_na <= mgl ? cl : nbu; h1_eb <= jq_e[jq_r]; h1_nt <= nbu;
	end
	else if(r1v && last1) begin
		h1_ea <= f1_ea[f1_rn]; h1_wa <= f1_wa[f1_rn]; h1_na <= f1_na[f1_rn]; h1_eb <= f1_eb[f1_rn]; h1_nt <= f1_nt[f1_rn];
	end
	if(fw2 && ((r2v && last2) ? f2_rn : f2_r) == f2_w) begin
		h2_ea <= ce; h2_wa <= cw; h2_na <= mgl ? cl : nbu; h2_eb <= jq_e[jq_r]; h2_nt <= nbu;
	end
	else if(r2v && last2) begin
		h2_ea <= f2_ea[f2_rn]; h2_wa <= f2_wa[f2_rn]; h2_na <= f2_na[f2_rn]; h2_eb <= f2_eb[f2_rn]; h2_nt <= f2_nt[f2_rn];
	end

	f1_n  <= f1_n + ((is == IS_ACC && acc1) ? 4'd1 : 4'd0) - ((r1v && last1) ? 4'd1 : 4'd0);
	f2_n  <= f2_n + ((is == IS_ACC && acc2) ? 4'd1 : 4'd0) - ((r2v && last2) ? 4'd1 : 4'd0);

	for(i = 0; i < NE; i = i + 1)
		sl_cnt[i] <= sl_cnt[i] + ((inc_av && inc_a == i) ? 4'd1 : 4'd0) + ((inc_bv && inc_b == i) ? 4'd1 : 4'd0)
		                       - ((dec_v && dec_e == i) ? 4'd1 : 4'd0);

	//////// the job queue
	if(jq_push) begin
		jq_e[jq_w] <= jq_pe;
		jq_a[jq_w] <= jq_pa;
		jq_l[jq_w] <= jq_pl;
		jq_w <= jq_w + 1'd1;
	end
	if(jq_pop) jq_r <= jq_r + 1'd1;
	jq_n <= jq_n + (jq_push ? 5'd1 : 5'd0) - (jq_pop ? 5'd1 : 5'd0);

	//////// a new frame (the compositor waited for idle)
	if(start) begin
		P      <= 0;
		settle <= 1;
		sc     <= (count != 7'd0) ? SC_WAIT : SC_STOP;
		sl_tv  <= 0;
		sl_v   <= 0;
		rec_v  <= 0;
		jq_w   <= 0;
		jq_r   <= 0;
		jq_n   <= 0;
		hc     <= 0;
		is     <= IS_LOAD;
	end
end

////////////////////////////  display side: line Ld  ////////////////////////////

reg        d_lok = 0;
reg  [3:0] d_n = 0;
reg  [9:0] d_e[0:7];
reg        d2_lok = 0;
reg  [3:0] d2_n = 0;
reg  [7:0] d2_m = 0;
always @(posedge clk) begin : disp
	integer i;
	reg [7:0] all;
	// 1: the records of line Ld
	d_lok <= rec_v[Ld[1:0]] && rec_line[Ld[1:0]] == Ld;
	d_n   <= rec_n[Ld[1:0]];
	for(i = 0; i < 8; i = i + 1) d_e[i] <= rec_e[{Ld[1:0], i[2:0]}];
	// 2: which spans' rows have landed
	d2_lok <= d_lok;
	d2_n   <= d_n;
	for(i = 0; i < 8; i = i + 1) d2_m[i] <= (i < d_n) && rdyv[d_e[i][4:0]] && rdyv[d_e[i][9:5]];
	// 3: the line's state
	lok_r  <= d2_lok;
	n_r    <= d2_lok ? d2_n : 4'd0;
	mask_r <= d2_m;
	for(i = 0; i < 8; i = i + 1) all[i] = d2_m[i] || (i >= d2_n);
	rdy_r  <= (count == 7'd0) || (d2_lok && &all);
end

endmodule
