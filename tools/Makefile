# MiSTerStation menu core: board tools, built for the DE10-Nano (ARMv7,
# static musl) with zig (python-zig, as MiSTerStation's builds).
ZIGCC  ?= python-zig cc
CFLAGS ?= -target arm-linux-musleabihf -mcpu=cortex_a9 -O2 -static -s -Wall -Wextra
BUILD  ?= ../build/tools

.PHONY: all clean
all: $(BUILD)/devmem_bw $(BUILD)/mstctl $(BUILD)/mstraster

$(BUILD)/devmem_bw: devmem_bw.c ../model/mst_abi.h
	@mkdir -p $(BUILD)
	$(ZIGCC) $(CFLAGS) -I../model -o $@ $<

$(BUILD)/mstctl: mstctl.c ../model/mst_ref.c ../model/mst_ref.h ../model/mst_abi.h
	@mkdir -p $(BUILD)
	$(ZIGCC) $(CFLAGS) -I../model -o $@ mstctl.c ../model/mst_ref.c

$(BUILD)/mstraster: mstraster.c ../model/mst_ref.c ../model/mst_ref.h ../model/mst_raster.c ../model/mst_raster.h ../model/mst_abi.h
	@mkdir -p $(BUILD)
	$(ZIGCC) $(CFLAGS) -I../model -o $@ mstraster.c ../model/mst_ref.c ../model/mst_raster.c -lpthread -lm

clean:
	rm -rf $(BUILD)
