// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: a picture layer's line fetcher (one for the
// background, one for layer 2), on the second DDR port (the f2sdram port
// ram2, shared by both through mst_l2_arb and with ALSA through
// mst_ram2_arb).
//
// It works as the compositor's main fetcher (mst_compositor, "Line
// fetching") does for the UI and the video, for one layer: four line
// slots found by their tag (the source line they hold), each source line
// fetched once even when several output lines show it, a missing line put
// in a slot that no output line from the displayed one onwards needs any
// more, up to 3 output lines ahead of the display, one 64-bit Avalon read
// master, at most INFLIGHT bursts of up to 64 beats in flight and at most 4
// beats per 5 clocks on average (853 MB/s at 133.33 MHz). Each output line
// needs the top source line of its vertical position and, when the layer
// is bilinear, the bottom one too (the video's rule):
//
//   ay = offs_y + m * step_y          (m = y - dst_y, 16.16)
//   top = clamp(ay >> 16, 0, h - 1),  bottom = top + 1, except bottom =
//   top when ay < 0 or top = h - 1 (and always when nearest);
//   fy = bilinear ? (ay >> 8) & 255 : 0
//
// The compositor starts it after each frame's configuration (start), lets
// it run with the display's line (Ld, line_adv), and stops it at the
// vertical sync (abort): it then issues no more bursts and is idle once
// those in flight have landed; the compositor waits for idle before it
// reads the next table. For line Ld it gives (registered, three clocks
// after line_adv, as the compositor's own layers' state): whether the
// line is inside the layer and the layer enabled (need), whether the
// line's source lines have landed (rdy), their slots, the pixel offset of
// each line's start in its first word, and fy; and tight, while it
// fetches less than 2 output lines ahead of the display (the
// rasterizer's commands on the port wait, mst_rast_arb's b_stop).
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_bg_fetch #(
	parameter INFLIGHT = 3          // bursts in flight, at most 7
)
(
	input             clk,

	// configuration (static from start to idle)
	input             en,
	input             bil,
	input             b32,          // 32-bit pixels (else 16-bit)
	input      [31:0] base,
	input      [15:0] stride,
	input      [11:0] src_h,
	input      [13:0] bytes,        // bytes of a source line
	input      [11:0] dst_y,
	input      [12:0] dst_ye,       // dst_y + dst_h
	input      [31:0] step_y,
	input      [31:0] offs_y,
	input      [11:0] H,            // the frame's height

	// control
	input             start,        // the frame's configuration is applied
	input             abort,        // vertical sync: stop fetching
	output            idle,         // nothing in flight, not fetching
	output reg        tight = 0,    // fetching, less than 2 lines ahead of the display
	input      [11:0] Ld,           // the displayed line (the compositor's)
	input             line_adv,     // Ld advances at this clock

	// line Ld's state
	output            need,         // enabled and inside the layer
	output            rdy,          // not needed, or its source lines have landed
	output      [1:0] slot_t,
	output      [1:0] slot_b,
	output      [2:0] poff_t,
	output      [2:0] poff_b,
	output      [7:0] fy,

	// DDR (64-bit Avalon read master, in words of 8 bytes)
	output     [28:0] ddr_addr,
	output      [7:0] ddr_burst,
	output            ddr_rd,
	input             ddr_busy,
	input             pace_ok,      // the other fetcher's last burst is paid for (mst_l2_arb)
	input      [63:0] ddr_dout,
	input             ddr_dout_ready,

	// line memory writes (mst_bg_layer)
	output            wr_en,
	output      [1:0] wr_slot,
	output      [9:0] wr_word,
	output     [63:0] wr_data
);

localparam BURST = 64;

// The outputs' registers, with their power-up values in the module's body:
// the project allows power-up don't care, and Quartus 17 ignores the
// initial value of an "output reg x = 0" port (see mst_ddr_clear); a read
// request powering up at 1 would never be withdrawn here.
reg        need_r = 0, rdy_r = 0;
reg  [1:0] slot_t_r = 0, slot_b_r = 0;
reg  [2:0] poff_t_r = 0, poff_b_r = 0;
reg  [7:0] fy_r = 0;
reg [28:0] addr_r = 0;
reg  [7:0] burst_r = 0;
reg        rd_r = 0;
reg        wr_en_r = 0;
reg  [1:0] wr_slot_r = 0;
reg  [9:0] wr_word_r = 0;
reg [63:0] wr_data_r = 0;

assign need      = need_r;
assign rdy       = rdy_r;
assign slot_t    = slot_t_r;
assign slot_b    = slot_b_r;
assign poff_t    = poff_t_r;
assign poff_b    = poff_b_r;
assign fy        = fy_r;
assign ddr_addr  = addr_r;
assign ddr_burst = burst_r;
assign ddr_rd    = rd_r;
assign wr_en     = wr_en_r;
assign wr_slot   = wr_slot_r;
assign wr_word   = wr_word_r;
assign wr_data   = wr_data_r;

// bilinear and nearest source lines of a vertical position
function [11:0] clamp0;
	input [31:0] acc;
	input [11:0] n;
	begin
		if(acc[31])                             clamp0 = 12'd0;
		else if(acc[31:16] >= {4'd0, n - 1'd1}) clamp0 = n - 1'd1;
		else                                    clamp0 = acc[27:16];
	end
endfunction

function [11:0] clamp1;
	input [31:0] acc;
	input [11:0] n;
	begin
		if(acc[31])                             clamp1 = 12'd0;
		else if(acc[31:16] >= {4'd0, n - 1'd1}) clamp1 = n - 1'd1;
		else                                    clamp1 = acc[27:16] + 1'd1;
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

// slots
reg [11:0] sl_tag[0:3];   // the source line held
reg [11:0] sl_u[0:3];     // the last output line that needs it
reg  [3:0] sl_v = 0;      // tag valid: every burst of the line issued
reg  [3:0] sl_a = 0;      // allocated since the frame started (sl_u valid)
reg  [3:0] sl_cnt[0:3];   // bursts in flight
reg  [2:0] sl_m[0:3];     // pixel offset of the line start in its first word

initial begin : cnt_init
	integer i;
	for(i = 0; i < 4; i = i + 1) sl_cnt[i] = 0;
end

// {found, slot} of a source line
function [2:0] find;
	input [11:0] line;
	integer s;
	begin
		find = 0;
		for(s = 3; s >= 0; s = s - 1)
			if(sl_v[s] && sl_tag[s] == line) find = {1'b1, s[1:0]};
	end
endfunction

////////////////////////////  display side  ////////////////////////////

// line Ld's vertical DDA; Ld inside the layer (registered: Ld changes at
// line_adv, at least two clocks before it is used)
reg [31:0] da = 0;
reg        dr = 0;
always @(posedge clk) dr <= in_rng(Ld, dst_y, dst_ye);

// 1: its source lines; 2: their slots; 3: the line's state
reg [11:0] nt, nb;
reg  [7:0] nfy;
reg  [2:0] ft = 0, fb = 0;
reg  [7:0] ffy;
always @(posedge clk) begin
	nt     <= clamp0(da, src_h);
	nb     <= bil ? clamp1(da, src_h) : clamp0(da, src_h);
	nfy    <= bil ? da[15:8] : 8'd0;
	ft     <= find(nt);
	fb     <= find(nb);
	ffy    <= nfy;
	need_r   <= en && dr;
	rdy_r    <= !(en && dr) || (ft[2] && !sl_cnt[ft[1:0]] && fb[2] && !sl_cnt[fb[1:0]]);
	slot_t_r <= ft[1:0];
	slot_b_r <= fb[1:0];
	poff_t_r <= sl_m[ft[1:0]];
	poff_b_r <= sl_m[fb[1:0]];
	fy_r     <= ffy;
end

////////////////////////////  fetch side  ////////////////////////////

// line P, its vertical DDA, and the decisions registered from them (P
// changes in F_NEXT and F_WAIT, which then wait a clock)
reg [11:0] P = 0;
reg [31:0] fa = 0;
reg        p_in, p_rows, f_behind, f_more, f_room;
reg [11:0] p_top, p_bot;
always @(posedge clk) begin
	p_rows   <= in_rng(P, dst_y, dst_ye);
	p_in     <= en && in_rng(P, dst_y, dst_ye);
	f_behind <= P < Ld && Ld <= H;
	f_more   <= P < H;
	f_room   <= {1'b0, P} < {1'b0, Ld} + 13'd4;
	// the layer's lines are about to come late: the rasterizer's
	// commands wait (mst_rast_arb's b_stop)
	tight    <= st != F_STOP && en && P < H && Ld < H && {1'b0, P} < {1'b0, Ld} + 13'd2;
	p_top    <= clamp0(fa, src_h);
	p_bot    <= bil ? clamp1(fa, src_h) : clamp0(fa, src_h);
end

// which slots are free (registered: the fetcher changes them at least
// three clocks before its next decision, the display only frees more)
reg [3:0] sl_free = 4'hF;
always @(posedge clk) begin : slfree
	integer i;
	for(i = 0; i < 4; i = i + 1) sl_free[i] <= !sl_a[i] || sl_u[i] < Ld;
end

// job j of line P (0 the top line, 1 the bottom one, bilinear only): the
// line, then whether it is in a slot already (kept for line P), needs a
// free slot, or waits for one
reg        j = 0;
reg [11:0] jq_line;
reg        jq_in;
always @(posedge clk) begin
	jq_line <= j ? p_bot : p_top;
	jq_in   <= p_in;
end

reg        jr_need, jr_wait, jr_mark;
reg [11:0] jr_line;
reg  [1:0] jr_slot;
always @(posedge clk) begin : jobs
	reg [2:0] hit;
	reg       fr;
	reg [1:0] fs;
	integer   s;

	hit = find(jq_line);
	fr  = 0;
	fs  = 0;
	for(s = 3; s >= 0; s = s - 1)
		if(sl_free[s]) begin
			fr = 1;
			fs = s[1:0];
		end
	jr_need <= jq_in && !hit[2];
	jr_wait <= jq_in && !hit[2] && !fr;
	jr_mark <= jq_in && hit[2];
	jr_line <= jq_line;
	jr_slot <= hit[2] ? hit[1:0] : fs;
end

// read FIFO: one entry per burst in flight
reg  [1:0] ff_slot[0:7];
reg  [9:0] ff_word[0:7];
reg  [6:0] ff_beats[0:7];
reg  [2:0] ff_w = 0, ff_r = 0;
reg  [3:0] ff_n = 0;

localparam F_STOP   = 3'd0,
           F_WAIT   = 3'd1,
           F_SEL    = 3'd2,
           F_MUL    = 3'd3,
           F_ADDR   = 3'd4,
           F_ADDR2  = 3'd5,
           F_ISSUE  = 3'd6,
           F_NEXT   = 3'd7;

reg  [2:0] st = F_STOP;
reg  [1:0] fsel_wait = 0;
reg        settle = 0;
reg  [6:0] thr = 0;
reg [11:0] j_line;
reg  [1:0] j_slot;
reg [27:0] j_prod;
reg [31:0] j_a;
reg [28:0] j_addr;
reg [10:0] j_left;
reg  [9:0] j_word;

assign idle = (st == F_STOP) && !rd_r && !ff_n;

wire h_pop = ddr_dout_ready && (ff_beats[ff_r] == 7'd1);

always @(posedge clk) begin : ctl
	reg push;
	integer i;

	push = 0;

	// read data into the slots
	wr_en_r   <= 0;
	wr_data_r <= ddr_dout;
	if(ddr_dout_ready) begin
		wr_en_r   <= 1;
		wr_slot_r <= ff_slot[ff_r];
		wr_word_r <= ff_word[ff_r];
		ff_word[ff_r]  <= ff_word[ff_r] + 1'd1;
		ff_beats[ff_r] <= ff_beats[ff_r] - 1'd1;
		if(h_pop) ff_r <= ff_r + 1'd1;
	end

	// the display's DDA
	if(line_adv && dr) da <= da + step_y;

	if(thr) thr <= thr - 1'd1;

	case(st)
		F_STOP: ;

		F_WAIT:
			if(abort) st <= F_STOP;
			else if(settle) settle <= 0;
			else if(f_behind) begin
				// behind the display: its lines are shown (or missed) already
				P      <= Ld;
				fa     <= da;
				settle <= 1;
			end
			else if(f_more && f_room) begin
				j         <= 0;
				fsel_wait <= 2'd2;
				st        <= F_SEL;
			end

		// jr_* are two registered stages from j: wait two clocks for them
		F_SEL:
			if(fsel_wait) fsel_wait <= fsel_wait - 1'd1;
			else if(jr_wait) begin
				// no free slot until the display moves on; give up the
				// frame at the vertical sync
				if(abort) st <= F_STOP;
			end
			else begin
				if(jr_mark) sl_u[jr_slot] <= P;
				j_line <= jr_line;
				j_slot <= jr_slot;
				st     <= jr_need ? F_MUL : F_NEXT;
			end

		F_MUL: begin
			j_prod <= j_line * stride;
			st     <= F_ADDR;
		end

		F_ADDR: begin
			j_a <= base + {4'd0, j_prod};
			st  <= F_ADDR2;
		end

		F_ADDR2: begin : faddr
			reg [14:0] lb;
			reg [11:0] nw;
			lb = {1'b0, bytes} + {12'd0, j_a[2:0]} + 15'd7;
			nw = lb[14:3];
			j_addr <= j_a[31:3];
			j_left <= (nw > 12'd1024) ? 11'd1024 : nw[10:0];
			j_word <= 0;
			sl_m[j_slot]   <= b32 ? {2'b00, j_a[2]} : {1'b0, j_a[2:1]};
			// the slot's old line is not needed any more
			sl_a[j_slot]   <= 1;
			sl_v[j_slot]   <= 0;
			sl_tag[j_slot] <= j_line;
			sl_u[j_slot]   <= P;
			st <= F_ISSUE;
		end

		F_ISSUE:
			if(!rd_r) begin
				if(!j_left) begin
					// all bursts counted: the line is ready once they have landed
					sl_v[j_slot] <= 1;
					st <= F_NEXT;
				end
				else if(ff_n < INFLIGHT[3:0] && !thr && pace_ok) begin
					addr_r    <= j_addr;
					burst_r   <= (j_left > BURST) ? BURST[7:0] : j_left[7:0];
					rd_r      <= 1;
					// the next burst no earlier than 1.25 clocks per beat
					// from now: at most 853 MB/s on the port
					thr       <= (j_left > BURST) ? 7'd80 : j_left[6:0] + {2'b00, j_left[6:2]};
				end
			end
			else if(!ddr_busy) begin
				rd_r <= 0;
				ff_slot[ff_w]  <= j_slot;
				ff_word[ff_w]  <= j_word;
				ff_beats[ff_w] <= burst_r[6:0];
				ff_w <= ff_w + 1'd1;
				push = 1;
				j_addr <= j_addr + burst_r;
				j_word <= j_word + burst_r;
				j_left <= j_left - burst_r;
			end

		default: // F_NEXT
			if(!j && bil && !abort) begin
				j         <= 1;
				fsel_wait <= 2'd2;
				st        <= F_SEL;
			end
			else begin
				if(p_rows) fa <= fa + step_y;
				P      <= P + 1'd1;
				settle <= 1;
				st     <= abort ? F_STOP : F_WAIT;
			end
	endcase

	// a new frame (the compositor waited for idle)
	if(start) begin
		P      <= 0;
		fa     <= offs_y;
		da     <= offs_y;
		sl_v   <= 0;
		sl_a   <= 0;
		settle <= 1;
		st     <= F_WAIT;
	end

	// FIFO and slot counters
	ff_n <= ff_n + (push ? 4'd1 : 4'd0) - (h_pop ? 4'd1 : 4'd0);
	for(i = 0; i < 4; i = i + 1)
		sl_cnt[i] <= sl_cnt[i] + ((push && j_slot == i) ? 4'd1 : 4'd0)
		                       - ((h_pop && ff_slot[ff_r] == i) ? 4'd1 : 4'd0);
end

endmodule
