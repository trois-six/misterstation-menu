// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: the SDRAM add-on's size probe and clear, on the
// official menu's rtl/sdram.sv (clk_sys, 100 MHz).
//
// States 0 - 15 are the official menu.sv's size probe, unchanged: test
// values written at 0x4000000, 0x2000000, 0 and 0x1000000 and read back;
// cfg (status_menumask) reports the module type, which Main stores at
// 0x1FFFFF00 for the cores, and cfg[15] when it is known.
//
// The official menu then clears addr[24:0] (the first 32 MiB, whatever the
// module's size) with zeros, one write every 32 clocks, forever, paused
// while Main shows its framebuffer. Here the same 32 MiB are cleared once,
// right after each probe, at the controller's full rate: one 16-bit word
// per request (wtbt = 3), a new request as soon as the controller is ready
// (9 clocks a word, plus the controller's refreshes, which its wrapping
// refresh counter makes frequent: 10.15 clocks a word, 1.70 s for the 16 M
// words), never paused (the SDRAM is the menu core's alone). The
// probe's values at 0 and 0x1000000 are cleared with the rest; those at
// 0x2000000 and 0x4000000 are outside the 32 MiB and stay, as with the
// official menu. done: the clear after the last probe has finished.
//
// The probe (and with it the clear) runs again after each reset of the
// core, as in the official menu.
//
// Copyright (C) 2017-2020 Sorgelig (the probe, from Menu_MiSTer's menu.sv)
// Copyright (C) 2026 MiSTerStation contributors

module mst_sdram_clear
(
	input             clk,
	input             reset,

	output     [15:0] cfg,
	output            done,

	// rtl/sdram.sv
	output reg [26:0] sdram_addr,
	output reg [15:0] sdram_din,
	output reg        sdram_we,
	output reg        sdram_rd,
	input      [15:0] sdram_dout,
	input             sdram_ready
);

// power-up values in the body: Quartus ignores those of "output reg x = 0"
// port declarations under the project's ALLOW_POWER_UP_DONT_CARE
// (mst_ddr_clear.sv)
reg [15:0] cfg_r  = 0;
reg        done_r = 0;
assign cfg  = cfg_r;
assign done = done_r;

reg  [4:0] state = 0;
reg [23:0] waddr = 0;   // word being cleared: byte address {waddr, 1'b0}

always @(posedge clk) begin
	sdram_rd <= 0;
	sdram_we <= 0;

	if(reset) begin
		state <= 0;
		cfg_r <= 0;
		done_r <= 0;
	end
	else begin
		case(state)
			0: if(sdram_ready) begin
					cfg_r <= 0;
					state      <= state+1'd1;
				end
			1: begin
					sdram_addr <= 'h4000000;
					sdram_din  <= 3128;
					sdram_we   <= 1;
					state      <= state+1'd1;
				end
			2: state <= state+1'd1;
			3: if(sdram_ready) begin
					sdram_addr <= 'h2000000;
					sdram_din  <= 2064;
					sdram_we   <= 1;
					state      <= state+1'd1;
				end
			4: state <= state+1'd1;
			5: if(sdram_ready) begin
					sdram_addr <= 'h0000000;
					sdram_din  <= 1032;
					sdram_we   <= 1;
					state      <= state+1'd1;
				end
			6: state <= state+1'd1;
			7: if(sdram_ready) begin
					sdram_addr <= 'h1000000;
					sdram_din  <= 12345;
					sdram_we   <= 1;
					state      <= state+1'd1;
				end
			8: state <= state+1'd1;
			9: if(sdram_ready) begin
					sdram_addr <= 'h4000000;
					sdram_rd   <= 1;
					state      <= state+1'd1;
				end
			10: state <= state+1'd1;
			11: if(sdram_ready) begin
					cfg_r[2]     <= (sdram_dout == 3128);
					sdram_addr <= 'h2000000;
					sdram_rd   <= 1;
					state      <= state+1'd1;
				end
			12: state <= state+1'd1;
			13: if(sdram_ready) begin
					cfg_r[1]     <= (sdram_dout == 2064);
					sdram_addr <= 'h0000000;
					sdram_rd   <= 1;
					state      <= state+1'd1;
				end
			14: state <= state+1'd1;
			15: if(sdram_ready) begin
					cfg_r[0]     <= (sdram_dout == 1032);
					cfg_r[15]    <= 1;
					waddr      <= 0;
					state      <= state+1'd1;
				end

			// the clear: a word per request, the next one as soon as the
			// controller has written the previous one (ready drops the
			// clock after a request, as the probe's wait states allow for)
			16: if(sdram_ready) begin
					sdram_addr <= {2'b00, waddr, 1'b0};
					sdram_din  <= 0;
					sdram_we   <= 1;
					state      <= state+1'd1;
				end
			17: begin
					waddr      <= waddr + 1'd1;
					state      <= &waddr ? 5'd18 : 5'd16;
				end
			18: if(sdram_ready) done_r <= 1;
			default: ;
		endcase
	end
end

endmodule
