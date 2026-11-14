# MiSTerStation menu core: compositor simulation (Verilator).
#
#   make -C sim          build and run the testbench
#   make -C sim lint     Verilator lint of the RTL only
#
# Needs the Debian package verilator.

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

.PHONY: run lint clean check-tool

run: $(BUILD)/Vmst_compositor
	$(BUILD)/Vmst_compositor

check-tool:
	@command -v $(VERILATOR) >/dev/null || { echo "verilator is not installed (Debian package: verilator)"; exit 1; }

$(BUILD)/Vmst_compositor: $(SRCS) tb_compositor.cpp $(MODEL)/mst_ref.c $(MODEL)/mst_ref.h $(MODEL)/mst_abi.h | check-tool
	@mkdir -p $(BUILD)
	$(VERILATOR) $(VFLAGS) $(SRCS) tb_compositor.cpp $(abspath $(MODEL))/mst_ref.c -o Vmst_compositor

lint: | check-tool
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -Wno-UNUSEDSIGNAL -Wno-UNUSEDPARAM \
		-Wno-WIDTHEXPAND -Wno-WIDTHTRUNC -Wno-PROCASSINIT --top-module mst_compositor $(SRCS)
	$(VERILATOR) --lint-only -Wall -Wno-DECLFILENAME -Wno-PROCASSINIT --top-module mst_ddr_arb $(RTL)/mst_ddr_arb.sv

clean:
	rm -rf $(BUILD)
