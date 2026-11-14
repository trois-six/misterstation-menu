// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: sequential unsigned divider (restoring, one
// quotient bit per clock). quot = floor(num / den); den = 0 gives all ones.
//
// Copyright (C) 2026 MiSTerStation contributors

module mst_div #(
	parameter NW = 28,
	parameter DW = 12
)
(
	input               clk,
	input               start,
	input      [NW-1:0] num,
	input      [DW-1:0] den,
	output reg          busy = 0,
	output reg [NW-1:0] quot
);

reg [DW:0]   rem;
reg [NW-1:0] n;
reg [DW-1:0] d;
reg  [5:0]   cnt;

wire [DW:0] trial = {rem[DW-1:0], n[NW-1]} - {1'b0, d};

always @(posedge clk) begin
	if(start) begin
		busy <= 1;
		rem  <= 0;
		n    <= num;
		d    <= den;
		cnt  <= NW[5:0];
	end
	else if(busy) begin
		if(trial[DW]) begin
			rem <= {rem[DW-1:0], n[NW-1]};
			quot <= {quot[NW-2:0], 1'b0};
		end
		else begin
			rem <= trial;
			quot <= {quot[NW-2:0], 1'b1};
		end
		n   <= {n[NW-2:0], 1'b0};
		cnt <= cnt - 1'd1;
		if(cnt == 1) busy <= 0;
	end
end

endmodule
