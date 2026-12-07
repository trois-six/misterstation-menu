// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: a register stage between the core's masters and
// an f2sdram port (Avalon, waitrequest = busy). The HPS interface's busy
// and read data reach the masters' state machines a clock later, through
// registers: with the rasterizer beside layer 2 (92 % of the M10K blocks)
// the paths from the port's busy and read data into the compositor's
// fetcher no longer met clk_mem.
//
//   * commands (a read, or a beat of a write burst) go through a FIFO of
//     two: the masters' busy is a register, set when the FIFO will be full,
//     so a write burst still streams a beat a clock; the port sees the
//     FIFO's head until it accepts it (a command is never withdrawn, a
//     burst never split: the order is kept);
//   * read data comes a clock later, in order.
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_port_reg
(
	input             clk,

	// the masters' side
	input      [28:0] m_addr,
	input       [7:0] m_burst,
	input             m_rd,
	input             m_we,
	input      [63:0] m_din,
	input       [7:0] m_be,
	output reg        m_busy = 0,
	output reg [63:0] m_dout = 0,
	output reg        m_dout_ready = 0,

	// the port
	output     [28:0] ddr_addr,
	output      [7:0] ddr_burst,
	output            ddr_rd,
	output            ddr_we,
	output     [63:0] ddr_din,
	output      [7:0] ddr_be,
	input             ddr_busy,
	input      [63:0] ddr_dout,
	input             ddr_dout_ready
);

localparam W = 29 + 8 + 1 + 1 + 64 + 8;

(* ramstyle = "logic" *) reg  [W-1:0] f[0:1];   // (two entries: registers, not a RAM block)
reg          f_r = 0, f_w = 0;
reg    [1:0] n = 0;

wire         push = (m_rd | m_we) && !m_busy;
wire         pop  = (n != 2'd0) && !ddr_busy;
wire   [1:0] n_next = n + (push ? 2'd1 : 2'd0) - (pop ? 2'd1 : 2'd0);

assign {ddr_addr, ddr_burst, ddr_rd, ddr_we, ddr_din, ddr_be} = (n != 2'd0) ? f[f_r] : {W{1'b0}};

always @(posedge clk) begin
	// the free entry takes the masters' command each clock the FIFO is not
	// full (its enable a register, not the masters' request); a push
	// keeps it
	if(!m_busy) f[f_w] <= {m_addr, m_burst, m_rd, m_we, m_din, m_be};
	if(push) f_w <= ~f_w;
	if(pop) f_r <= ~f_r;
	n      <= n_next;
	m_busy <= (n_next == 2'd2);

	m_dout       <= ddr_dout;
	m_dout_ready <= ddr_dout_ready;
end

endmodule
