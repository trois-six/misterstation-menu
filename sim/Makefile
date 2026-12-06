# MiSTerStation menu core: compositor simulation (Verilator).
#
#   make -C sim          build and run the testbench: the compositor, with
#                        the DDR3 clear and the port arbiter (tb_top.sv)
#   make -C sim lint     Verilator lint of the RTL only (the compositor, the
#                        port arbiters, the clears)
#   make -C sim arb      DDR port arbiter testbench: random Avalon masters,
#                        write bursts (Icarus Verilog)
#   make -C sim clear    the memory clears (Verilator): the DDR3 clear
#                        through the arbiter (the whole range, under load,
#                        with holds), and the SDRAM's size probe and clear
#                        on the official controller (rtl/sdram.sv) against
#                        a model of the module
#   make -C sim raster   the rasterizer (ABI 1.7-draft, P0) behind its port
#                        arbiters, every pixel against the model
#                        (tb_raster_top.sv, tb_raster.cpp; Verilator);
#                        MST_FAST=1 for the throughput scenes on a DDR
#                        without waits
#   make -C sim ascal    DDR load of the Template's scaler in framebuffer
#                        mode, 1920x1080 and 960x540 framebuffers at
#                        1080p60 (GHDL, on a copy of sys/ascal.vhd with
#                        ascal-sim.patch: two expressions wrapped as the
#                        hardware does, which GHDL's range checks reject
#                        at reset)
#
# Every target fails when its testbench fails.
#
# Needs the Debian packages verilator, iverilog and ghdl.

VERILATOR ?= verilator
BUILD     ?= ../build/sim
RTL       := ../rtl/mst
MODEL     := ../model

SRCS := $(RTL)/mst_compositor.sv $(RTL)/mst_rgb_layer.sv $(RTL)/mst_yuv_layer.sv \
        $(RTL)/mst_bilin_plane.sv $(RTL)/mst_blend.sv $(RTL)/mst_div.sv $(RTL)/mst_ram.sv \
        $(RTL)/mst_bg_fetch.sv $(RTL)/mst_bg_layer.sv $(RTL)/mst_sampler.sv \
        $(RTL)/mst_spr_arb.sv $(RTL)/mst_spr_fetch.sv $(RTL)/mst_spr_layer.sv
TB_SRCS := tb_top.sv $(RTL)/mst_ddr_arb.sv $(RTL)/mst_ddr_clear.sv $(RTL)/mst_ram2_arb.sv $(SRCS)

VFLAGS := --cc --exe --build -O3 --x-assign fast --x-initial fast \
          -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-PINCONNECTEMPTY \
          -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-PROCASSINIT \
          --top-module tb_top -Mdir $(BUILD) \
          -CFLAGS "-O2 -I$(abspath $(MODEL))"

# the memory clears' benches (Verilator --binary, timing)
VBIN := $(VERILATOR) --binary --timing -O3 -Wno-fatal -Wno-lint -Wno-style

RSRCS := $(RTL)/mst_raster.sv $(RTL)/mst_rast_pix.sv $(RTL)/mst_rast_fetch.sv $(RTL)/mst_rast_arb.sv $(RTL)/mst_ram.sv
RTOP  := $(RSRCS) $(RTL)/mst_port_reg.sv

.PHONY: run lint arb clear ascal raster clean check-tool

run: $(BUILD)/Vtb_top
	$(BUILD)/Vtb_top

check-tool:
	@command -v $(VERILATOR) >/dev/null || { echo "verilator is not installed (Debian package: verilator)"; exit 1; }

$(BUILD)/Vtb_top: $(TB_SRCS) tb_compositor.cpp $(MODEL)/mst_ref.c $(MODEL)/mst_ref.h $(MODEL)/mst_abi.h | check-tool
	@mkdir -p $(BUILD)
	$(VERILATOR) $(VFLAGS) $(TB_SRCS) tb_compositor.cpp $(abspath $(MODEL))/mst_ref.c -o Vtb_top

raster: $(BUILD)/raster/Vtb_raster_top
	$(BUILD)/raster/Vtb_raster_top

$(BUILD)/raster/Vtb_raster_top: tb_raster_top.sv $(RTOP) tb_raster.cpp $(MODEL)/mst_raster.c $(MODEL)/mst_raster.h $(MODEL)/mst_abi.h | check-tool
	@mkdir -p $(BUILD)/raster
	$(VERILATOR) --cc --exe --build -O3 --x-assign fast --x-initial fast -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL \
		-Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-PROCASSINIT --top-module tb_raster_top -Mdir $(BUILD)/raster \
		-CFLAGS "-O2 -I$(abspath $(MODEL))" tb_raster_top.sv $(RTOP) tb_raster.cpp $(abspath $(MODEL))/mst_raster.c \
		-o Vtb_raster_top

# UNUSEDSIGNAL stays off: what it reports are unused bit slices (the low
# bits of the 16.16 accumulators, sums wider than their result) and the
# background layer's palette port (PAL = 0).
lint: | check-tool
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL \
		-Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-PROCASSINIT --top-module mst_compositor $(SRCS)
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL \
		-Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-PROCASSINIT --top-module mst_raster $(RSRCS)
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -Wno-PROCASSINIT --top-module mst_rast_arb $(RTL)/mst_rast_arb.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -Wno-PROCASSINIT --top-module mst_port_reg $(RTL)/mst_port_reg.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -Wno-PROCASSINIT --top-module mst_ddr_arb $(RTL)/mst_ddr_arb.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -Wno-PROCASSINIT --top-module mst_ram2_arb $(RTL)/mst_ram2_arb.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -Wno-PROCASSINIT --top-module mst_ddr_clear $(RTL)/mst_ddr_clear.sv
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -Wno-PROCASSINIT --top-module mst_sdram_clear $(RTL)/mst_sdram_clear.sv

arb:
	@command -v iverilog >/dev/null || { echo "iverilog is not installed (Debian package: iverilog)"; exit 1; }
	@mkdir -p $(BUILD)
	iverilog -g2012 -o $(BUILD)/tb_ddr_arb tb_ddr_arb.v $(RTL)/mst_ddr_arb.sv
	vvp -n $(BUILD)/tb_ddr_arb | grep -v finish | tee $(BUILD)/tb_ddr_arb.log
	grep -q '^PASSED' $(BUILD)/tb_ddr_arb.log

clear: | check-tool
	@mkdir -p $(BUILD)
	$(VBIN) --top-module tb_ddr_clear -Mdir $(BUILD)/ddr-clear tb_ddr_clear.sv $(RTL)/mst_ddr_clear.sv \
		$(RTL)/mst_ddr_arb.sv -o tb_ddr_clear >/dev/null
	$(BUILD)/ddr-clear/tb_ddr_clear | grep -v -e '^- ' -e finish | tee $(BUILD)/tb_ddr_clear.log
	grep -q '^PASSED' $(BUILD)/tb_ddr_clear.log
	$(VBIN) --top-module tb_sdram_clear -Mdir $(BUILD)/sdram-clear tb_sdram_clear.sv ../rtl/sdram.sv \
		$(RTL)/mst_sdram_clear.sv -o tb_sdram_clear >/dev/null
	$(BUILD)/sdram-clear/tb_sdram_clear | grep -v -e '^- ' -e finish | tee $(BUILD)/tb_sdram_clear.log
	grep -q '^PASSED' $(BUILD)/tb_sdram_clear.log

ascal:
	@command -v ghdl >/dev/null || { echo "ghdl is not installed (Debian package: ghdl)"; exit 1; }
	@mkdir -p $(BUILD)/ghdl
	patch -s -o $(BUILD)/ghdl/ascal_sim.vhd ../sys/ascal.vhd ascal-sim.patch
	cd $(BUILD)/ghdl && ghdl -a --std=08 ascal_sim.vhd $(abspath tb_ascal_load.vhd) && ghdl -e --std=08 tb_ascal_load
	cd $(BUILD)/ghdl && for fb in 1920:1080:8192 960:540:2048; do \
		w=$${fb%%:*}; r=$${fb#*:}; h=$${r%%:*}; per=$${r#*:}; \
		ghdl -r --std=08 tb_ascal_load -gFB_W=$$w -gFB_H=$$h > ascal_$$w.log 2>&1 || { cat ascal_$$w.log; exit 1; }; \
		grep 'bytes read' ascal_$$w.log | sed 's/.*(report note): //'; \
		n=$$(grep -c "output lines .*: $$((per * 64)) bytes read" ascal_$$w.log); \
		[ "$$n" -ge 2 ] || { echo "FAILED: $${w}x$$h, expected $$per bytes per output line"; exit 1; }; \
	done; echo PASSED

clean:
	rm -rf $(BUILD)
