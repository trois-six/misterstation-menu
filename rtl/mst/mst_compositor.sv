// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: layer compositor at the HDMI output.
//
// Sits between the scaler (ascal) and the OSD, in the HDMI pixel clock
// domain: it takes ascal's output pixels and timing and composes, bottom
// to top:
//
//   base       ascal's picture (the menu's noise, when Main's framebuffer
//              is off), or a solid colour
//   background RGB layer, nearest-neighbour or (ABI 1.5) bilinear scaling
//              (layer 1), read through the core's second DDR port
//   layer 2    (ABI 1.7) the background's twin, right over it (its
//              descriptor at DESC_ADDR + 0x200), read through the second
//              port behind the background
//   video      planar YUV 4:2:0, bilinear scaling, RGB matrix
//   sprites    (ABI 1.6) up to 64 sprites a frame, 8 a line, each scaled
//              (nearest or bilinear) with its opacity, from a row cache
//              (mst_spr_fetch, mst_spr_layer), right under the UI
//   UI         RGB layer, nearest-neighbour scaling (layer 0), by default
//              Main's Linux framebuffer, per-pixel alpha
//
// (video and UI swap places with the VIDEO_ABOVE_UI flag: background,
// layer 2, sprites, UI, video), each with an opacity, in HDMI pixels. The layers
// are described by a 256-byte descriptor table in DDR at DESC_ADDR, read
// once per frame after the vertical sync (sequence lock), with the sprite
// block it points to; the core writes a 40-byte status block at
// DESC_ADDR + 0x100. See docs/compositor-abi.md.
//
// Without a valid, enabled descriptor (or while Main does not show the
// Linux framebuffer) the output is the official menu's: Main's
// framebuffer, opaque, in Main's window, or ascal's picture of the core's
// noise when Main's framebuffer is off.
//
// Two clocks: clk (memory side: descriptor, status, line fetching, a
// 64-bit Avalon master on the core's port for the table, the status, the
// UI and the video, a read master on the second port for the background,
// mst_bg_fetch, and the sprite fetcher on both, mst_spr_fetch, each port's
// masters behind mst_spr_arb) and clk_px (HDMI pixel side: layers and
// blending). Line slots are dual-clock RAMs; the pixel side reports the
// end of each line and the vertical sync with toggles, the memory side
// sends each line's state (slots, offsets, fractions, readiness) as a
// bundle with a toggle; the configuration changes only in the vertical
// blank.
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_compositor #(
	parameter [31:0] DESC_ADDR = 32'h21800000,
	parameter        INFLIGHT  = 3          // bursts in flight, at most 7
)
(
	input             clk,      // memory side
	input             clk_px,   // HDMI pixel clock

	// Main's Linux framebuffer registers (other clock domain, quasi-static)
	input             lfb_en,
	input       [5:0] lfb_fmt,
	input      [31:0] lfb_base,
	input      [11:0] lfb_w,
	input      [11:0] lfb_h,
	input      [13:0] lfb_stride,
	input      [11:0] lfb_hmin,
	input      [11:0] lfb_hmax,
	input      [11:0] lfb_vmin,
	input      [11:0] lfb_vmax,
	input             fb_shown,    // Main shows the Linux console (status[5]), other domain

	// the memory clears (clk): bit 0 the DDR3's, bit 1 the SDRAM's done;
	// the DDR3 clear's length in clocks
	input       [1:0] clr_done,
	input      [31:0] clr_cycles,


	// DDR (64-bit Avalon master, in words of 8 bytes)
	output     [28:0] ddr_addr,
	output      [7:0] ddr_burst,
	output            ddr_rd,
	output            ddr_we,
	output     [63:0] ddr_din,
	output      [7:0] ddr_be,
	input             ddr_busy,
	input      [63:0] ddr_dout,
	input             ddr_dout_ready,

	// the second DDR port (64-bit Avalon read master, ABI 1.5): the
	// background layer (and the sprites, 1.6), through mst_ram2_arb
	// (shared with ALSA)
	output     [28:0] ddr2_addr,
	output      [7:0] ddr2_burst,
	output            ddr2_rd,
	input             ddr2_busy,
	input      [63:0] ddr2_dout,
	input             ddr2_dout_ready,

	// ascal's output (clk_px)
	input      [23:0] i_rgb,
	input             i_de,
	input             i_hs,
	input             i_vs,
	input             i_brd,

	// composed output (clk_px), PIPE clocks later
	output reg [23:0] o_rgb = 0,
	output reg        o_de = 0,
	output reg        o_hs = 0,
	output reg        o_vs = 0,
	output reg        o_brd = 0
);

localparam [31:0] MAGIC      = 32'h4354534D; // "MSTC"
localparam [31:0] ST_MAGIC   = 32'h5354534D; // "MSTS"
localparam [15:0] VER_MAJOR  = 16'd1;
localparam [31:0] VERSION    = 32'h00010007;   // 1.2: layers outside the regions rejected; 1.3: clear status; 1.4: the cores' DDR3 for layers; 1.5: bilinear background on a second port; 1.6: sprite layer; 1.7: layer 2
localparam [32:0] LAYER_MIN  = 33'h021801000;  // layers lie in 0x21801000 - 0x3FFFFFFF (1.4; 0x23FFFFFF before)
localparam [32:0] LAYER_END  = 33'h040000000;
localparam [28:0] DESC_W     = DESC_ADDR[31:3];
localparam [28:0] STAT_W     = DESC_W + 29'd32;   // DESC_ADDR + 0x100
localparam [28:0] L2_W       = DESC_W + 29'd64;   // DESC_ADDR + 0x200: layer 2's descriptor (1.7)
localparam        BURST      = 64;
localparam        PIPE       = 41;                // stage of the video output

reg               desc_mode = 0;                  // the table's configuration is in use

// the main master (table, status, palette, UI and video lines), through
// mst_spr_arb to the port
reg  [28:0] m_addr = 0;
reg   [7:0] m_burst = 0;
reg         m_rd = 0;
reg         m_we = 0;
reg  [63:0] m_din = 0;
wire        m_busy, m_dout_ready, m_pace_ok;

////////////////////////////  pixel side: timing  ////////////////////////////

// stage 0: ascal's output registered; hc is the index of the stage-0 pixel
// in its line, hc_n the index of the next one (0 when it starts a line)
reg [23:0] rgb0 = 0;
reg        de0 = 0, hs0 = 0, vs0 = 0, brd0 = 0;
reg [11:0] hc = 0;
wire [11:0] hc_n = i_de ? (de0 ? hc + 1'd1 : 12'd0) : 12'd0;

reg [11:0] yl = 0;                 // line index of the current / next line
reg [11:0] W_px = 0, H_px = 0;     // measured active size
reg        ld_t = 0, fr_t = 0;     // toggles: line done, vertical sync
reg [31:0] chk = '1, chk_frame = 0; // checksum of the composed frame (see the end)
reg        chk_t = 0, chk_ovs = 0;
reg  [3:0] ld_cnt = 0;

always @(posedge clk_px) begin
	rgb0 <= i_rgb;
	de0  <= i_de;
	hs0  <= i_hs;
	vs0  <= i_vs;
	brd0 <= i_brd;
	hc   <= hc_n;

	// end of a line: report it 8 clocks later (the last pixels have read
	// their line slots by then)
	if(de0 && !i_de) begin
		W_px   <= hc + 1'd1;
		yl     <= yl + 1'd1;
		ld_cnt <= 4'd8;
	end
	if(ld_cnt) begin
		ld_cnt <= ld_cnt - 1'd1;
		if(ld_cnt == 1) ld_t <= ~ld_t;
	end

	// vertical sync: frame boundary
	if(!vs0 && i_vs) begin
		H_px <= yl;
		yl   <= 0;
		fr_t <= ~fr_t;
	end
end

////////////////////////////  memory side: events  ////////////////////////////

// toggle synchronizers (the data they announce is stable by then)
(* altera_attribute = {"-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS"} *) reg [2:0] ld_s = 0;
(* altera_attribute = {"-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS"} *) reg [2:0] fr_s = 0;
(* altera_attribute = {"-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS"} *) reg [2:0] ck_s = 0;
reg [31:0] chk_m = 0;
reg       line_done = 0, frame_ev = 0;
reg [11:0] W_m = 0, H_m = 0;

always @(posedge clk) begin
	ld_s      <= {ld_s[1:0], ld_t};
	ck_s      <= {ck_s[1:0], chk_t};
	if(ck_s[2] ^ ck_s[1]) chk_m <= chk_frame;   // stable since the toggle
	fr_s      <= {fr_s[1:0], fr_t};
	line_done <= ld_s[2] ^ ld_s[1];
	frame_ev  <= fr_s[2] ^ fr_s[1];
	// quasi-static: they change at most once per frame, long before use
	if(fr_s[2] ^ fr_s[1]) begin
		W_m <= W_px;
		H_m <= H_px;
	end
end

reg [11:0] W_cfg = 0, H_cfg = 0;   // size of the frame being drawn

////////////////////////////  synchronizers  ////////////////////////////

localparam LFBW = 1 + 6 + 32 + 12 + 12 + 14 + 12*4;

(* altera_attribute = {"-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS"} *) reg [1:0] fbs_meta = 0;
reg [LFBW-1:0] lfb_meta, lfb_a, lfb_b;
reg [LFBW-1:0] lfb_s = 0;

always @(posedge clk) begin
	fbs_meta <= {fbs_meta[0], fb_shown};
	lfb_meta <= {lfb_en, lfb_fmt, lfb_base, lfb_w, lfb_h, lfb_stride, lfb_hmin, lfb_hmax, lfb_vmin, lfb_vmax};
end

wire        s_en     = lfb_s[124];
wire  [5:0] s_fmt    = lfb_s[123:118];
wire [31:0] s_base   = lfb_s[117:86];
wire [11:0] s_w      = lfb_s[85:74];
wire [11:0] s_h      = lfb_s[73:62];
wire [13:0] s_stride = lfb_s[61:48];
wire [11:0] s_hmin   = lfb_s[47:36];
wire [11:0] s_hmax   = lfb_s[35:24];
wire [11:0] s_vmin   = lfb_s[23:12];
wire [11:0] s_vmax   = lfb_s[11:0];

// LFB_FMT: [2:0] 110 = 32 bpp, 100 = 16 bpp ([3] 1555), 011 = 8 bpp
// (palette at LFB_BASE - 4096), [4] 1 = 0xRRGGBB order
wire        s_fmt32  = (s_fmt[2:0] == 3'b110);
wire        s_fmt16  = (s_fmt[2:0] == 3'b100);
wire        s_fmt8   = (s_fmt[2:0] == 3'b011);
wire        s_fmt_ok = s_en && (s_fmt32 || s_fmt16 || s_fmt8) && s_w && s_h;

////////////////////////////  configuration  ////////////////////////////

// global
reg        cf_noise  = 1;
reg [23:0] cf_bg     = 0;
reg        cf_vabove = 0;

// RGB layers: 0 = UI, 1 = background, 2 = layer 2 (1.7)
reg        cl_en[0:2];
reg  [2:0] cl_fmt[0:2];
reg        cl_swap[0:2];
reg        cl_follow[0:1];
reg        cl_pal = 0;     // the UI shows Main's 8 bpp framebuffer through its palette
reg        cl_bil = 0;     // the background is bilinear (1.5)
reg        cl_bil2 = 0;    // layer 2 is bilinear (1.7)
reg        cf_l2 = 0;      // the table's layer 2 is valid (header flag bit 2, 1.7)
reg  [7:0] cl_op[0:2];
reg [31:0] cl_base[0:2];
reg [15:0] cl_stride[0:2];
reg [11:0] cl_sw[0:2], cl_sh[0:2], cl_dx[0:2], cl_dy[0:2], cl_dw[0:2], cl_dh[0:2];
reg [31:0] cl_sx[0:2], cl_sy[0:2], cl_ox[0:2], cl_oy[0:2];

// sprites (1.6): the block's word address, the sprites and palettes
reg [28:0] cs_list = 0;
reg  [6:0] cs_cnt = 0;
reg  [2:0] cs_npal = 0;

// video layer
reg        cv_en = 0;
reg  [7:0] cv_op;
reg [31:0] cv_by, cv_bu, cv_bv;
reg [15:0] cv_sty, cv_stc;
reg [11:0] cv_sw, cv_sh, cv_dx, cv_dy, cv_dw, cv_dh;
reg [31:0] cv_sx, cv_sy, cv_ox, cv_oy, cv_csx, cv_csy, cv_cox, cv_coy;
reg [15:0] cv_c[0:8];
reg  [7:0] cv_yoff;

initial begin
	cl_en[0] = 0;
	cl_en[1] = 0;
	cl_en[2] = 0;
end

// derived (registered, static during a frame)
reg [12:0] cl_dxe[0:2], cl_dye[0:2];
reg [12:0] cv_dxe, cv_dye;
reg [11:0] cv_cw, cv_ch;
reg        cl_b32[0:2];

always @(posedge clk) begin : derive
	integer i;
	for(i = 0; i < 3; i = i + 1) begin
		cl_dxe[i] <= {1'b0, cl_dx[i]} + {1'b0, cl_dw[i]};
		cl_dye[i] <= {1'b0, cl_dy[i]} + {1'b0, cl_dh[i]};
		cl_b32[i] <= (cl_fmt[i] <= 3'd2);
	end
	cv_dxe <= {1'b0, cv_dx} + {1'b0, cv_dw};
	cv_dye <= {1'b0, cv_dy} + {1'b0, cv_dh};
	cv_cw  <= (cv_sw + 1'd1) >> 1;
	cv_ch  <= (cv_sh + 1'd1) >> 1;
end

////////////////////////////  helpers  ////////////////////////////

// nearest: clamp(acc >> 16, 0, n - 1)
function [11:0] nclamp;
	input [31:0] acc;
	input [11:0] n;
	begin
		if(acc[31])                     nclamp = 12'd0;
		else if(acc[31:16] >= {4'd0, n}) nclamp = n - 1'd1;
		else                            nclamp = acc[27:16];
	end
endfunction

// bilinear: first and second source line
function [11:0] bclamp0;
	input [31:0] acc;
	input [11:0] n;
	begin
		if(acc[31])                                bclamp0 = 12'd0;
		else if(acc[31:16] >= {4'd0, n - 1'd1})    bclamp0 = n - 1'd1;
		else                                       bclamp0 = acc[27:16];
	end
endfunction

function [11:0] bclamp1;
	input [31:0] acc;
	input [11:0] n;
	begin
		if(acc[31])                                bclamp1 = 12'd0;
		else if(acc[31:16] >= {4'd0, n - 1'd1})    bclamp1 = n - 1'd1;
		else                                       bclamp1 = acc[27:16] + 1'd1;
	end
endfunction

function in_rng;
	input [11:0] y;
	input [11:0] y0;
	input [12:0] y1;
	begin
		in_rng = ({1'b0, y} >= {1'b0, y0}) && ({1'b0, y} < y1);
	end
endfunction

////////////////////////////  descriptor memory  ////////////////////////////

reg         desc_we = 0;
reg   [5:0] desc_wa;
(* preserve *) reg [63:0] desc_wd;   // the table's read data, not merged with wr_data (the line memories' load)
reg   [5:0] desc_ra;
wire [63:0] desc_q;

mst_ram #(.AW(6), .DW(64)) desc_ram
(
	.wclk(clk), .rclk(clk),
	.we(desc_we), .waddr(desc_wa), .wdata(desc_wd),
	.raddr(desc_ra), .q(desc_q)
);

////////////////////////////  divider  ////////////////////////////

reg         div_start = 0;
reg  [27:0] div_num;
reg  [11:0] div_den;
wire        div_busy;
wire [27:0] div_q;

mst_div #(.NW(28), .DW(12)) div
(
	.clk(clk), .start(div_start), .num(div_num), .den(div_den),
	.busy(div_busy), .quot(div_q)
);

////////////////////////////  fetcher / control  ////////////////////////////

localparam K_LINE = 3'd0, K_DESC = 3'd1, K_SEQ = 3'd2, K_PAL = 3'd3, K_SLIST = 3'd4, K_SPAL = 3'd5;

// read FIFO: one entry per burst in flight
reg  [2:0] ff_kind[0:7];
reg  [2:0] ff_dest[0:7];    // 0 UI, 2 Y, 3 U, 4 V
reg  [1:0] ff_grp[0:7];     // slot group counting the burst
reg  [1:0] ff_slot[0:7];
reg  [9:0] ff_word[0:7];
reg  [6:0] ff_beats[0:7];
reg  [2:0] ff_w = 0, ff_r = 0;
reg  [3:0] ff_n = 0;

// Line slots: four per slot group (UI, luma, chroma with U and V together;
// the background's are mst_bg_fetch's, group 3 is unused). A slot holds one source line (its tag), fetched once even
// when several output lines use it (upscaling). Lines are looked up by
// their tag. A missing line goes into a free slot: one that no output line
// from the displayed line Ld onwards needs any more (sl_u, the last output
// line that needed the slot, is below Ld). The displayed line holds at most
// two slots of a group and the fetcher's lines ahead the others, so any
// vertical scale works: when the source moves by two lines or more per
// output line, the fetcher runs one output line ahead of the display
// instead of three.
localparam G_UI = 2'd0, G_Y = 2'd1, G_C = 2'd2;
reg [11:0] sl_tag[0:15];   // index {group, slot}: the source line held
reg [11:0] sl_u[0:15];     // the last output line that needs it
reg [15:0] sl_v = 0;       // tag valid: every burst of the line issued
reg [15:0] sl_a = 0;       // allocated since the frame started (sl_u valid)
reg  [3:0] sl_cnt[0:15];   // bursts in flight

initial begin : cnt_init
	integer i;
	for(i = 0; i < 16; i = i + 1) sl_cnt[i] = 0;
end

// {found, slot} of a source line in a group
function [2:0] find;
	input  [1:0] g;
	input [11:0] line;
	integer s;
	begin
		find = 0;
		for(s = 3; s >= 0; s = s - 1)
			if(sl_v[{g, s[1:0]}] && sl_tag[{g, s[1:0]}] == line) find = {1'b1, s[1:0]};
	end
endfunction

// per-slot offsets of the line start in its first word
reg  [2:0] m_ui[0:3];
reg  [2:0] m_y[0:3], m_u[0:3], m_v[0:3];

// fetch side: line P and its vertical DDAs
reg [11:0] P = 0;
reg [31:0] fa_ui, fa_vy, fa_vc;

// display side: line Ld and its vertical DDAs
reg [11:0] Ld = 12'hFFF;
reg [31:0] da_ui, da_vy, da_vc;

// display: source lines of line Ld (registered: the DDAs change at
// line_done, a few clocks before the line's state is published)
reg  [11:0] na, nb, nca, ncb, nu;
always @(posedge clk) begin
	nu   <= nclamp(da_ui, cl_sh[0]);
	na   <= bclamp0(da_vy, cv_sh);
	nb   <= bclamp1(da_vy, cv_sh);
	nca  <= bclamp0(da_vc, cv_ch);
	ncb  <= bclamp1(da_vc, cv_ch);
end

// line Ld inside each layer, and Ld below the frame's height, registered
// (Ld changes at line_done, at least four clocks before they are used)
reg dr_ui = 0, dr_v = 0, ld_lt_h = 0;
always @(posedge clk) begin
	dr_ui   <= in_rng(Ld, cl_dy[0], cl_dye[0]);
	dr_v    <= in_rng(Ld, cv_dy,    cv_dye);
	ld_lt_h <= Ld < H_cfg;
end

// the slots of line Ld's source lines (registered), then whether each
// layer's lines have landed (registered again): a line becomes ready late
// (its data can only land), and the slots it uses are not taken back
// before it is shown (they are not free while Ld needs them)
reg [2:0] f_u = 0, f_ya = 0, f_yb = 0, f_ca = 0, f_cb = 0;
always @(posedge clk) begin
	f_u  <= find(G_UI, nu);
	f_ya <= find(G_Y,  na);
	f_yb <= find(G_Y,  nb);
	f_ca <= find(G_C,  nca);
	f_cb <= find(G_C,  ncb);
end

// the background's: mst_bg_fetch
wire       rdy_bg, bg_need;
wire [1:0] bg_st, bg_sb;
wire [2:0] bg_pt, bg_pb;
wire [7:0] bg_fy;

// layer 2's (1.7): a second mst_bg_fetch
wire       rdy_bg2, bg2_need;
wire [1:0] bg2_st, bg2_sb;
wire [2:0] bg2_pt, bg2_pb;
wire [7:0] bg2_fy;

// the sprites': mst_spr_fetch
wire       rdy_spr, spr_lok;
wire [3:0] spr_n;
wire [7:0] spr_mask;

reg       v_need = 0, rdy_ui = 0, rdy_v = 0;
wire      line_rdy = rdy_ui && rdy_bg && rdy_bg2 && rdy_v && rdy_spr;
wire [1:0] d_su = f_u[1:0], d_ya = f_ya[1:0], d_yb = f_yb[1:0], d_ca = f_ca[1:0], d_cb = f_cb[1:0];
always @(posedge clk) begin
	v_need <= cv_en && dr_v;
	rdy_ui <= !(cl_en[0] && dr_ui) || (f_u[2]  && !sl_cnt[{G_UI, f_u[1:0]}]);
	rdy_v  <= !(cv_en && dr_v) ||
	          (f_ya[2] && !sl_cnt[{G_Y, f_ya[1:0]}] && f_yb[2] && !sl_cnt[{G_Y, f_yb[1:0]}] &&
	           f_ca[2] && !sl_cnt[{G_C, f_ca[1:0]}] && f_cb[2] && !sl_cnt[{G_C, f_cb[1:0]}]);
end

// palette writes
reg        pal_we = 0;
reg  [6:0] pal_wa;
reg [47:0] pal_wd;
reg        pal_i;

// sprite list and palette writes (1.6), with their own copy of the read
// data (the line memories' wr_data has enough loads)
reg        sl_we = 0, sp_we = 0;
reg  [8:0] sl_wa = 0;
(* preserve *) reg [63:0] sl_wd = 0;

// line memory writes
reg        wr_en = 0;
reg  [2:0] wr_dest;
reg  [1:0] wr_slot;
reg  [9:0] wr_word;
reg [63:0] wr_data;

// status
reg [31:0] frame_cnt = 0;
reg [31:0] applied_seq = 0;
reg [31:0] underruns = 0;
reg [15:0] st_bits = 0;
reg [31:0] seq2 = 0;
reg        seq_we = 0;
reg        started = 0;
reg        und = 0;
reg        fr_pend = 0;
reg        pub0 = 0;
reg [15:0] pub0_to = 0;
reg  [2:0] pub_dly = 0;

// line state bundle (memory side, read by the pixel side after pub_t)
reg        pub_t = 0;
reg [11:0] b_line = 12'hFFF;
reg        b_ok_ui = 0, b_ok_bg = 0, b_ok_v = 0, b_ui = 0, b_bg = 0, b_v = 0;
reg  [1:0] b_su = 0, b_sbt = 0, b_sbb = 0, b_yst = 0, b_ysb = 0, b_cst = 0, b_csb = 0;
reg  [2:0] b_pui = 0, b_pbt = 0, b_pbb = 0;
reg [17:0] b_pv = 0;
reg  [7:0] b_fy = 0, b_cfy = 0, b_bfy = 0;
reg        b_sok = 0;
reg        b_ok_bg2 = 0, b_bg2 = 0;     // 1.7: layer 2
reg  [1:0] b_sbt2 = 0, b_sbb2 = 0;
reg  [2:0] b_pbt2 = 0, b_pbb2 = 0;
reg  [7:0] b_bfy2 = 0;
reg  [3:0] b_sn = 0;
reg  [7:0] b_sm = 0;

// state machine
localparam S_WAITVBL = 5'd0,
           S_DESC0   = 5'd1,
           S_DESC1   = 5'd2,
           S_DESC2   = 5'd3,
           S_SNAP    = 5'd4,
           S_PARSE   = 5'd5,
           S_FOLLOW  = 5'd6,
           S_DIV0    = 5'd7,
           S_DIV1    = 5'd8,
           S_DIV2    = 5'd9,
           S_CHK     = 5'd10,
           S_APPLY   = 5'd11,
           S_STAT    = 5'd12,
           S_FWAIT   = 5'd13,
           S_FSEL    = 5'd14,
           S_FMUL    = 5'd15,
           S_FADDR   = 5'd16,
           S_FISSUE  = 5'd17,
           S_FNEXT   = 5'd18,
           S_DEFAULT = 5'd19,
           S_FADDR2  = 5'd20,
           S_PAL     = 5'd21,
           S_SCHK    = 5'd22,
           S_SCHK2   = 5'd23,
           S_SLIST   = 5'd24,
           S_SWAIT   = 5'd25,
           S_SPARSE  = 5'd26,
           S_DESC0B  = 5'd27;

reg  [4:0] st = S_WAITVBL;
reg  [1:0] fsel_wait;
reg        fw_settle;
reg  [5:0] k;
reg [63:0] w0, w1;
reg        hd_bad, hd_torn, hd_guard;   // the header's checks (k = 3, used at k = 4)
reg [23:0] hd_bg;
reg        need_div;
reg  [2:0] stat_i;

// bounds check of the table's layers (S_CHK): layer ck_i, phase ck_ph
reg  [2:0] ck_i;
reg  [2:0] ck_ph;
reg        ck_on, ck_zero, ck_bad;
reg [31:0] ck_base;
reg [11:0] ck_h1;
reg [15:0] ck_stride;
reg [13:0] ck_bytes;
reg [27:0] ck_prod;
reg [32:0] ck_sum, ck_end;

// the sprite block's read (S_SCHK - S_SPARSE): its end, the beats left,
// the next word, palettes or descriptors
reg [29:0] sk_end;
reg  [9:0] sk_left;
reg  [8:0] sk_word;
reg [28:0] sk_addr;
reg        sk_pal;
reg  [1:0] sk_wait;
reg        spr_parse = 0;

// the frame's checksum has arrived since the vertical sync (S_STAT)
reg        ck_new = 0;
reg [11:0] ck_to = 0;

// line bursts: at most 4 beats for every 5 clocks on average
reg  [6:0] thr = 0;

// current job
reg  [2:0] j;
reg [11:0] j_line;
reg  [2:0] j_dest;
reg  [1:0] j_grp;
reg  [1:0] j_slot;
reg        c_fetch;
reg  [1:0] c_slot;
reg [31:0] j_base;
reg [15:0] j_stride;
reg [13:0] j_bytes;
reg [10:0] j_maxw;
reg [27:0] j_prod;
reg [31:0] j_a;
reg [28:0] j_addr;
reg [10:0] j_left;
reg  [9:0] j_word;

// job parameters for job j of line P:
//   0 UI line, 1 nothing (1.5: the background is mst_bg_fetch's), 2 / 3 luma top / bottom line,
//   4 / 5 U / V top chroma line, 6 / 7 U / V bottom chroma line.
// A line already in a slot (or on its way) is not fetched again, but the
// slot is kept for line P (jp_mark); a new one goes into a free slot of
// its group, or waits until one is free. V goes into the slot U took.
reg        jp_need;
reg        jp_wait;
reg        jp_mark;
reg [11:0] jp_line;
reg [31:0] jp_base;
reg [15:0] jp_stride;
reg [13:0] jp_bytes;
reg [10:0] jp_maxw;
reg  [2:0] jp_dest;
reg  [1:0] jp_grp;
reg  [1:0] jp_slot;

// line P's source lines, registered (P and the DDAs change in S_FNEXT,
// one S_FWAIT clock before S_FSEL). The background is fetched by
// mst_bg_fetch on the second port (1.5): job 1 has nothing to do here.
reg        vin_p, uin_p, pr_ui, pr_v;
reg [11:0] pa, pb, pca, pcb, pl_ui;
// S_FWAIT's decisions, registered: behind the display, a line left, room
// ahead (P changes in S_FNEXT and S_FWAIT, which then wait a clock)
reg        f_behind, f_more, f_room;
always @(posedge clk) begin
	pr_ui <= in_rng(P, cl_dy[0], cl_dye[0]);
	pr_v  <= in_rng(P, cv_dy,    cv_dye);
	vin_p <= cv_en    && in_rng(P, cv_dy,    cv_dye);
	uin_p <= cl_en[0] && in_rng(P, cl_dy[0], cl_dye[0]);
	f_behind <= P < Ld && Ld <= H_cfg;
	f_more   <= P < H_cfg;
	f_room   <= {1'b0, P} < {1'b0, Ld} + 13'd4;
	pa    <= bclamp0(fa_vy, cv_sh);
	pb    <= bclamp1(fa_vy, cv_sh);
	pca   <= bclamp0(fa_vc, cv_ch);
	pcb   <= bclamp1(fa_vc, cv_ch);
	pl_ui <= nclamp(fa_ui, cl_sh[0]);
end

// stage 1: the job's line and memory parameters
reg        jp_in;
always @(*) begin : jobp
	jp_line   = 0;
	jp_base   = 0;
	jp_stride = 0;
	jp_bytes  = 0;
	jp_maxw   = 0;
	jp_dest   = j;
	jp_grp    = G_UI;
	jp_in     = 0;
	case(j)
		3'd0, 3'd1: begin
			jp_line   = pl_ui;
			jp_in     = !j[0] && uin_p;
			jp_grp    = G_UI;
			jp_base   = cl_base[0];
			jp_stride = cl_stride[0];
			jp_bytes  = cl_pal ? {2'b00, cl_sw[0]} : cl_b32[0] ? {cl_sw[0], 2'b00} : {1'b0, cl_sw[0], 1'b0};
			jp_maxw   = 11'd1024;
		end
		3'd2, 3'd3: begin
			jp_line   = j[0] ? pb : pa;
			jp_in     = vin_p;
			jp_base   = cv_by;
			jp_stride = cv_sty;
			jp_bytes  = {2'b00, cv_sw};
			jp_maxw   = 11'd256;
			jp_dest   = 3'd2;
			jp_grp    = G_Y;
		end
		default: begin
			jp_line   = j[1] ? pcb : pca;
			jp_in     = vin_p;
			jp_base   = j[0] ? cv_bv : cv_bu;
			jp_stride = cv_stc;
			jp_bytes  = {2'b00, cv_cw};
			jp_maxw   = 11'd128;
			jp_dest   = j[0] ? 3'd4 : 3'd3;
			jp_grp    = G_C;
		end
	endcase

end

reg        jq_in;
reg [11:0] jq_line;
reg [31:0] jq_base;
reg [15:0] jq_stride;
reg [13:0] jq_bytes;
reg [10:0] jq_maxw;
reg  [2:0] jq_dest;
reg  [1:0] jq_grp;
always @(posedge clk) begin
	jq_in     <= jp_in;
	jq_line   <= jp_line;
	jq_base   <= jp_base;
	jq_stride <= jp_stride;
	jq_bytes  <= jp_bytes;
	jq_maxw   <= jp_maxw;
	jq_dest   <= jp_dest;
	jq_grp    <= jp_grp;
end

// which slots are free (registered: the fetcher changes them at least
// three clocks before its next decision, the display only frees more)
reg [15:0] sl_free = '1;
always @(posedge clk) begin : slfree
	integer i;
	for(i = 0; i < 16; i = i + 1) sl_free[i] <= !sl_a[i] || sl_u[i] < Ld;
end

// stage 2: the line in a slot of its group, or a free slot
always @(*) begin : jobs
	reg [2:0] hit;
	reg       fr;
	reg [1:0] fs;
	integer   s;

	hit = find(jq_grp, jq_line);
	fr  = 0;
	fs  = 0;
	for(s = 3; s >= 0; s = s - 1)
		if(sl_free[{jq_grp, s[1:0]}]) begin
			fr = 1;
			fs = s[1:0];
		end

	if(jq_dest == 3'd4) begin
		// V: U's slot, fetched when U was
		jp_need = c_fetch;
		jp_wait = 0;
		jp_mark = 0;
		jp_slot = c_slot;
	end
	else begin
		jp_need = jq_in && !hit[2];
		jp_wait = jp_need && !fr;
		jp_mark = jq_in && hit[2];
		jp_slot = hit[2] ? hit[1:0] : fs;
	end
end

reg        jr_need, jr_wait, jr_mark;
reg [11:0] jr_line;
reg [31:0] jr_base;
reg [15:0] jr_stride;
reg [13:0] jr_bytes;
reg [10:0] jr_maxw;
reg  [2:0] jr_dest;
reg  [1:0] jr_grp;
reg  [1:0] jr_slot;
always @(posedge clk) begin
	jr_need   <= jp_need;
	jr_wait   <= jp_wait;
	jr_mark   <= jp_mark;
	jr_line   <= jq_line;
	jr_base   <= jq_base;
	jr_stride <= jq_stride;
	jr_bytes  <= jq_bytes;
	jr_maxw   <= jq_maxw;
	jr_dest   <= jq_dest;
	jr_grp    <= jq_grp;
	jr_slot   <= jp_slot;
end

// one 32-bit field of the descriptor word being parsed
wire [31:0] lo = desc_q[31:0];
wire [31:0] hi = desc_q[63:32];
wire        li = (k >= 6'd13);      // RGB layer being parsed: 0 UI, 1 background


// FIFO head
wire [2:0] h_kind  = ff_kind[ff_r];
wire [1:0] h_grp   = ff_grp[ff_r];
wire [1:0] h_slot  = ff_slot[ff_r];
wire       h_pop   = m_dout_ready && (ff_beats[ff_r] == 7'd1);

always @(posedge clk) begin : ctl
	reg       push;
	reg       push_line;
	reg [1:0] push_grp;
	reg [1:0] push_slot;
	reg       pop_line;
	integer   i;

	push      = 0;
	push_line = 0;
	push_grp  = 0;
	push_slot = 0;
	pop_line  = 0;

	desc_we   <= 0;
	wr_en     <= 0;
	pal_we    <= 0;
	sl_we     <= 0;
	sp_we     <= 0;
	spr_parse <= 0;
	div_start <= 0;

	//////// data path: read data into line slots / descriptor
	// the read data, registered for whichever memory takes it
	wr_data <= ddr_dout;
	desc_wd <= ddr_dout;
	pal_wd  <= {ddr_dout[55:32], ddr_dout[23:0]};   // two 0x00RRGGBB palette entries
	sl_wd   <= ddr_dout;
	seq_we  <= 0;
	if(seq_we) seq2 <= desc_wd[31:0];
	if(m_dout_ready) begin
		case(h_kind)
			K_LINE: begin
				wr_en   <= 1;
				wr_dest <= ff_dest[ff_r];
				wr_slot <= ff_slot[ff_r];
				wr_word <= ff_word[ff_r];
			end
			K_DESC: begin
				desc_we <= 1;
				desc_wa <= ff_word[ff_r][5:0];
			end
			K_SEQ: seq_we <= 1;
			K_PAL: begin
				pal_we <= 1;
				pal_wa <= ff_word[ff_r][6:0];
			end
			K_SLIST: begin
				sl_we <= 1;
				sl_wa <= ff_word[ff_r][8:0];
			end
			default: begin
				sp_we <= 1;
				sl_wa <= ff_word[ff_r][8:0];
			end
		endcase
		ff_word[ff_r]  <= ff_word[ff_r] + 1'd1;
		ff_beats[ff_r] <= ff_beats[ff_r] - 1'd1;
		if(h_pop) begin
			ff_r <= ff_r + 1'd1;
			if(h_kind == K_LINE) pop_line = 1;
		end
	end

	//////// display side: per-line state
	if(line_done && ld_lt_h) begin
		Ld        <= Ld + 1'd1;
		if(dr_ui) da_ui <= da_ui + cl_sy[0];
		if(dr_v)  begin da_vy <= da_vy + cv_sy; da_vc <= da_vc + cv_csy; end
	end

	if(und) underruns <= underruns + 1'd1;
	if(thr) thr <= thr - 1'd1;

	if(frame_ev) begin
		ck_new <= 0;
		ck_to  <= 0;
	end
	else if(~&ck_to) ck_to <= ck_to + 1'd1;
	if(ck_s[2] ^ ck_s[1]) ck_new <= 1;

	if(frame_ev) fr_pend <= 1;

	//////// state machine
	case(st)
		S_WAITVBL:
			if(fr_pend && !m_rd && !m_we && bg_idle && bg2_idle && spr_idle) begin
				fr_pend <= 0;
				st      <= S_DESC0;
			end

		// descriptor: 32 words, then the sequence word again
		S_DESC0:
			if(!m_rd) begin
				lfb_a     <= lfb_meta;
				m_addr  <= DESC_W;
				m_burst <= 8'd32;
				m_rd    <= 1;
			end
			else if(!m_busy) begin
				m_rd <= 0;
				ff_kind[ff_w] <= K_DESC; ff_dest[ff_w] <= 0; ff_grp[ff_w] <= 0; ff_slot[ff_w] <= 0; ff_word[ff_w] <= 0; ff_beats[ff_w] <= 7'd32;
				ff_w <= ff_w + 1'd1;
				push = 1;
				st <= S_DESC0B;
			end

		// 1.7: layer 2's descriptor, 8 words at 0x200, into words 32 - 39,
		// before the second read of seq (the sequence lock covers it)
		S_DESC0B:
			if(!m_rd) begin
				m_addr  <= L2_W;
				m_burst <= 8'd8;
				m_rd    <= 1;
			end
			else if(!m_busy) begin
				m_rd <= 0;
				ff_kind[ff_w] <= K_DESC; ff_dest[ff_w] <= 0; ff_grp[ff_w] <= 0; ff_slot[ff_w] <= 0; ff_word[ff_w] <= 10'd32; ff_beats[ff_w] <= 7'd8;
				ff_w <= ff_w + 1'd1;
				push = 1;
				st <= S_DESC1;
			end

		// once the table's burst has landed, so that the second read of seq
		// is executed after the first whatever the controller's ordering
		S_DESC1:
			if(!m_rd) begin
				if(!ff_n) begin
					m_addr  <= DESC_W + 29'd1;
					m_burst <= 8'd1;
					m_rd    <= 1;
				end
			end
			else if(!m_busy) begin
				m_rd <= 0;
				ff_kind[ff_w] <= K_SEQ; ff_dest[ff_w] <= 0; ff_grp[ff_w] <= 0; ff_slot[ff_w] <= 0; ff_word[ff_w] <= 0; ff_beats[ff_w] <= 7'd1;
				ff_w <= ff_w + 1'd1;
				push = 1;
				st <= S_DESC2;
			end

		S_DESC2:
			if(!ff_n && !push) begin
				lfb_b <= lfb_meta;
				st    <= S_SNAP;
			end

		S_SNAP: begin
			if(lfb_a == lfb_b) lfb_s <= lfb_b;
			k       <= 0;
			desc_ra <= 0;
			st      <= S_PARSE;
		end

		// parse: desc_q holds word k - 1
		S_PARSE: begin
			k       <= k + 1'd1;
			desc_ra <= k[5:0] + 1'd1;
			case(k)
				6'd0: ;
				6'd1: w0 <= desc_q;
				6'd2: w1 <= desc_q;
				6'd3: begin
					// w0 = {version, magic}, w1 = {flags, seq}, desc_q = {lfb_guard, bg_color}
					hd_bad   <= w0[31:0] != MAGIC || w0[63:48] != VER_MAJOR;
					hd_torn  <= w1[0] || w1[31:0] != seq2;
					hd_guard <= hi && (hi[11:0] != s_w || hi[27:16] != s_h);
					hd_bg    <= lo[23:0];
				end
				6'd4: begin
					st_bits <= 0;
					st_bits[1] <= fbs_meta[1];
					st_bits[2] <= s_en;
					if(hd_bad) begin
						st_bits[5] <= 1;
						st <= S_DEFAULT;
					end
					else if(hd_torn) begin
						// torn read: keep the current configuration
						st_bits[3] <= 1;
						st_bits[0] <= desc_mode;
						st <= desc_mode ? S_APPLY : S_DEFAULT;
					end
					else if(!w1[32]) begin
						st_bits[6] <= 1;
						st <= S_DEFAULT;
					end
					else if(!fbs_meta[1] || !s_en) begin
						st <= S_DEFAULT;
					end
					else if(hd_guard) begin
						st_bits[4] <= 1;
						st <= S_DEFAULT;
					end
					else begin
						st_bits[0]  <= 1;
						desc_mode   <= 1;
						applied_seq <= w1[31:0];
						// 1.6: the sprite block (word 3: 0x018, 0x01C)
						cs_list     <= lo[31:3];
						cs_cnt      <= (hi[6:0] > 7'd64) ? 7'd64 : hi[6:0];
						cs_npal     <= (hi[10:8] > 3'd4) ? 3'd4 : hi[10:8];
						cf_vabove   <= w1[33];
						cf_l2       <= w1[34];
						cf_bg       <= hd_bg;
						cf_noise    <= 0;
					end
				end

				// RGB layers: UI at word 4, background at word 12
				6'd5, 6'd13: begin
					if(!li) cl_pal <= 0;
					else    cl_bil <= lo[9];
					cl_en[li]     <= lo[0];
					cl_follow[li] <= lo[1] & ~li;
					cl_fmt[li]    <= lo[6:4];
					cl_swap[li]   <= lo[8];
					cl_op[li]     <= lo[23:16];
					cl_base[li]   <= hi;
				end
				6'd6, 6'd14: begin
					cl_stride[li] <= lo[15:0];
					cl_sw[li]     <= hi[11:0];
					cl_sh[li]     <= hi[27:16];
				end
				6'd7, 6'd15: begin
					cl_dx[li]     <= lo[11:0];
					cl_dy[li]     <= lo[27:16];
					cl_dw[li]     <= hi[11:0];
					cl_dh[li]     <= hi[27:16];
				end
				6'd8, 6'd16: begin
					cl_sx[li]     <= lo;
					cl_sy[li]     <= hi;
				end
				6'd9, 6'd17: begin
					cl_ox[li]     <= lo;
					cl_oy[li]     <= hi;
				end

				// video layer at word 20
				6'd21: begin
					cv_en  <= lo[0] && (lo[6:4] == 3'd0);
					cv_op  <= lo[23:16];
					cv_by  <= hi;
				end
				6'd22: begin
					cv_bu  <= lo;
					cv_bv  <= hi;
				end
				6'd23: begin
					cv_sty <= lo[15:0];
					cv_stc <= lo[31:16];
					cv_sw  <= hi[11:0];
					cv_sh  <= hi[27:16];
				end
				6'd24: begin
					cv_dx  <= lo[11:0];
					cv_dy  <= lo[27:16];
					cv_dw  <= hi[11:0];
					cv_dh  <= hi[27:16];
				end
				6'd25: begin cv_sx  <= lo; cv_sy  <= hi; end
				6'd26: begin cv_ox  <= lo; cv_oy  <= hi; end
				6'd27: begin cv_csx <= lo; cv_csy <= hi; end
				6'd28: begin cv_cox <= lo; cv_coy <= hi; end

				// colour matrix at word 28
				6'd29: begin
					cv_c[0] <= lo[15:0];  cv_c[1] <= lo[31:16];
					cv_c[2] <= hi[15:0];  cv_c[3] <= hi[31:16];
				end
				6'd30: begin
					cv_c[4] <= lo[15:0];  cv_c[5] <= lo[31:16];
					cv_c[6] <= hi[15:0];  cv_c[7] <= hi[31:16];
				end
				6'd31: begin
					cv_c[8] <= lo[15:0];
					cv_yoff <= lo[23:16];
				end

				// 1.7: layer 2 at word 32 (0x200), with the header's flag
				6'd33: begin
					cl_en[2]      <= lo[0] && cf_l2;
					cl_bil2       <= lo[9];
					cl_fmt[2]     <= lo[6:4];
					cl_swap[2]    <= lo[8];
					cl_op[2]      <= lo[23:16];
					cl_base[2]    <= hi;
				end
				6'd34: begin
					cl_stride[2]  <= lo[15:0];
					cl_sw[2]      <= hi[11:0];
					cl_sh[2]      <= hi[27:16];
				end
				6'd35: begin
					cl_dx[2]      <= lo[11:0];
					cl_dy[2]      <= lo[27:16];
					cl_dw[2]      <= hi[11:0];
					cl_dh[2]      <= hi[27:16];
				end
				6'd36: begin
					cl_sx[2]      <= lo;
					cl_sy[2]      <= hi;
				end
				6'd37: begin
					cl_ox[2]      <= lo;
					cl_oy[2]      <= hi;
					st <= S_FOLLOW;
				end
				default: ;
			endcase
		end

		// UI layer following Main's framebuffer
		S_FOLLOW: begin
			need_div <= 0;
			if(cl_follow[0]) begin
				cl_base[0]   <= s_base;
				cl_stride[0] <= {2'b00, s_stride};
				cl_sw[0]     <= s_w;
				cl_sh[0]     <= s_h;
				cl_swap[0]   <= ~s_fmt[4];
				cl_pal       <= s_fmt8;
				cl_fmt[0]    <= s_fmt16 ? (s_fmt[3] ? 3'd4 : 3'd3) : (s_fmt8 || cl_fmt[0] > 3'd2) ? 3'd0 : cl_fmt[0];
				if(!s_fmt_ok) cl_en[0] <= 0;
				if(!cl_dw[0] || !cl_dh[0]) begin
					cl_dx[0] <= s_hmin;
					cl_dy[0] <= s_vmin;
					cl_dw[0] <= s_hmax - s_hmin + 1'd1;
					cl_dh[0] <= s_vmax - s_vmin + 1'd1;
					need_div <= 1;
				end
			end
			ck_i  <= 0;
			ck_ph <= 0;
			st    <= S_CHK;
		end

		// every enabled layer of the table read from DDR (not Main's
		// framebuffer) must lie in the regions: from base to the end of
		// its last line, with a source size; else it is left out
		S_CHK: begin
			ck_ph <= ck_ph + 1'd1;
			case(ck_ph)
				3'd0: begin
					case(ck_i)
						3'd0, 3'd1: begin
							ck_on     <= cl_en[ck_i[0]] && !cl_follow[ck_i[0]];
							ck_zero   <= !cl_sw[ck_i[0]] || !cl_sh[ck_i[0]];
							ck_base   <= cl_base[ck_i[0]];
							ck_h1     <= cl_sh[ck_i[0]] - 1'd1;
							ck_stride <= cl_stride[ck_i[0]];
							ck_bytes  <= cl_b32[ck_i[0]] ? {cl_sw[ck_i[0]], 2'b00} : {1'b0, cl_sw[ck_i[0]], 1'b0};
						end
						3'd5: begin
							ck_on     <= cl_en[2];
							ck_zero   <= !cl_sw[2] || !cl_sh[2];
							ck_base   <= cl_base[2];
							ck_h1     <= cl_sh[2] - 1'd1;
							ck_stride <= cl_stride[2];
							ck_bytes  <= cl_b32[2] ? {cl_sw[2], 2'b00} : {1'b0, cl_sw[2], 1'b0};
						end
						3'd2: begin
							ck_on     <= cv_en;
							ck_zero   <= !cv_sw || !cv_sh;
							ck_base   <= cv_by;
							ck_h1     <= cv_sh - 1'd1;
							ck_stride <= cv_sty;
							ck_bytes  <= {2'b00, cv_sw};
						end
						default: begin
							ck_on     <= cv_en;
							ck_zero   <= !cv_cw || !cv_ch;
							ck_base   <= ck_i[0] ? cv_bv : cv_bu;
							ck_h1     <= cv_ch - 1'd1;
							ck_stride <= cv_stc;
							ck_bytes  <= {2'b00, cv_cw};
						end
					endcase
				end
				3'd1: ck_prod <= ck_h1 * ck_stride;
				3'd2: ck_sum  <= {1'b0, ck_base} + {5'd0, ck_prod};
				3'd3: ck_end  <= ck_sum + {19'd0, ck_bytes};
				3'd4: ck_bad  <= ck_on && (ck_zero || {1'b0, ck_base} < LAYER_MIN || ck_end > LAYER_END);
				default: begin
					if(ck_bad) begin
						case(ck_i)
							3'd0: begin cl_en[0] <= 0; st_bits[8] <= 1; end
							3'd1: begin cl_en[1] <= 0; st_bits[9] <= 1; end
							3'd5: begin cl_en[2] <= 0; st_bits[15] <= 1; end
							default: begin cv_en <= 0; st_bits[10] <= 1; end
						endcase
					end
					ck_ph <= 0;
					ck_i  <= ck_i + 1'd1;
					if(ck_i == 3'd5) st <= S_SCHK;
				end
			endcase
		end

		// 1.6: the sprite block lies in the regions (4 KiB of descriptors,
		// then the palettes), or there are no sprites
		S_SCHK: begin
			sk_end <= {1'b0, cs_list} + 30'd512 + {20'd0, cs_npal, 7'd0};
			st     <= S_SCHK2;
		end

		S_SCHK2:
			if(cs_cnt == 7'd0) st <= S_DIV0;
			else if({cs_list, 3'd0} < LAYER_MIN[31:0] || {sk_end, 3'd0} > LAYER_END) begin
				cs_cnt      <= 0;
				st_bits[13] <= 1;
				st          <= S_DIV0;
			end
			else begin
				sk_addr <= cs_list;
				sk_left <= {cs_cnt, 3'd0};
				sk_word <= 0;
				sk_pal  <= 0;
				st      <= S_SLIST;
			end

		// the descriptors (8 words each) into the sprite fetcher, then the
		// palettes (128 words each) into the sampler, in bursts of 64
		S_SLIST:
			if(!m_rd) begin
				if(sk_left == 10'd0) begin
					if(!sk_pal && cs_npal != 3'd0) begin
						sk_pal  <= 1;
						sk_addr <= cs_list + 29'd512;
						sk_left <= {cs_npal, 7'd0};
						sk_word <= 0;
					end
					else st <= S_SWAIT;
				end
				else if(ff_n < INFLIGHT[3:0]) begin
					m_addr  <= sk_addr;
					m_burst <= (sk_left > 10'd64) ? 8'd64 : sk_left[7:0];
					m_rd    <= 1;
				end
			end
			else if(!m_busy) begin
				m_rd <= 0;
				ff_kind[ff_w] <= sk_pal ? K_SPAL : K_SLIST; ff_dest[ff_w] <= 0; ff_grp[ff_w] <= 0; ff_slot[ff_w] <= 0;
				ff_word[ff_w] <= {1'b0, sk_word}; ff_beats[ff_w] <= m_burst[6:0];
				ff_w <= ff_w + 1'd1;
				push = 1;
				sk_addr <= sk_addr + m_burst;
				sk_word <= sk_word + m_burst;
				sk_left <= sk_left - m_burst;
			end

		// landed: the fetcher checks the sprites
		S_SWAIT:
			if(!ff_n && !sl_we && !sp_we) begin
				spr_parse <= 1;
				sk_wait   <= 2'd3;
				st        <= S_SPARSE;
			end

		S_SPARSE:
			if(sk_wait) sk_wait <= sk_wait - 1'd1;
			else if(!spr_pbusy) begin
				st_bits[14] <= spr_rej;
				st          <= S_DIV0;
			end

		// default: the official menu's behaviour
		S_DEFAULT: begin
			desc_mode    <= 0;
			cs_cnt       <= 0;
			cf_noise     <= ~s_en;
			cf_bg        <= 0;
			cf_vabove    <= 0;
			cv_en        <= 0;
			cl_en[1]     <= 0;
			cl_bil       <= 0;
			cl_en[2]     <= 0;
			cl_bil2      <= 0;
			cf_l2        <= 0;
			cl_en[0]     <= s_fmt_ok;
			cl_follow[0] <= 1;
			cl_op[0]     <= 8'd255;
			cl_base[0]   <= s_base;
			cl_stride[0] <= {2'b00, s_stride};
			cl_sw[0]     <= s_w;
			cl_sh[0]     <= s_h;
			cl_swap[0]   <= ~s_fmt[4];
			cl_pal       <= s_fmt8;
			cl_fmt[0]    <= s_fmt16 ? (s_fmt[3] ? 3'd4 : 3'd3) : 3'd0;
			cl_dx[0]     <= s_hmin;
			cl_dy[0]     <= s_vmin;
			cl_dw[0]     <= s_hmax - s_hmin + 1'd1;
			cl_dh[0]     <= s_vmax - s_vmin + 1'd1;
			need_div     <= 1;
			st_bits[7]   <= ~s_en;
			st <= S_DIV0;
		end

		// default steps: step = (src << 16) / dst, offs = step / 2
		S_DIV0:
			if(!need_div) st <= S_APPLY;
			else begin
				div_num   <= {cl_sw[0], 16'd0};
				div_den   <= cl_dw[0];
				div_start <= 1;
				st <= S_DIV1;
			end

		S_DIV1:
			if(!div_start && !div_busy) begin
				cl_sx[0]  <= {4'd0, div_q};
				cl_ox[0]  <= {5'd0, div_q[27:1]};
				div_num   <= {cl_sh[0], 16'd0};
				div_den   <= cl_dh[0];
				div_start <= 1;
				st <= S_DIV2;
			end

		S_DIV2:
			if(!div_start && !div_busy) begin
				cl_sy[0]  <= {4'd0, div_q};
				cl_oy[0]  <= {5'd0, div_q[27:1]};
				st <= S_APPLY;
			end

		S_APPLY:
			begin
				W_cfg     <= W_m;
				H_cfg     <= H_m;
				P         <= 0;
				fw_settle <= 1;
				fa_ui     <= cl_oy[0];
				fa_vy     <= cv_oy;
				fa_vc     <= cv_coy;
				Ld        <= 0;
				da_ui     <= cl_oy[0];
				da_vy     <= cv_oy;
				da_vc     <= cv_coy;
				sl_v      <= 0;
				sl_a      <= 0;
				frame_cnt <= frame_cnt + 1'd1;
				started   <= 1;
				pub0      <= 1;
				pub0_to   <= 0;
				stat_i    <= 0;
				st        <= S_STAT;
			end

		// status block: five single-beat writes
		S_STAT:
			if(!m_we) begin
				// the checksum of the frame that just ended: at low pixel
				// clocks it arrives after the other words are written
				if(stat_i != 3'd4 || ck_new || &ck_to) m_we <= 1;
				m_addr  <= STAT_W + stat_i;
				m_burst <= 8'd1;
				case(stat_i)
					3'd0: m_din <= {VERSION, ST_MAGIC};
					3'd1: m_din <= {applied_seq, frame_cnt};
					3'd2: m_din <= {underruns, 16'd0, st_bits[15:13], clr_done[1], clr_done[0], st_bits[10:0]};
					3'd3: m_din <= {4'd0, s_h, 4'd0, s_w, 4'd0, H_cfg, 4'd0, W_cfg};
					default: m_din <= {clr_cycles, chk_m};
				endcase
			end
			else if(!m_busy) begin
				m_we <= 0;
				stat_i <= stat_i + 1'd1;
				pal_i  <= 0;
				if(stat_i == 3'd4) st <= S_PAL;
			end

		// the palette of Main's 8 bpp framebuffer, 4 KiB below it (as the
		// Template's sys_top loads it into ascal): 128 words, before the
		// lines, so it lands before line 0
		S_PAL:
			if(!(cl_en[0] && cl_pal)) st <= S_FWAIT;
			else if(!m_rd) begin
				m_addr  <= s_base[31:3] - 29'd512 + {22'd0, pal_i, 6'd0};
				m_burst <= 8'd64;
				m_rd    <= 1;
			end
			else if(!m_busy) begin
				m_rd <= 0;
				ff_kind[ff_w] <= K_PAL; ff_dest[ff_w] <= 0; ff_grp[ff_w] <= 0; ff_slot[ff_w] <= 0; ff_word[ff_w] <= {3'd0, pal_i, 6'd0}; ff_beats[ff_w] <= 7'd64;
				ff_w  <= ff_w + 1'd1;
				push  = 1;
				pal_i <= 1;
				if(pal_i) st <= S_FWAIT;
			end

		//////// line fetching
		// the f_* flags are registered from P: a clock after P changed
		S_FWAIT:
			if(fr_pend) begin
				if(!ff_n && bg_idle && bg2_idle && spr_idle) begin
					fr_pend <= 0;
					st      <= S_DESC0;
				end
			end
			else if(fw_settle) fw_settle <= 0;
			else if(f_behind) begin
				// behind the display: its lines are shown (or missed) already
				P         <= Ld;
				fa_ui     <= da_ui;
				fa_vy     <= da_vy;
				fa_vc     <= da_vc;
				fw_settle <= 1;
			end
			else if(f_more && f_room) begin
				j         <= 0;
				fsel_wait <= 2'd2;
				st        <= S_FSEL;
			end

		// jr_* are the job's parameters, two registered stages from j:
		// wait two clocks for them
		S_FSEL:
			if(fsel_wait) fsel_wait <= fsel_wait - 1'd1;
			else if(jr_wait) begin
				// no free slot until the display moves on; give up the
				// frame's fetching at the vertical sync
				if(fr_pend) st <= S_FWAIT;
			end
			else begin
				if(jr_mark) sl_u[{jr_grp, jr_slot}] <= P;
				j_line   <= jr_line;
				j_base   <= jr_base;
				j_stride <= jr_stride;
				j_bytes  <= jr_bytes;
				j_maxw   <= jr_maxw;
				j_dest   <= jr_dest;
				j_grp    <= jr_grp;
				j_slot   <= jr_slot;
				if(j == 3'd4 || j == 3'd6) begin
					c_fetch <= jr_need;
					c_slot  <= jr_slot;
				end
				st       <= jr_need ? S_FMUL : S_FNEXT;
			end

		S_FMUL: begin
			j_prod <= j_line * j_stride;
			st     <= S_FADDR;
		end

		S_FADDR: begin
			j_a <= j_base + {4'd0, j_prod};
			st  <= S_FADDR2;
		end

		S_FADDR2: begin : faddr
			reg [31:0] a;
			reg [14:0] lb;
			reg [11:0] nw;
			a  = j_a;
			lb = {1'b0, j_bytes} + {12'd0, a[2:0]} + 15'd7;
			nw = lb[14:3];
			j_addr <= a[31:3];
			j_left <= (nw > {1'b0, j_maxw}) ? j_maxw : nw[10:0];
			j_word <= 0;
			case(j_dest)
				3'd0: m_ui[j_slot] <= cl_pal ? a[2:0] : cl_b32[0] ? {2'b00, a[2]} : {1'b0, a[2:1]};
				3'd2: m_y[j_slot] <= a[2:0];
				3'd3: m_u[j_slot] <= a[2:0];
				default: m_v[j_slot] <= a[2:0];
			endcase
			// the slot's old line is not needed any more (see jobp); V
			// lands in the slot U took
			if(j_dest != 3'd4) begin
				sl_a[{j_grp, j_slot}]   <= 1;
				sl_v[{j_grp, j_slot}]   <= 0;
				sl_tag[{j_grp, j_slot}] <= j_line;
				sl_u[{j_grp, j_slot}]   <= P;
			end
			st <= S_FISSUE;
		end

		S_FISSUE:
			if(!m_rd) begin
				if(!j_left) begin
					// all bursts counted: the line is ready once they have
					// landed (chroma once V's are counted too)
					if(j_dest != 3'd3) sl_v[{j_grp, j_slot}] <= 1;
					st <= S_FNEXT;
				end
				else if(ff_n < INFLIGHT[3:0] && !thr && m_pace_ok) begin
					m_addr  <= j_addr;
					m_burst <= (j_left > BURST) ? BURST[7:0] : j_left[7:0];
					m_rd    <= 1;
					// the slot's count of bursts in flight from the request
					// on (a request is never withdrawn): its line is not
					// ready before the burst lands, and the counters do not
					// wait for the port's acceptance, a long path
					push_line = 1;
					push_grp  = j_grp;
					push_slot = j_slot;
					// the next burst no earlier than 1.25 clocks per beat
					// from now: whatever a table asks, the compositor
					// leaves a fifth of its port's peak to the controller
					thr       <= (j_left > BURST) ? 7'd80 : j_left[6:0] + {2'b00, j_left[6:2]};
				end
			end
			else if(!m_busy) begin
				m_rd <= 0;
				ff_kind[ff_w]  <= K_LINE;
				ff_dest[ff_w]  <= j_dest;
				ff_grp[ff_w]   <= j_grp;
				ff_slot[ff_w]  <= j_slot;
				ff_word[ff_w]  <= j_word;
				ff_beats[ff_w] <= m_burst[6:0];
				ff_w <= ff_w + 1'd1;
				push      = 1;
				j_addr <= j_addr + m_burst;
				j_word <= j_word + m_burst;
				j_left <= j_left - m_burst;
			end

		S_FNEXT:
			if(j != 3'd7 && !fr_pend) begin
				j         <= j + 1'd1;
				fsel_wait <= 2'd2;
				st        <= S_FSEL;
			end
			else begin
				if(pr_ui) fa_ui <= fa_ui + cl_sy[0];
				if(pr_v)  begin fa_vy <= fa_vy + cv_sy; fa_vc <= fa_vc + cv_csy; end
				P         <= P + 1'd1;
				fw_settle <= 1;
				st        <= S_FWAIT;
			end

		default: st <= S_WAITVBL;
	endcase

	//////// the line's state for the pixel side: line Ld once its DDAs and
	//////// readiness have settled after line_done, line 0 once ready
	//////// after the frame's configuration was applied (or on time-out)
	und <= 0;
	if(line_done && ld_lt_h) pub_dly <= 3'd5;
	else if(pub_dly) pub_dly <= pub_dly - 1'd1;
	if(pub0 && ~&pub0_to) pub0_to <= pub0_to + 1'd1;
	if((pub_dly == 3'd1 && ld_lt_h) || (pub0 && pub0_to >= 16'd6 && (line_rdy || &pub0_to))) begin
		pub0     <= 0;
		pub_t    <= ~pub_t;
		und      <= started && !line_rdy;
		b_line   <= Ld;
		b_ok_ui  <= rdy_ui;
		b_ok_bg  <= rdy_bg;
		b_ok_bg2 <= rdy_bg2;
		b_bg2    <= bg2_need;
		b_sbt2   <= bg2_st;
		b_sbb2   <= bg2_sb;
		b_pbt2   <= bg2_pt;
		b_pbb2   <= bg2_pb;
		b_bfy2   <= bg2_fy;
		b_ok_v   <= rdy_v;
		b_ui     <= cl_en[0] && dr_ui;
		b_bg     <= bg_need;
		b_v      <= v_need;
		b_su     <= d_su;
		b_sbt    <= bg_st;
		b_sbb    <= bg_sb;
		b_yst    <= d_ya;
		b_ysb    <= d_yb;
		b_cst    <= d_ca;
		b_csb    <= d_cb;
		b_pui    <= m_ui[d_su];
		b_pbt    <= bg_pt;
		b_pbb    <= bg_pb;
		b_bfy    <= bg_fy;
		b_pv     <= {m_v[d_cb], m_v[d_ca], m_u[d_cb], m_u[d_ca], m_y[d_yb], m_y[d_ya]};
		b_fy     <= da_vy[15:8];
		b_cfy    <= da_vc[15:8];
		b_sok    <= spr_lok && spr_n != 4'd0;
		b_sn     <= spr_n;
		b_sm     <= spr_mask;
	end

	//////// FIFO and slot counters
	ff_n <= ff_n + (push ? 4'd1 : 4'd0) - (h_pop ? 4'd1 : 4'd0);
	for(i = 0; i < 16; i = i + 1)
		sl_cnt[i] <= sl_cnt[i] + ((push_line && {push_grp, push_slot} == i) ? 4'd1 : 4'd0)
		                       - ((pop_line  && {h_grp,    h_slot}    == i) ? 4'd1 : 4'd0);
end

////////////////////////////  pixel side: per-line state  ////////////////////////////

(* altera_attribute = {"-name SYNCHRONIZER_IDENTIFICATION FORCED_IF_ASYNCHRONOUS"} *) reg [2:0] pub_s = 0;
reg [11:0] p_line = 12'hFFF;
reg        p_ok_ui = 0, p_ok_bg = 0, p_ok_v = 0, p_ui = 0, p_bg = 0, p_v = 0;
reg  [1:0] p_su = 0, p_sbt = 0, p_sbb = 0, p_yst = 0, p_ysb = 0, p_cst = 0, p_csb = 0;
reg  [2:0] p_pui = 0, p_pbt = 0, p_pbb = 0;
reg [17:0] p_pv = 0;
reg  [7:0] p_fy = 0, p_cfy = 0, p_bfy = 0;
reg        p_sok = 0;
reg        ld_go = 0;
reg        p_ok_bg2 = 0, p_bg2 = 0;
reg  [1:0] p_sbt2 = 0, p_sbb2 = 0;
reg  [2:0] p_pbt2 = 0, p_pbb2 = 0;
reg  [7:0] p_bfy2 = 0;
reg        ln_bg2 = 0;
reg  [1:0] ln_sbt2 = 0, ln_sbb2 = 0;
reg  [2:0] ln_pbt2 = 0, ln_pbb2 = 0;
reg  [7:0] ln_bfy2 = 0;

reg        ln_ui = 0, ln_bg = 0, ln_v = 0;
reg  [1:0] ln_su = 0, ln_sbt = 0, ln_sbb = 0;
reg  [1:0] ln_ys_t = 0, ln_ys_b = 0, ln_cs_t = 0, ln_cs_b = 0;
reg  [2:0] ln_pui = 0, ln_pbt = 0, ln_pbb = 0;
reg  [2:0] ln_pv[0:5];
reg  [7:0] ln_fy = 0, ln_cfy = 0, ln_bfy = 0;

always @(posedge clk_px) begin : lnstate
	// the bundle is stable when its toggle arrives
	pub_s <= {pub_s[1:0], pub_t};
	ld_go <= pub_s[2] ^ pub_s[1];
	if(pub_s[2] ^ pub_s[1]) begin
		p_sok <= b_sok;
		p_line <= b_line;
		{p_ok_ui, p_ok_bg, p_ok_v, p_ui, p_bg, p_v} <= {b_ok_ui, b_ok_bg, b_ok_v, b_ui, b_bg, b_v};
		{p_su, p_sbt, p_sbb, p_yst, p_ysb, p_cst, p_csb} <= {b_su, b_sbt, b_sbb, b_yst, b_ysb, b_cst, b_csb};
		{p_pui, p_pbt, p_pbb} <= {b_pui, b_pbt, b_pbb};
		p_pv  <= b_pv;
		p_fy  <= b_fy;
		p_cfy <= b_cfy;
		p_bfy <= b_bfy;
		{p_ok_bg2, p_bg2, p_sbt2, p_sbb2, p_pbt2, p_pbb2, p_bfy2} <= {b_ok_bg2, b_bg2, b_sbt2, b_sbb2, b_pbt2, b_pbb2, b_bfy2};
	end

	// a line starts: its pixel reaches stage 0 next clock
	if(i_de && !de0) begin
		// a layer whose lines are late is left out of the line, the
		// others are drawn
		ln_ui    <= (p_line == yl) && p_ok_ui && p_ui;
		ln_bg    <= (p_line == yl) && p_ok_bg && p_bg;
		ln_v     <= (p_line == yl) && p_ok_v  && p_v;
		ln_su    <= p_su;
		ln_sbt   <= p_sbt;
		ln_sbb   <= p_sbb;
		ln_ys_t  <= p_yst;
		ln_ys_b  <= p_ysb;
		ln_cs_t  <= p_cst;
		ln_cs_b  <= p_csb;
		ln_pui   <= p_pui;
		ln_pbt   <= p_pbt;
		ln_pbb   <= p_pbb;
		ln_bfy   <= p_bfy;
		ln_bg2   <= (p_line == yl) && p_ok_bg2 && p_bg2;
		ln_sbt2  <= p_sbt2;
		ln_sbb2  <= p_sbb2;
		ln_pbt2  <= p_pbt2;
		ln_pbb2  <= p_pbb2;
		ln_bfy2  <= p_bfy2;
		ln_pv[0] <= p_pv[2:0];
		ln_pv[1] <= p_pv[5:3];
		ln_pv[2] <= p_pv[8:6];
		ln_pv[3] <= p_pv[11:9];
		ln_pv[4] <= p_pv[14:12];
		ln_pv[5] <= p_pv[17:15];
		ln_fy    <= p_fy;
		ln_cfy   <= p_cfy;
	end
end

////////////////////////////  layers  ////////////////////////////

wire [7:0] ui_r, ui_g, ui_b, ui_a;
wire [7:0] bg_r, bg_g, bg_b, bg_a;
wire [7:0] bg2_r, bg2_g, bg2_b, bg2_a;
wire [7:0] v_r, v_g, v_b;
wire       v_in;

mst_rgb_layer #(.PAL(1)) layer_ui
(
	.clk(clk_px), .wclk(clk),
	.we(wr_en && wr_dest == 3'd0), .wslot(wr_slot), .wword(wr_word), .wdata(wr_data),
	.pwe(pal_we), .pwaddr(pal_wa), .pwdata(pal_wd),
	.fmt(cl_fmt[0]), .pal(cl_pal), .swap(cl_swap[0]), .src_w(cl_sw[0]),
	.dst_x(cl_dx[0]), .dst_xe(cl_dxe[0]), .offs_x(cl_ox[0]), .step_x(cl_sx[0]),
	.line_ok(ln_ui), .slot(ln_su), .poff(ln_pui),
	.hc_n(hc_n),
	.o_r(ui_r), .o_g(ui_g), .o_b(ui_b), .o_a(ui_a)
);

// the ports: each one's primary master first, the sprite fetcher with
// what it leaves (1.6)
wire [28:0] s1_addr, s2_addr, b2_addr;
wire  [7:0] s1_burst, s2_burst, b2_burst;
wire        s1_rd, s2_rd, s1_busy, s2_busy, s1_free, s2_free, s1_gnt, s2_gnt, s1_dr, s2_dr;
wire        b2_rd, b2_busy, b2_dr, b2_pace_ok;

mst_spr_arb arb1
(
	.clk(clk),
	.a_addr(m_addr), .a_burst(m_burst), .a_rd(m_rd), .a_we(m_we), .a_din(m_din), .a_be(8'hFF),
	.a_busy(m_busy), .a_dout_ready(m_dout_ready), .a_pace_ok(m_pace_ok), .pace_in(1'b1),
	.b_addr(s1_addr), .b_burst(s1_burst), .b_rd(s1_rd), .b_busy(s1_busy), .b_dout_ready(s1_dr), .b_free(s1_free), .b_gnt(s1_gnt),
	.ddr_addr(ddr_addr), .ddr_burst(ddr_burst), .ddr_rd(ddr_rd), .ddr_we(ddr_we), .ddr_din(ddr_din), .ddr_be(ddr_be),
	.ddr_busy(ddr_busy), .ddr_dout_ready(ddr_dout_ready)
);

wire        a2_we_unused;
wire [63:0] a2_din_unused;
wire  [7:0] a2_be_unused;

mst_spr_arb arb2
(
	.clk(clk),
	.a_addr(b2_addr), .a_burst(b2_burst), .a_rd(b2_rd), .a_we(1'b0), .a_din(64'd0), .a_be(8'hFF),
	.a_busy(b2_busy), .a_dout_ready(b2_dr), .a_pace_ok(b2_pace_ok), .pace_in(1'b1),
	.b_addr(s2_addr), .b_burst(s2_burst), .b_rd(s2_rd), .b_busy(s2_busy), .b_dout_ready(s2_dr), .b_free(s2_free), .b_gnt(s2_gnt),
	.ddr_addr(ddr2_addr), .ddr_burst(ddr2_burst), .ddr_rd(ddr2_rd), .ddr_we(a2_we_unused), .ddr_din(a2_din_unused),
	.ddr_be(a2_be_unused), .ddr_busy(ddr2_busy), .ddr_dout_ready(ddr2_dout_ready)
);

// 1.7: the background's fetcher first and layer 2's with what it leaves,
// one pace for both, together the primary master of the second port's
// arbiter (arb2: the sprites after both)
wire [28:0] f1_addr, f2_addr;
wire  [7:0] f1_burst, f2_burst;
wire        f1_rd, f2_rd, f1_busy, f2_busy, f1_dr, f2_dr, f1_pace_ok;
wire        f2_free_unused, f2_gnt_unused, ab_we_unused;
wire [63:0] ab_din_unused;
wire  [7:0] ab_be_unused;

mst_spr_arb arb_bg
(
	.clk(clk),
	.a_addr(f1_addr), .a_burst(f1_burst), .a_rd(f1_rd), .a_we(1'b0), .a_din(64'd0), .a_be(8'hFF),
	.a_busy(f1_busy), .a_dout_ready(f1_dr), .a_pace_ok(f1_pace_ok), .pace_in(b2_pace_ok),
	.b_addr(f2_addr), .b_burst(f2_burst), .b_rd(f2_rd), .b_busy(f2_busy), .b_dout_ready(f2_dr),
	.b_free(f2_free_unused), .b_gnt(f2_gnt_unused),
	.ddr_addr(b2_addr), .ddr_burst(b2_burst), .ddr_rd(b2_rd), .ddr_we(ab_we_unused), .ddr_din(ab_din_unused),
	.ddr_be(ab_be_unused), .ddr_busy(b2_busy), .ddr_dout_ready(b2_dr)
);

// the background: its fetcher on the second port, its pixel path (1.5)
wire        bg_idle;
wire        bg_we;
wire  [1:0] bg_wslot;
wire  [9:0] bg_wword;
wire [63:0] bg_wdata;

mst_bg_fetch #(.INFLIGHT(INFLIGHT)) bg_fetch
(
	.clk(clk),
	.en(cl_en[1]), .bil(cl_bil), .b32(cl_b32[1]),
	.base(cl_base[1]), .stride(cl_stride[1]), .src_h(cl_sh[1]),
	.bytes(cl_b32[1] ? {cl_sw[1], 2'b00} : {1'b0, cl_sw[1], 1'b0}),
	.dst_y(cl_dy[1]), .dst_ye(cl_dye[1]), .step_y(cl_sy[1]), .offs_y(cl_oy[1]),
	.H(H_cfg),
	.start(st == S_APPLY), .abort(fr_pend), .idle(bg_idle),
	.Ld(Ld), .line_adv(line_done && ld_lt_h),
	.need(bg_need), .rdy(rdy_bg), .slot_t(bg_st), .slot_b(bg_sb), .poff_t(bg_pt), .poff_b(bg_pb), .fy(bg_fy),
	.ddr_addr(f1_addr), .ddr_burst(f1_burst), .ddr_rd(f1_rd), .ddr_busy(f1_busy), .pace_ok(f1_pace_ok),
	.ddr_dout(ddr2_dout), .ddr_dout_ready(f1_dr),
	.wr_en(bg_we), .wr_slot(bg_wslot), .wr_word(bg_wword), .wr_data(bg_wdata)
);

// layer 2 (1.7): the background's fetcher and pixel path again
wire        bg2_idle;
wire        bg2_we;
wire  [1:0] bg2_wslot;
wire  [9:0] bg2_wword;
wire [63:0] bg2_wdata;

mst_bg_fetch #(.INFLIGHT(INFLIGHT)) bg2_fetch
(
	.clk(clk),
	.en(cl_en[2]), .bil(cl_bil2), .b32(cl_b32[2]),
	.base(cl_base[2]), .stride(cl_stride[2]), .src_h(cl_sh[2]),
	.bytes(cl_b32[2] ? {cl_sw[2], 2'b00} : {1'b0, cl_sw[2], 1'b0}),
	.dst_y(cl_dy[2]), .dst_ye(cl_dye[2]), .step_y(cl_sy[2]), .offs_y(cl_oy[2]),
	.H(H_cfg),
	.start(st == S_APPLY), .abort(fr_pend), .idle(bg2_idle),
	.Ld(Ld), .line_adv(line_done && ld_lt_h),
	.need(bg2_need), .rdy(rdy_bg2), .slot_t(bg2_st), .slot_b(bg2_sb), .poff_t(bg2_pt), .poff_b(bg2_pb), .fy(bg2_fy),
	.ddr_addr(f2_addr), .ddr_burst(f2_burst), .ddr_rd(f2_rd), .ddr_busy(f2_busy), .pace_ok(1'b1),
	.ddr_dout(ddr2_dout), .ddr_dout_ready(f2_dr),
	.wr_en(bg2_we), .wr_slot(bg2_wslot), .wr_word(bg2_wword), .wr_data(bg2_wdata)
);

// the sprites (1.6): their fetcher on both ports, their pixel path
wire         spr_idle, spr_pbusy, spr_rej;
wire         spr_swe, spr_we;
wire   [4:0] spr_swa;
wire [139:0] spr_swd;
wire  [11:0] spr_wa;
wire  [63:0] spr_wd;

mst_spr_fetch #(.INFLIGHT(INFLIGHT)) spr_fetch
(
	.clk(clk),
	.lw_en(sl_we), .lw_addr(sl_wa), .lw_data(sl_wd),
	.count(cs_cnt), .npal(cs_npal), .H(H_cfg),
	.parse(spr_parse), .parse_busy(spr_pbusy), .rej(spr_rej),
	.start(st == S_APPLY), .abort(fr_pend), .idle(spr_idle),
	.Ld(Ld), .line_adv(line_done && ld_lt_h),
	.rdy(rdy_spr), .lok(spr_lok), .n(spr_n), .mask(spr_mask),
	.sw_en(spr_swe), .sw_addr(spr_swa), .sw_data(spr_swd),
	.wr_en(spr_we), .wr_addr(spr_wa), .wr_data(spr_wd),
	.p1_addr(s1_addr), .p1_burst(s1_burst), .p1_rd(s1_rd), .p1_busy(s1_busy), .p1_free(s1_free), .p1_gnt(s1_gnt),
	.p1_dout_ready(s1_dr), .p1_dout(ddr_dout),
	.p2_addr(s2_addr), .p2_burst(s2_burst), .p2_rd(s2_rd), .p2_busy(s2_busy), .p2_free(s2_free), .p2_gnt(s2_gnt),
	.p2_dout_ready(s2_dr), .p2_dout(ddr2_dout)
);

wire [7:0] sp_r, sp_g, sp_b, sp_a, sp_op;
wire       sp_pm;

mst_spr_layer layer_spr
(
	.clk(clk_px), .wclk(clk),
	.we(spr_we), .waddr(spr_wa), .wdata(spr_wd),
	.swe(spr_swe), .swaddr(spr_swa), .swdata(spr_swd),
	.pwe(sp_we), .pwaddr(sl_wa), .pwdata(sl_wd),
	.ld_go(ld_go), .ld_slot(p_line[1:0]), .ld_n(b_sn), .ld_mask(b_sm),
	.lstart(i_de && !de0), .line_en(p_line == yl && p_sok), .act(de0), .hc_n(hc_n),
	.o_r(sp_r), .o_g(sp_g), .o_b(sp_b), .o_a(sp_a), .o_op(sp_op), .o_pm(sp_pm)
);

mst_bg_layer layer_bg
(
	.clk(clk_px), .wclk(clk),
	.we(bg_we), .wslot(bg_wslot), .wword(bg_wword), .wdata(bg_wdata),
	.fmt(cl_fmt[1]), .swap(cl_swap[1]), .bil(cl_bil), .src_w(cl_sw[1]),
	.dst_x(cl_dx[1]), .dst_xe(cl_dxe[1]), .offs_x(cl_ox[1]), .step_x(cl_sx[1]),
	.line_ok(ln_bg), .slot_t(ln_sbt), .slot_b(ln_sbb), .poff_t(ln_pbt), .poff_b(ln_pbb), .fy(ln_bfy),
	.hc_n(hc_n),
	.o_r(bg_r), .o_g(bg_g), .o_b(bg_b), .o_a(bg_a)
);

mst_bg_layer layer_bg2
(
	.clk(clk_px), .wclk(clk),
	.we(bg2_we), .wslot(bg2_wslot), .wword(bg2_wword), .wdata(bg2_wdata),
	.fmt(cl_fmt[2]), .swap(cl_swap[2]), .bil(cl_bil2), .src_w(cl_sw[2]),
	.dst_x(cl_dx[2]), .dst_xe(cl_dxe[2]), .offs_x(cl_ox[2]), .step_x(cl_sx[2]),
	.line_ok(ln_bg2), .slot_t(ln_sbt2), .slot_b(ln_sbb2), .poff_t(ln_pbt2), .poff_b(ln_pbb2), .fy(ln_bfy2),
	.hc_n(hc_n),
	.o_r(bg2_r), .o_g(bg2_g), .o_b(bg2_b), .o_a(bg2_a)
);

wire [2:0] v_wd = wr_dest - 3'd2;
wire [1:0] v_wdest = v_wd[1:0];

mst_yuv_layer layer_v
(
	.clk(clk_px), .wclk(clk),
	.wdest(v_wdest), .we(wr_en && wr_dest >= 3'd2), .wslot(wr_slot), .wword(wr_word[7:0]), .wdata(wr_data),
	.src_w(cv_sw), .src_cw(cv_cw),
	.dst_x(cv_dx), .dst_xe(cv_dxe),
	.offs_x(cv_ox), .step_x(cv_sx), .coffs_x(cv_cox), .cstep_x(cv_csx),
	.c_ry(cv_c[0]), .c_ru(cv_c[1]), .c_rv(cv_c[2]),
	.c_gy(cv_c[3]), .c_gu(cv_c[4]), .c_gv(cv_c[5]),
	.c_by(cv_c[6]), .c_bu(cv_c[7]), .c_bv(cv_c[8]),
	.y_off(cv_yoff),
	.line_ok(ln_v),
	.ys_top(ln_ys_t), .ys_bot(ln_ys_b), .cs_top(ln_cs_t), .cs_bot(ln_cs_b),
	.off_yt(ln_pv[0]), .off_yb(ln_pv[1]), .off_ut(ln_pv[2]), .off_ub(ln_pv[3]), .off_vt(ln_pv[4]), .off_vb(ln_pv[5]),
	.fy(ln_fy), .cfy(ln_cfy),
	.hc_n(hc_n),
	.o_r(v_r), .o_g(v_g), .o_b(v_b), .o_in(v_in)
);

////////////////////////////  blending  ////////////////////////////

// align: the UI comes out at stage 7, the background, layer 2 and the
// video at stage 15, the sprites at stage 17 (1.6), ascal's pixel is at
// stage 0; blending starts at stage 15 (5 stages per blend):
//   15 - 20 background over the base
//   20 - 25 layer 2 (1.7)
//   25 - 30 video, or with VIDEO_ABOVE_UI the sprites
//   30 - 35 the sprites, or the UI
//   35 - 40 the UI, or the video
// (registers, not RAM-based shift registers: a RAM's clock-to-output
// would start the blends' paths)
(* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg [31:0] ui_d[0:27];  // ui_d[i] = stage 8 + i
(* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg [24:0] v_d[0:19];   // v_d[i]  = stage 16 + i
(* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg [40:0] s_d[0:12];   // s_d[i]  = stage 18 + i
(* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg [23:0] rgb_d[0:14]; // rgb_d[i] = stage 1 + i
(* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg [31:0] l2_d[0:4];   // l2_d[i] = stage 16 + i

always @(posedge clk_px) begin : align
	integer i;
	ui_d[0] <= {ui_a, ui_r, ui_g, ui_b};
	for(i = 1; i < 28; i = i + 1) ui_d[i] <= ui_d[i-1];
	v_d[0] <= {v_in, v_r, v_g, v_b};
	for(i = 1; i < 20; i = i + 1) v_d[i] <= v_d[i-1];
	s_d[0] <= {sp_pm, sp_op, sp_a, sp_r, sp_g, sp_b};
	for(i = 1; i < 13; i = i + 1) s_d[i] <= s_d[i-1];
	l2_d[0] <= {bg2_a, bg2_r, bg2_g, bg2_b};
	for(i = 1; i < 5; i = i + 1) l2_d[i] <= l2_d[i-1];
	rgb_d[0] <= rgb0;
	for(i = 1; i < 15; i = i + 1) rgb_d[i] <= rgb_d[i-1];
end

// stage 15 inputs
wire [31:0] bg14  = {bg_a, bg_r, bg_g, bg_b};
wire [23:0] base14 = cf_noise ? rgb_d[14] : cf_bg;   // stage 15

wire [7:0] m1_r, m1_g, m1_b;   // stage 20
mst_blend blend_bg
(
	.clk(clk_px),
	.s_r(bg14[23:16]), .s_g(bg14[15:8]), .s_b(bg14[7:0]), .s_a(bg14[31:24]),
	.op(cl_op[1]), .premul(cl_fmt[1] == 3'd2),
	.d_r(base14[23:16]), .d_g(base14[15:8]), .d_b(base14[7:0]),
	.o_r(m1_r), .o_g(m1_g), .o_b(m1_b)
);

// stage 20: layer 2 (1.7)
wire [31:0] l220 = l2_d[4];

wire [7:0] m1b_r, m1b_g, m1b_b;   // stage 25
mst_blend blend_bg2
(
	.clk(clk_px),
	.s_r(l220[23:16]), .s_g(l220[15:8]), .s_b(l220[7:0]), .s_a(l220[31:24]),
	.op(cl_op[2]), .premul(cl_fmt[2] == 3'd2),
	.d_r(m1_r), .d_g(m1_g), .d_b(m1_b),
	.o_r(m1b_r), .o_g(m1b_g), .o_b(m1b_b)
);

// stage 25: the video, or the sprites
wire [24:0] v25  = v_d[9];
wire [40:0] s25  = s_d[7];
wire [31:0] x25  = cf_vabove ? s25[31:0] : {{8{v25[24]}}, v25[23:0]};
wire  [7:0] x25_op = cf_vabove ? s25[39:32] : cv_op;
wire        x25_pm = cf_vabove && s25[40];

wire [7:0] m2_r, m2_g, m2_b;   // stage 30
mst_blend blend_x
(
	.clk(clk_px),
	.s_r(x25[23:16]), .s_g(x25[15:8]), .s_b(x25[7:0]), .s_a(x25[31:24]),
	.op(x25_op), .premul(x25_pm),
	.d_r(m1b_r), .d_g(m1b_g), .d_b(m1b_b),
	.o_r(m2_r), .o_g(m2_g), .o_b(m2_b)
);

// stage 30: the sprites, or the UI
wire [31:0] ui30 = ui_d[22];
wire [40:0] s30  = s_d[12];
wire [31:0] y30  = cf_vabove ? ui30 : s30[31:0];
wire  [7:0] y30_op = cf_vabove ? cl_op[0] : s30[39:32];
wire        y30_pm = cf_vabove ? cl_fmt[0] == 3'd2 : s30[40];

wire [7:0] m3_r, m3_g, m3_b;   // stage 35
mst_blend blend_y
(
	.clk(clk_px),
	.s_r(y30[23:16]), .s_g(y30[15:8]), .s_b(y30[7:0]), .s_a(y30[31:24]),
	.op(y30_op), .premul(y30_pm),
	.d_r(m2_r), .d_g(m2_g), .d_b(m2_b),
	.o_r(m3_r), .o_g(m3_g), .o_b(m3_b)
);

// stage 35: the UI, or the video
wire [31:0] ui35 = ui_d[27];
wire [24:0] v35  = v_d[19];
wire [31:0] z35  = cf_vabove ? {{8{v35[24]}}, v35[23:0]} : ui35;
wire  [7:0] z35_op = cf_vabove ? cv_op : cl_op[0];
wire        z35_pm = !cf_vabove && cl_fmt[0] == 3'd2;

wire [7:0] m4_r, m4_g, m4_b;   // stage 40
mst_blend blend_z
(
	.clk(clk_px),
	.s_r(z35[23:16]), .s_g(z35[15:8]), .s_b(z35[7:0]), .s_a(z35[31:24]),
	.op(z35_op), .premul(z35_pm),
	.d_r(m3_r), .d_g(m3_g), .d_b(m3_b),
	.o_r(m4_r), .o_g(m4_g), .o_b(m4_b)
);

// sync: stage 0 -> stage 41
(* altera_attribute = "-name AUTO_SHIFT_REGISTER_RECOGNITION OFF" *) reg [3:0] sync_d[0:PIPE-1];
always @(posedge clk_px) begin : syncd
	integer i;
	sync_d[0] <= {de0, hs0, vs0, brd0};
	for(i = 1; i < PIPE; i = i + 1) sync_d[i] <= sync_d[i-1];
end

wire [3:0] sync40 = sync_d[PIPE-2];   // stage PIPE - 1

always @(posedge clk_px) begin
	{o_de, o_hs, o_vs, o_brd} <= sync40;
	o_rgb <= {m4_r, m4_g, m4_b};
end

// checksum of each composed frame (before the OSD), for tests on the board:
// the CRC-32 of zlib / IEEE 802.3 (reflected, polynomial 0xEDB88320, from
// all ones, inverted at the end) of its active pixels in raster order, as
// the bytes R, G, B, latched at the vertical sync. Unlike a rotate-xor, a
// CRC does not cancel on repeated lines or columns.
function [31:0] crc32_rgb;
	input [31:0] c;
	input [23:0] rgb;
	integer i;
	reg [31:0] t;
	begin
		t = c;
		// R, then G, then B, each from its least significant bit
		for(i = 0; i < 24; i = i + 1)
			t = {1'b0, t[31:1]} ^ ((t[0] ^ rgb[16 - (i / 8) * 8 + i % 8]) ? 32'hEDB88320 : 32'd0);
		crc32_rgb = t;
	end
endfunction

always @(posedge clk_px) begin
	chk_ovs <= o_vs;
	if(o_de) chk <= crc32_rgb(chk, o_rgb);
	if(!chk_ovs && o_vs) begin
		chk_frame <= ~chk;
		chk       <= 32'hFFFFFFFF;
		chk_t     <= ~chk_t;
	end
end

endmodule
