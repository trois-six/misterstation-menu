# MiSTerStation menu core: reference model checks.
CC      ?= cc
CFLAGS  ?= -O2 -std=c99 -Wall -Wextra
BUILD   ?= ../build/model

.PHONY: test clean

test: $(BUILD)/test_model $(BUILD)/test_raster
	$(BUILD)/test_model
	$(BUILD)/test_raster

$(BUILD)/test_model: test_model.c mst_ref.c mst_ref.h mst_abi.h
	@mkdir -p $(BUILD)
	$(CC) $(CFLAGS) -o $@ test_model.c mst_ref.c

$(BUILD)/test_raster: test_raster.c mst_raster.c mst_raster.h mst_abi.h
	@mkdir -p $(BUILD)
	$(CC) $(CFLAGS) -o $@ test_raster.c mst_raster.c -lm

clean:
	rm -rf $(BUILD)
