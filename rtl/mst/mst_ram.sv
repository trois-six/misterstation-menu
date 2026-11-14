// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: simple dual-port RAM (one write port, one read
// port, each with its own clock), registered read address, one cycle read
// latency. Infers M10K blocks in Quartus.
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_ram #(
	parameter AW = 10,
	parameter DW = 64
)
(
	input               wclk,
	input               we,
	input      [AW-1:0] waddr,
	input      [DW-1:0] wdata,

	input               rclk,
	input      [AW-1:0] raddr,
	output reg [DW-1:0] q
);

(* ramstyle = "no_rw_check, M10K" *) reg [DW-1:0] mem[0:(1<<AW)-1];

always @(posedge wclk) if(we) mem[waddr] <= wdata;
always @(posedge rclk) q <= mem[raddr];

endmodule
