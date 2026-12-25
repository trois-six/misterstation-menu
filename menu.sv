//============================================================================
//
//  Menu for MiSTer.
//  Copyright (C) 2017-2020 Sorgelig
//
//  MiSTerStation menu: the layer compositor in place of the background
//  generator and of the console output.
//  Copyright (C) 2026 MiSTerStation contributors
//
//
//  This program is free software; you can redistribute it and/or modify it
//  under the terms of the GNU General Public License as published by the Free
//  Software Foundation; either version 2 of the License, or (at your option)
//  any later version.
//
//  This program is distributed in the hope that it will be useful, but WITHOUT
//  ANY WARRANTY; without even the implied warranty of MERCHANTABILITY or
//  FITNESS FOR A PARTICULAR PURPOSE.  See the GNU General Public License for
//  more details.
//
//  You should have received a copy of the GNU General Public License along
//  with this program; if not, write to the Free Software Foundation, Inc.,
//  51 Franklin Street, Fifth Floor, Boston, MA 02110-1301 USA.
//
//============================================================================

module emu
(
	`include "sys/emu_ports.vh"
);

assign ADC_BUS  = 'Z;
assign {UART_RTS, UART_DTR} = 0;
assign {SD_SCK, SD_MOSI, SD_CS} = 'Z;

assign DDRAM_CLK = clk_mem;
assign CE_PIXEL  = ce_pix;

assign VGA_SL = 0;
assign VGA_F1 = 0;
assign VIDEO_ARX = 0;
assign VIDEO_ARY = 0;
assign VGA_SCALER= 0;
assign VGA_DISABLE = 0;

assign AUDIO_MIX = 0;
assign HDMI_FREEZE = 0;
assign HDMI_BLACKOUT = 0;
assign HDMI_BOB_DEINT = 0;

assign LED_DISK = 0;
assign LED_POWER[1]= 1;
assign BUTTONS = 0;

reg  [26:0] act_cnt;
always @(posedge clk_sys) act_cnt <= act_cnt + 1'd1; 
assign LED_USER    = FB ? led[0] : act_cnt[26]  ? act_cnt[25:18]  > act_cnt[7:0]  : act_cnt[25:18]  <= act_cnt[7:0];

wire [26:0] act_cnt2 = {~act_cnt[26],act_cnt[25:0]};
assign LED_POWER[0]= FB ? led[2] : act_cnt2[26] ? act_cnt2[25:18] > act_cnt2[7:0] : act_cnt2[25:18] <= act_cnt2[7:0];


`include "build_id.v" 
localparam CONF_STR = {
	"MENU;UART31250,MIDI;",
	"-  ;",
	"V,v",`BUILD_DATE 
};

wire forced_scandoubler;
wire [31:0] status;

hps_io #(.CONF_STR(CONF_STR)) hps_io
(
	.clk_sys(clk_sys),
	.HPS_BUS(HPS_BUS),
	.forced_scandoubler(forced_scandoubler),
	.status(status),
	.status_menumask(cfg)
);

////////////////////   CLOCKS   ///////////////////
// clk_sys (and CLK_VIDEO, the same clock) 100 MHz as in the official menu; clk_mem
// 133.33 MHz: the compositor's memory side and the DDRAM port.
wire locked, clk_sys, clk_mem;
pll pll
(
	.refclk(CLK_50M),
	.rst(0),
	.outclk_0(clk_sys),
	.outclk_1(clk_mem),
	.locked(locked)
);

assign CLK_VIDEO = clk_sys;

/////////////////////   SDRAM   ///////////////////
//
// Helper functionality:
//    SDRAM and DDR3 RAM are cleared when this core is loaded.
//    some cores behave incorrectly if started with non-clean RAM.
//
// The official menu clears them while it runs (one write every 32 clocks,
// paused while Main shows the framebuffer, which MiSTerStation shows all
// the time); here each is cleared once, at full speed, from the core's
// load: the SDRAM's first 32 MiB after the size probe (about 1.7 s), the
// DDR3 from 0x24000000 to 0x3FFFFFFF (about 0.55 s). Nothing waits for
// them; the status block reports when they are done.

sdram sdr
(
	.*,
	.init(~locked),
	.clk(clk_sys),
	.addr(sdram_addr),
	.wtbt(3),
	.dout(sdram_dout),
	.din(sdram_din),
	.rd(sdram_rd),
	.we(sdram_we),
	.ready(sdram_ready)
);

wire [26:0] sdram_addr;
wire        sdram_ready;
wire [15:0] sdram_dout;
wire [15:0] sdram_din;
wire        sdram_we;
wire        sdram_rd;
wire [15:0] cfg;
wire        sdram_clr_done;

// the official menu's size probe (status_menumask), then the clear
mst_sdram_clear sdram_clear
(
	.clk(clk_sys),
	.reset(RESET),
	.cfg(cfg),
	.done(sdram_clr_done),
	.sdram_addr(sdram_addr),
	.sdram_din(sdram_din),
	.sdram_we(sdram_we),
	.sdram_rd(sdram_rd),
	.sdram_dout(sdram_dout),
	.sdram_ready(sdram_ready)
);

/////////////////////   DDR3   ///////////////////
//
// The DDR3 clear runs at clk_mem and shares the DDRAM port with the
// compositor, which has priority. The core's reset is synchronized as the
// framework's f2sdram_safe_terminator synchronizes it (two registers).

reg  [1:0] rst_v = 2'b11, sclr_v = 0;
always @(posedge clk_mem) begin
	rst_v  <= {rst_v[0], RESET};
	sclr_v <= {sclr_v[0], sdram_clr_done};
end

wire        ddr_clr_done;
wire [31:0] ddr_clr_cycles;
wire [28:0] clr_addr;
wire  [7:0] clr_burst, clr_be;
wire [63:0] clr_din;
wire        clr_we, clr_busy;

mst_ddr_clear ddr_clear
(
	.clk(clk_mem),
	.hold(rst_v[1]),
	.done(ddr_clr_done),
	.cycles(ddr_clr_cycles),
	.ddr_addr(clr_addr),
	.ddr_burst(clr_burst),
	.ddr_we(clr_we),
	.ddr_din(clr_din),
	.ddr_be(clr_be),
	.ddr_busy(clr_busy)
);

// the ports as the masters below share them, before the rasterizer's
// arbiters (p1, p2), and the rasterizer's side (r1, r2)
wire [28:0] p1_addr, p2_addr, r1_addr, r2_addr;
wire  [7:0] p1_burst, p1_be, p2_burst, r1_burst, r1_be, r2_burst;
wire [63:0] p1_din, r1_din;
wire        p1_rd, p1_we, p1_busy, p1_dout_ready, p2_rd, p2_busy, p2_dout_ready;
wire        r1_rd, r1_we, r1_busy, r1_dout_ready, r2_rd, r2_busy, r2_dout_ready;
wire [28:0] q1_addr, q2_addr;
wire  [7:0] q1_burst, q1_be, q2_burst;
wire [63:0] q1_din, q1_dout, q2_dout, x1_dout, x2_dout;
wire        q1_rd, q1_we, q1_busy, q1_dout_ready, q2_rd, q2_busy, q2_dout_ready;

wire [28:0] cmp_addr;
wire  [7:0] cmp_burst, cmp_be;
wire [63:0] cmp_din;
wire        cmp_rd, cmp_we, cmp_busy;

mst_ddr_arb ddr_arb
(
	.clk(clk_mem),

	.a_addr(cmp_addr), .a_burst(cmp_burst), .a_rd(cmp_rd), .a_we(cmp_we), .a_din(cmp_din), .a_be(cmp_be), .a_busy(cmp_busy),
	.b_addr(clr_addr), .b_burst(clr_burst), .b_rd(1'b0), .b_we(clr_we), .b_din(clr_din), .b_be(clr_be), .b_busy(clr_busy),

	.ddr_addr(p1_addr), .ddr_burst(p1_burst), .ddr_rd(p1_rd), .ddr_we(p1_we),
	.ddr_din(p1_din), .ddr_be(p1_be), .ddr_busy(p1_busy), .ddr_dout_ready(p1_dout_ready)
);

// The second port (ram2): ALSA's reads first, the compositor's picture
// layers (the background, layer 2) with the rest. sys gives the port the core's memory
// clock (DDRAM_CLK).

wire [28:0] bg_addr;
wire  [7:0] bg_burst;
wire        bg_rd, bg_busy, bg_dout_ready;

mst_ram2_arb ram2_arb
(
	.clk(clk_mem),

	.clk_aud(CLK_AUDIO), .alsa_addr(ALSA_ADDR), .alsa_req(ALSA_REQ), .alsa_data(ALSA_DATA), .alsa_ready(ALSA_READY),

	.b_addr(bg_addr), .b_burst(bg_burst), .b_rd(bg_rd), .b_busy(bg_busy), .b_dout_ready(bg_dout_ready),

	.ddr_addr(p2_addr), .ddr_burst(p2_burst), .ddr_rd(p2_rd), .ddr_busy(p2_busy),
	.ddr_dout(x2_dout), .ddr_dout_ready(p2_dout_ready)
);

// The rasterizer (docs/rasterizer.md) takes what the
// port's masters above leave on each port (mst_rast_arb): they see their
// own read data only, exactly as without it.

wire  [7:0] r_pace;               // the rasterizer's rate cap on both ports
wire        c_tight1, c_tight2;     // a port's scanout is short of lines (the rasterizer waits)

mst_rast_arb rast_arb1
(
	.clk(clk_mem),
	.a_addr(p1_addr), .a_burst(p1_burst), .a_rd(p1_rd), .a_we(p1_we), .a_din(p1_din), .a_be(p1_be),
	.a_busy(p1_busy), .a_dout_ready(p1_dout_ready),
	.b_addr(r1_addr), .b_burst(r1_burst), .b_rd(r1_rd), .b_we(r1_we), .b_din(r1_din), .b_be(r1_be),
	.b_busy(r1_busy), .b_dout_ready(r1_dout_ready), .dout(x1_dout), .b_pace(r_pace), .b_stop(c_tight1),
	.ddr_addr(q1_addr), .ddr_burst(q1_burst), .ddr_rd(q1_rd), .ddr_we(q1_we), .ddr_din(q1_din),
	.ddr_be(q1_be), .ddr_busy(q1_busy), .ddr_dout(q1_dout), .ddr_dout_ready(q1_dout_ready)
);

wire        r2_we_unused;
wire [63:0] r2_din_unused;
wire  [7:0] r2_be_unused;

mst_rast_arb #(.A_MAX(7)) rast_arb2   // (A: the background's and layer 2's 3 bursts each, ALSA's one)
(
	.clk(clk_mem),
	.a_addr(p2_addr), .a_burst(p2_burst), .a_rd(p2_rd), .a_we(1'b0), .a_din(64'd0), .a_be(8'hFF),
	.a_busy(p2_busy), .a_dout_ready(p2_dout_ready),
	.b_addr(r2_addr), .b_burst(r2_burst), .b_rd(r2_rd), .b_we(1'b0), .b_din(64'd0), .b_be(8'hFF),
	.b_busy(r2_busy), .b_dout_ready(r2_dout_ready), .dout(x2_dout), .b_pace(r_pace), .b_stop(c_tight2),
	.ddr_addr(q2_addr), .ddr_burst(q2_burst), .ddr_rd(q2_rd), .ddr_we(r2_we_unused), .ddr_din(r2_din_unused),
	.ddr_be(r2_be_unused), .ddr_busy(q2_busy), .ddr_dout(q2_dout), .ddr_dout_ready(q2_dout_ready)
);

// A register stage on each port (mst_port_reg): the HPS interface's busy
// and read data reach the masters a clock later, through registers.

mst_port_reg port1
(
	.clk(clk_mem),
	.m_addr(q1_addr), .m_burst(q1_burst), .m_rd(q1_rd), .m_we(q1_we), .m_din(q1_din), .m_be(q1_be),
	.m_busy(q1_busy), .m_dout(q1_dout), .m_dout_ready(q1_dout_ready),
	.ddr_addr(DDRAM_ADDR), .ddr_burst(DDRAM_BURSTCNT), .ddr_rd(DDRAM_RD), .ddr_we(DDRAM_WE), .ddr_din(DDRAM_DIN),
	.ddr_be(DDRAM_BE), .ddr_busy(DDRAM_BUSY), .ddr_dout(DDRAM_DOUT), .ddr_dout_ready(DDRAM_DOUT_READY)
);

wire        q2_we_unused;
wire [63:0] q2_din_unused;
wire  [7:0] q2_be_unused;

mst_port_reg port2
(
	.clk(clk_mem),
	.m_addr(q2_addr), .m_burst(q2_burst), .m_rd(q2_rd), .m_we(1'b0), .m_din(64'd0), .m_be(8'hFF),
	.m_busy(q2_busy), .m_dout(q2_dout), .m_dout_ready(q2_dout_ready),
	.ddr_addr(DDRAM2_ADDR), .ddr_burst(DDRAM2_BURSTCNT), .ddr_rd(DDRAM2_RD), .ddr_we(q2_we_unused), .ddr_din(q2_din_unused),
	.ddr_be(q2_be_unused), .ddr_busy(DDRAM2_BUSY), .ddr_dout(DDRAM2_DOUT), .ddr_dout_ready(DDRAM2_DOUT_READY)
);

wire r_active;

mst_raster raster
(
	.clk(clk_mem), .reset(rst_v[1]), .clr_done(ddr_clr_done),
	.m1_addr(r1_addr), .m1_burst(r1_burst), .m1_rd(r1_rd), .m1_we(r1_we), .m1_din(r1_din), .m1_be(r1_be),
	.m1_busy(r1_busy), .m1_dout(x1_dout), .m1_dout_ready(r1_dout_ready),
	.m2_addr(r2_addr), .m2_burst(r2_burst), .m2_rd(r2_rd),
	.m2_busy(r2_busy), .m2_dout(x2_dout), .m2_dout_ready(r2_dout_ready),
	.active(r_active), .pace(r_pace)
);

////////////////////////////  MT32pi  ////////////////////////////////// 

//
// Pin | USB Name | Signal
// ----+----------+--------------
// 0   | D+       | I/O I2C_SDA / RX (midi in)
// 1   | D-       | O   TX (midi out)
// 2   | TX-      | I   I2S_WS (1 == right)
// 3   | GND_d    | I   I2C_SCL
// 4   | RX+      | I   I2S_BCLK
// 5   | RX-      | I   I2S_DAT
// 6   | TX+      | -   none
//

reg [15:0] mt32_i2s_r, mt32_i2s_l;
wire midi_rx;

assign AUDIO_L = mt32_i2s_l;
assign AUDIO_R = mt32_i2s_r;
assign AUDIO_S = 1;

assign USER_OUT[0]   = 1;
assign USER_OUT[1]   = UART_RXD;
assign USER_OUT[6:2] = '1;
assign UART_TXD      = midi_rx;


//
// crossed/straight cable selection
//

generate
genvar i;
for(i = 0; i<2; i++) begin : clk_rate
	wire clk_in = i ? USER_IN[6] : USER_IN[4];
	reg [4:0] cnt;
	always @(posedge CLK_AUDIO) begin : clkr
		reg       clk_sr, clk, old_clk;
		reg [4:0] cnt_tmp;

		clk_sr <= clk_in;
		if (clk_sr == clk_in) clk <= clk_sr;

		if(~&cnt_tmp) cnt_tmp <= cnt_tmp + 1'd1;
		else cnt <= '1;

		old_clk <= clk;
		if(~old_clk & clk) begin
			cnt <= cnt_tmp;
			cnt_tmp <= 0;
		end
	end
end

reg crossed;
always @(posedge CLK_AUDIO) crossed <= (clk_rate[0].cnt <= clk_rate[1].cnt);
endgenerate

wire   i2s_ws   = crossed ? USER_IN[2] : USER_IN[5];
wire   i2s_data = crossed ? USER_IN[5] : USER_IN[2];
wire   i2s_bclk = crossed ? USER_IN[4] : USER_IN[6];
assign midi_rx  = crossed ? USER_IN[6] : USER_IN[4];

always @(posedge CLK_AUDIO) begin : i2s_proc
	reg [15:0] i2s_buf = 0;
	reg  [4:0] i2s_cnt = 0;
	reg        clk_sr;
	reg        i2s_clk = 0;
	reg        old_clk, old_ws;
	reg        i2s_next = 0;

	// Debounce clock
	clk_sr <= i2s_bclk;
	if (clk_sr == i2s_bclk) i2s_clk <= clk_sr;

	// Latch data and ws on rising edge
	old_clk <= i2s_clk;
	if (i2s_clk && ~old_clk) begin

		if (~i2s_cnt[4]) begin
			i2s_cnt <= i2s_cnt + 1'd1;
			i2s_buf[~i2s_cnt[3:0]] <= i2s_data;
		end

		// Word Select will change 1 clock before the new word starts
		old_ws <= i2s_ws;
		if (old_ws != i2s_ws) i2s_next <= 1;
	end

	if (i2s_next) begin
		i2s_next <= 0;
		i2s_cnt <= 0;
		i2s_buf <= 0;

		if (i2s_ws) mt32_i2s_l <= i2s_buf;
		else        mt32_i2s_r <= i2s_buf;
	end
	
	if (RESET) begin
		i2s_buf    <= 0;
		mt32_i2s_l <= 0;
		mt32_i2s_r <= 0;
	end
end

/////////////////////   VIDEO   ///////////////////

localparam lfsr_n = 63;

wire PAL = status[4];
wire FB  = status[5];
wire [2:0] led = status[8:6];

reg   [9:0] hc;
reg   [9:0] vc;
reg   [9:0] vvc;

reg  [lfsr_n:0] rnd_reg;
wire [lfsr_n:0] rnd;

wire  [5:0] rnd_c = {rnd_reg[0],rnd_reg[1],rnd_reg[2],rnd_reg[2],rnd_reg[2],rnd_reg[2]};

lfsr #(lfsr_n) random(rnd);

reg [2:0] ce_cnt;

always @(posedge CLK_VIDEO) begin
	ce_cnt <= ce_cnt + 1'd1;
	ce_pix <= forced_scandoubler ? ~|ce_cnt[1:0] : ~|ce_cnt;

	if(ce_pix) begin
		if(hc == (PAL ? 799 : 793)) begin
			hc <= 0;
			if(vc == (PAL ? (forced_scandoubler ? 623 : 311) : (forced_scandoubler ? 523 : 261))) begin 
				vc <= 0;
				vvc <= vvc + 9'd6;
			end else begin
				vc <= vc + 1'd1;
			end
		end else begin
			hc <= hc + 1'd1;
		end

		rnd_reg <= rnd;
	end
end

reg HBlank;
reg HSync;
reg VBlank;
reg VSync;

reg ce_pix;
always @(posedge CLK_VIDEO) begin
	if (hc == 640) HBlank <= 1;
		else if (hc == 0) HBlank <= 0;

	if (hc == 672) begin
		HSync <= 1;

		if(PAL) begin
			if(vc == (forced_scandoubler ? 582 : 291)) VSync <= 1;
				else if (vc == (forced_scandoubler ? 588 : 294)) VSync <= 0;

			if(vc == (forced_scandoubler ? 576 : 288)) VBlank <= 1;
				else if (vc == 0) VBlank <= 0;
		end
		else begin
			if(vc == (forced_scandoubler ? 486 : 243)) VSync <= 1;
				else if (vc == (forced_scandoubler ? 492 : 246)) VSync <= 0;

			if(vc == (forced_scandoubler ? 480 : 240)) VBlank <= 1;
				else if (vc == 0) VBlank <= 0;
		end
	end
	
	if (hc == 736) HSync <= 0;
end

reg  [7:0] cos_out;
wire [5:0] cos_g = cos_out[7:3]+6'd32;
cos cos(vvc + {vc>>forced_scandoubler, 2'b00}, cos_out);

wire [7:0] comp_v = (cos_g >= rnd_c) ? {cos_g - rnd_c, 2'b00} : 8'd0;

// The official menu's video: its noise. The Linux console on the analog
// output (console_out, fb_terminal=2) is not kept: the compositor reads
// Main's framebuffer at the HDMI output instead.

reg [2:0] sync;
always @(posedge CLK_VIDEO) sync <= {~(HBlank | VBlank), HSync, VSync};

assign VGA_DE  = sync[2];
assign VGA_HS  = sync[1];
assign VGA_VS  = sync[0];
assign VGA_R   = comp_v;
assign VGA_G   = comp_v;
assign VGA_B   = comp_v;

/////////////////////   COMPOSITOR   ///////////////////

mst_compositor compositor
(
	.clk(clk_mem),
	.clk_px(HDMI_CLK),

	.lfb_en(LFB_EN),
	.lfb_fmt(LFB_FMT),
	.lfb_base(LFB_BASE),
	.lfb_w(LFB_WIDTH),
	.lfb_h(LFB_HEIGHT),
	.lfb_stride(LFB_STRIDE),
	.lfb_hmin(LFB_HMIN),
	.lfb_hmax(LFB_HMAX),
	.lfb_vmin(LFB_VMIN),
	.lfb_vmax(LFB_VMAX),
	.fb_shown(FB),
	.clr_done({sclr_v[1], ddr_clr_done}),
	.clr_cycles(ddr_clr_cycles),
	.rast_busy(r_active),
	.tight1(c_tight1),
	.tight2(c_tight2),

	.ddr_addr(cmp_addr),
	.ddr_burst(cmp_burst),
	.ddr_rd(cmp_rd),
	.ddr_we(cmp_we),
	.ddr_din(cmp_din),
	.ddr_be(cmp_be),
	.ddr_busy(cmp_busy),
	.ddr_dout(x1_dout),
	.ddr_dout_ready(p1_dout_ready),

	.ddr2_addr(bg_addr),
	.ddr2_burst(bg_burst),
	.ddr2_rd(bg_rd),
	.ddr2_busy(bg_busy),
	.ddr2_dout(x2_dout),
	.ddr2_dout_ready(bg_dout_ready),

	.i_rgb(HDMI_I_DATA),
	.i_de(HDMI_I_DE),
	.i_hs(HDMI_I_HS),
	.i_vs(HDMI_I_VS),
	.i_brd(HDMI_I_BRD),

	.o_rgb(HDMI_O_DATA),
	.o_de(HDMI_O_DE),
	.o_hs(HDMI_O_HS),
	.o_vs(HDMI_O_VS),
	.o_brd(HDMI_O_BRD)
);

endmodule
