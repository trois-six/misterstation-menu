# MiSTerStation menu core: compositor simulation (Verilator).
#
#   make -C sim          build and run the testbench
#   make -C sim lint     Verilator lint of the RTL only
#   make -C sim arb      DDR port arbiter testbenches: random Avalon masters
#                        (Icarus Verilog) and the menu's DDR clearing with
#                        the real rtl/ddram.sv (Verilator)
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
        $(RTL)/mst_bilin_plane.sv $(RTL)/mst_blend.sv $(RTL)/mst_div.sv $(RTL)/mst_ram.sv

VFLAGS := --cc --exe --build -O3 --x-assign fast --x-initial fast \
          -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM -Wno-PINCONNECTEMPTY \
          -Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-PROCASSINIT \
          --top-module mst_compositor -Mdir $(BUILD) \
          -CFLAGS "-O2 -I$(abspath $(MODEL))"

.PHONY: run lint arb ascal clean check-tool

run: $(BUILD)/Vmst_compositor
	$(BUILD)/Vmst_compositor

check-tool:
	@command -v $(VERILATOR) >/dev/null || { echo "verilator is not installed (Debian package: verilator)"; exit 1; }

$(BUILD)/Vmst_compositor: $(SRCS) tb_compositor.cpp $(MODEL)/mst_ref.c $(MODEL)/mst_ref.h $(MODEL)/mst_abi.h | check-tool
	@mkdir -p $(BUILD)
	$(VERILATOR) $(VFLAGS) $(SRCS) tb_compositor.cpp $(abspath $(MODEL))/mst_ref.c -o Vmst_compositor

# UNUSEDSIGNAL stays off: what it reports are unused bit slices (the low
# bits of the 16.16 accumulators, sums wider than their result) and the
# background layer's palette port (PAL = 0).
lint: | check-tool
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL \
		-Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-PROCASSINIT --top-module mst_compositor $(SRCS)
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -Wno-PROCASSINIT --top-module mst_ddr_arb $(RTL)/mst_ddr_arb.sv

arb:
	@command -v iverilog >/dev/null || { echo "iverilog is not installed (Debian package: iverilog)"; exit 1; }
	@mkdir -p $(BUILD)
	iverilog -g2012 -o $(BUILD)/tb_ddr_arb tb_ddr_arb.v $(RTL)/mst_ddr_arb.sv
	vvp -n $(BUILD)/tb_ddr_arb | grep -v finish | tee $(BUILD)/tb_ddr_arb.log
	grep -q '^PASSED' $(BUILD)/tb_ddr_arb.log
	$(VERILATOR) --binary --timing -Wno-fatal -Wno-lint -Wno-style --top-module tb_ddr_clear \
		-Mdir $(BUILD)/clear tb_ddr_clear.sv ../rtl/ddram.sv $(RTL)/mst_ddr_arb.sv -o tb_ddr_clear >/dev/null
	$(BUILD)/clear/tb_ddr_clear | grep -v -e '^- ' -e finish | tee $(BUILD)/tb_ddr_clear.log
	grep -q '^PASSED' $(BUILD)/tb_ddr_clear.log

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
