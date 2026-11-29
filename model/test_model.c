/* SPDX-License-Identifier: GPL-2.0-or-later
 *
 * MiSTerStation menu core: checks of the reference model's formulas
 * (identities the RTL relies on). Build and run: make -C model test
 *
 * Copyright (C) 2026 MiSTerStation contributors
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "mst_ref.h"

static int failures;

#define CHECK(c, ...) do { if (!(c)) { failures++; printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

static void test_blend(void)
{
	for (int s = 0; s < 256; s++)
		for (int d = 0; d < 256; d++) {
			/* opaque source, full opacity: the source */
			CHECK(mst_blend(s, d, 255, 255, 0) == s, "opaque s=%d d=%d", s, d);
			/* transparent source: the destination */
			CHECK(mst_blend(s, d, 0, 255, 0) == d, "transparent s=%d d=%d", s, d);
			/* zero opacity: the destination */
			CHECK(mst_blend(s, d, 255, 0, 0) == d, "opacity 0 s=%d d=%d", s, d);
			/* premultiplied, opaque: the source; transparent black: the destination */
			CHECK(mst_blend(s, d, 255, 255, 1) == s, "premul opaque s=%d d=%d", s, d);
			CHECK(mst_blend(0, d, 0, 255, 1) == d, "premul clear d=%d", d);
		}
	/* monotonic in alpha, and within one step of the exact value */
	for (int a = 0; a < 256; a++) {
		uint8_t v = mst_blend(255, 0, (uint8_t)a, 255, 0);
		double exact = a * 255.0 / 255.0;
		CHECK(v >= exact - 1.0 && v <= exact + 1.0, "alpha a=%d v=%d", a, v);
		if (a)
			CHECK(v >= mst_blend(255, 0, (uint8_t)(a - 1), 255, 0), "monotonic a=%d", a);
	}
	/* premultiplied over never overflows */
	for (int a = 0; a < 256; a += 5)
		for (int d = 0; d < 256; d += 3)
			CHECK(mst_blend((uint8_t)a, (uint8_t)d, (uint8_t)a, 255, 1) >= d * (255 - a) / 255, "premul a=%d d=%d", a, d);
}

static void test_bilinear(void)
{
	for (int a = 0; a < 256; a += 7)
		for (int b = 0; b < 256; b += 11) {
			/* corners */
			CHECK(mst_bilinear(a, b, 0, 0, 0, 0) == a, "corner a");
			CHECK(mst_bilinear(a, a, a, a, 200, 100) == a, "flat a=%d", a);
			/* half way */
			{
				int v = mst_bilinear(a, b, a, b, 128, 0);
				CHECK(abs(v - (a + b) / 2) <= 1, "half a=%d b=%d v=%d", a, b, v);
			}
			/* vertical */
			CHECK(mst_bilinear(a, a, b, b, 77, 0) == a, "fy=0");
		}
}

static void test_csc(void)
{
	uint8_t rgb[3];
	mst_yuv_to_rgb(&mst_csc_bt601_limited, 16, 128, 128, rgb);
	CHECK(rgb[0] == 0 && rgb[1] == 0 && rgb[2] == 0, "601 black %d %d %d", rgb[0], rgb[1], rgb[2]);
	mst_yuv_to_rgb(&mst_csc_bt601_limited, 235, 128, 128, rgb);
	CHECK(rgb[0] == 255 && rgb[1] == 255 && rgb[2] == 255, "601 white %d %d %d", rgb[0], rgb[1], rgb[2]);
	mst_yuv_to_rgb(&mst_csc_bt709_limited, 235, 128, 128, rgb);
	CHECK(rgb[0] == 255 && rgb[1] == 255 && rgb[2] == 255, "709 white");
	mst_yuv_to_rgb(&mst_csc_bt601_full, 255, 128, 128, rgb);
	CHECK(rgb[0] == 255 && rgb[1] == 255 && rgb[2] == 255, "601 full white");
	/* BT.601 limited red: Y 81 U 90 V 240 */
	mst_yuv_to_rgb(&mst_csc_bt601_limited, 81, 90, 240, rgb);
	CHECK(rgb[0] >= 253 && rgb[1] <= 2 && rgb[2] <= 2, "601 red %d %d %d", rgb[0], rgb[1], rgb[2]);
	/* saturates */
	mst_yuv_to_rgb(&mst_csc_bt601_limited, 255, 255, 255, rgb);
	CHECK(rgb[0] == 255 && rgb[2] == 255, "saturate");
	mst_yuv_to_rgb(&mst_csc_bt601_limited, 0, 0, 0, rgb);
	CHECK(rgb[0] == 0 && rgb[2] == 0, "saturate low");
}

static void test_index(void)
{
	uint32_t i0, i1, step;
	int32_t offs;
	uint8_t f;

	CHECK(mst_nearest_index(-5, 10) == 0, "nearest negative");
	CHECK(mst_nearest_index(9 << 16, 10) == 9, "nearest last");
	CHECK(mst_nearest_index(12 << 16, 10) == 9, "nearest clamp");
	mst_bilinear_index(-1, 10, &i0, &i1, &f);
	CHECK(i0 == 0 && i1 == 0, "bilinear negative");
	mst_bilinear_index((3 << 16) | 0x8000, 10, &i0, &i1, &f);
	CHECK(i0 == 3 && i1 == 4 && f == 128, "bilinear mid");
	mst_bilinear_index(9 << 16, 10, &i0, &i1, &f);
	CHECK(i0 == 9 && i1 == 9, "bilinear right edge");

	/* integer upscale x3, nearest: every source pixel three times */
	mst_scale_nearest(640, 1920, &step, &offs);
	for (uint32_t x = 0; x < 1920; x++)
		CHECK(mst_nearest_index((int32_t)(offs + x * step), 640) == x / 3, "x3 x=%u", x);
	/* 1:1 */
	mst_scale_nearest(1920, 1920, &step, &offs);
	for (uint32_t x = 0; x < 1920; x++)
		CHECK(mst_nearest_index((int32_t)(offs + x * step), 1920) == x, "x1 x=%u", x);
	/* centred bilinear 1:1 lands on pixel centres */
	mst_scale_centered(320, 320, &step, &offs);
	for (uint32_t x = 0; x < 320; x++) {
		mst_bilinear_index((int32_t)(offs + x * step), 320, &i0, &i1, &f);
		CHECK(i0 == x && f == 0, "centred 1:1 x=%u i0=%u f=%u", x, i0, f);
	}
}

static void test_pack(void)
{
	struct mst_desc d, e;
	uint8_t raw[MST_DESC_SIZE];

	memset(&d, 0, sizeof(d));
	d.seq = 42;
	d.flags = MST_FLAG_ENABLE | MST_FLAG_VIDEO_ABOVE_UI;
	d.bg_color = 0x123456;
	d.lfb_guard = 640 | 360u << 16;
	d.ui = (struct mst_rgb_layer){ 1, 1, 0, 1, 200, 0x22001000, 2560, 640, 360, 0, 0, 1920, 1080, 21845, 21845, 10922, 10922 };
	d.bg = (struct mst_rgb_layer){ 1, 0, 1, 3, 255, 0x237BB000, 960, 480, 270, 0, 0, 1920, 1080, 16384, 16384, 8192, 8192 };
	d.video.enable = 1;
	d.video.opacity = 128;
	d.video.base_y = 0x21801000;
	d.video.base_u = 0x21900000;
	d.video.base_v = 0x21980000;
	d.video.stride_y = 320;
	d.video.stride_c = 160;
	d.video.src_w = 320;
	d.video.src_h = 240;
	d.video.dst_x = 100;
	d.video.dst_y = 50;
	d.video.dst_w = 800;
	d.video.dst_h = 600;
	d.video.step_x = 26214;
	d.video.offs_x = -19661;
	d.video.coffs_y = -1234;
	d.video.csc = mst_csc_bt709_limited;

	mst_desc_pack(&d, raw);
	mst_desc_unpack(raw, &e);
	CHECK(memcmp(&d, &e, sizeof(d)) == 0, "pack / unpack");
	CHECK(raw[0] == 'M' && raw[1] == 'S' && raw[2] == 'T' && raw[3] == 'C', "magic bytes");
}

/* ABI 1.0's checksum, kept here to show the frames it could not tell apart */
static uint32_t rotxor_checksum(const uint8_t *rgb, uint32_t w, uint32_t h)
{
	uint32_t c = 0;
	for (uint32_t i = 0; i < w * h; i++, rgb += 3)
		c = (c << 1 | c >> 31) ^ ((uint32_t)rgb[0] << 16 | (uint32_t)rgb[1] << 8 | rgb[2]);
	return c;
}

static uint32_t rnd_state = 12345;

static uint8_t rnd8(void)
{
	rnd_state = rnd_state * 1103515245u + 12345u;
	return (uint8_t)(rnd_state >> 16);
}

static void test_checksum(void)
{
	enum { W = 1920, H = 1080, SW = 960, SH = 540 };
	uint8_t *src = malloc(SW * SH * 3), *a = malloc(W * H * 3), *b = malloc(W * H * 3);

	/* zlib's CRC-32: the standard check value, chaining, a 3-pixel frame */
	CHECK(mst_crc32(0, (const uint8_t *)"123456789", 9) == 0xCBF43926u, "crc32 check value");
	CHECK(mst_crc32(mst_crc32(0, (const uint8_t *)"1234", 4), (const uint8_t *)"56789", 5) == 0xCBF43926u,
	      "crc32 chaining");
	CHECK(mst_frame_checksum((const uint8_t *)"123456789", 3, 1) == 0xCBF43926u, "frame = crc32 of RGB24");
	CHECK(mst_crc32(0, NULL, 0) == 0, "crc32 of nothing");

	/* a 960x540 frame upscaled 2x (Main's framebuffer at 1080p): every line
	 * and every column twice */
	for (uint32_t i = 0; i < SW * SH * 3; i++) src[i] = rnd8();
	for (uint32_t y = 0; y < H; y++)
		for (uint32_t x = 0; x < W; x++)
			memcpy(&a[3 * (y * W + x)], &src[3 * (y / 2 * SW + x / 2)], 3);
	CHECK(rotxor_checksum(a, W, H) == 0, "the 1.0 checksum cancels on a 2x frame (%08x)", rotxor_checksum(a, W, H));
	{
		uint32_t c = mst_frame_checksum(a, W, H);
		CHECK(c != 0, "2x frame checksums to 0");
		/* one source pixel changed: 4 output pixels change, the checksum too */
		memcpy(b, a, W * H * 3);
		for (uint32_t y = 600; y < 602; y++)
			for (uint32_t x = 1000; x < 1002; x++) b[3 * (y * W + x) + 1] ^= 0x40;
		CHECK(rotxor_checksum(b, W, H) == 0, "the 1.0 checksum misses a change in a 2x frame");
		CHECK(mst_frame_checksum(b, W, H) != c, "2x frame: a changed pixel is not seen");
	}

	/* a background scaled 4x vertically only: lines repeated, columns not */
	for (uint32_t y = 0; y < H; y++) memcpy(&a[3 * y * W], &src[3 * (y / 4 % SH) * SW], 3 * SW);
	for (uint32_t y = 0; y < H; y++) memcpy(&a[3 * y * W + 3 * SW], &src[3 * (y / 4 % SH) * SW], 3 * SW);
	CHECK(rotxor_checksum(a, W, H) == 0, "the 1.0 checksum cancels on repeated lines");
	CHECK(mst_frame_checksum(a, W, H) != 0, "repeated lines checksum to 0");

	/* two frames of identical lines, different content: different checksums */
	for (uint32_t y = 0; y < H; y++) memcpy(&a[3 * y * W], src, 3 * W / 2), memcpy(&a[3 * y * W + 3 * W / 2], src, 3 * W / 2);
	for (uint32_t y = 0; y < H; y++) memcpy(&b[3 * y * W], src + 3 * SW, 3 * W / 2), memcpy(&b[3 * y * W + 3 * W / 2], src + 3 * SW, 3 * W / 2);
	CHECK(rotxor_checksum(a, W, H) == rotxor_checksum(b, W, H), "the 1.0 checksum confuses two line-repeated frames");
	CHECK(mst_frame_checksum(a, W, H) != mst_frame_checksum(b, W, H), "line-repeated frames confused");

	/* two lines swapped: same pixels, other order */
	for (uint32_t i = 0; i < W * H * 3; i++) b[i] = rnd8();
	memcpy(a, b, W * H * 3);
	memcpy(&a[3 * 5 * W], &b[3 * 7 * W], 3 * W);
	memcpy(&a[3 * 7 * W], &b[3 * 5 * W], 3 * W);
	CHECK(rotxor_checksum(a, W, H) == rotxor_checksum(b, W, H), "the 1.0 checksum ignores the line order");
	CHECK(mst_frame_checksum(a, W, H) != mst_frame_checksum(b, W, H), "line order not seen");

	/* a uniform frame (one colour, as bg_color alone) */
	for (uint32_t i = 0; i < W * H * 3; i += 3) a[i] = 0x12, a[i + 1] = 0x34, a[i + 2] = 0x56;
	CHECK(rotxor_checksum(a, W, H) == 0, "the 1.0 checksum of a uniform frame");
	CHECK(mst_frame_checksum(a, W, H) != 0, "uniform frame checksums to 0");

	free(src);
	free(a);
	free(b);
}

/* layers read from the table must lie in the regions (1.2) */
static uint8_t bounds_raw[MST_DESC_SIZE];

static uint8_t bounds_rd(void *ctx, uint32_t a)
{
	(void)ctx;
	return a >= MST_DESC_ADDR && a < MST_DESC_ADDR + MST_DESC_SIZE ? bounds_raw[a - MST_DESC_ADDR] : 0;
}

static uint32_t bounds_state(const struct mst_desc *d, struct mst_config *cfg)
{
	struct mst_frame f;
	memset(&f, 0, sizeof(f));
	f.out_w = 1920;
	f.out_h = 1080;
	f.lfb.en = 1;
	f.lfb.fmt = 0x16;
	f.lfb.base = 0x22001000u;
	f.lfb.width = 960;
	f.lfb.height = 540;
	f.lfb.stride = 3840;
	f.lfb.hmax = 1919;
	f.lfb.vmax = 1079;
	f.fb_shown = 1;
	f.rd = bounds_rd;
	mst_desc_pack(d, bounds_raw);
	mst_ref_config(&f, NULL, cfg);
	return cfg->state & (MST_ST_REJ_UI | MST_ST_REJ_BG | MST_ST_REJ_VIDEO);
}

static void test_bounds(void)
{
	struct mst_desc d, t;
	struct mst_config cfg;

	memset(&d, 0, sizeof(d));
	d.seq = 2;
	d.flags = MST_FLAG_ENABLE;
	d.ui.enable = 1; d.ui.fmt = MST_FMT_ARGB8888; d.ui.base = MST_BUF0_ADDR; d.ui.stride = 3840;
	d.ui.src_w = 960; d.ui.src_h = 540;
	d.bg.enable = 1; d.bg.fmt = MST_FMT_RGB565; d.bg.base = MST_LAYER_END - 480 * 270 * 2; d.bg.stride = 960;
	d.bg.src_w = 480; d.bg.src_h = 270;
	d.video.enable = 1; d.video.base_y = MST_BUF1_ADDR; d.video.base_u = MST_BUF1_ADDR + 0x40000;
	d.video.base_v = MST_LAYER_END - 320 * 180; d.video.stride_y = 640; d.video.stride_c = 320;
	d.video.src_w = 640; d.video.src_h = 360;
	CHECK(bounds_state(&d, &cfg) == 0 && cfg.layer[0].enable && cfg.layer[1].enable && cfg.video.enable,
	      "layers inside the regions, up to their end, are kept (%x)", cfg.state);

	t = d; t.ui.base = MST_BUF0_ADDR - 4;
	CHECK(bounds_state(&t, &cfg) == MST_ST_REJ_UI && !cfg.layer[0].enable, "UI below the regions");
	t = d; t.bg.base += 2;
	CHECK(bounds_state(&t, &cfg) == MST_ST_REJ_BG && !cfg.layer[1].enable, "background past the end");
	t = d; t.bg.src_h = 0;
	CHECK(bounds_state(&t, &cfg) == MST_ST_REJ_BG, "background of no line");
	t = d; t.ui.base = MST_LAYER_END - 0x100000u; t.ui.stride = 0xFFFF;
	CHECK(bounds_state(&t, &cfg) == MST_ST_REJ_UI, "UI's last line past the end");
	t = d; t.video.base_v += 1;
	CHECK(bounds_state(&t, &cfg) == MST_ST_REJ_VIDEO && !cfg.video.enable, "a video plane past the end");
	t = d; t.video.src_w = 0;
	CHECK(bounds_state(&t, &cfg) == MST_ST_REJ_VIDEO, "video of no column");
	/* 1.4: the cores' DDR3 holds layers, from its start */
	t = d; t.bg.base = MST_CLEAR_ADDR; t.video.base_y = MST_CLEAR_ADDR + 0x1000000u;
	CHECK(bounds_state(&t, &cfg) == 0 && cfg.layer[1].enable && cfg.video.enable,
	      "layers in the cores' DDR3 are kept (%x)", cfg.state);
	t = d; t.bg.base = MST_CLEAR_ADDR - 2; t.bg.src_h = 1;
	CHECK(bounds_state(&t, &cfg) == 0, "a layer across the end of BUF1 and the cores' DDR3 is kept");
	t = d; t.ui.follow_lfb = 1; t.ui.base = 0x1000;
	CHECK(bounds_state(&t, &cfg) == 0 && cfg.layer[0].enable, "FOLLOW_LFB takes Main's framebuffer, not base");
	t = d; t.bg.enable = 0; t.bg.base = 0;
	CHECK(bounds_state(&t, &cfg) == 0, "a disabled layer is not checked");
}

/* 1.3: what the core clears at its load is what the official menu core
 * clears, and none of it is where the layers, the table or the status block
 * may lie; the state bits do not collide */
static void test_clear(void)
{
	CHECK(MST_CLEAR_ADDR == 0x24000000u && MST_CLEAR_ADDR + MST_CLEAR_SIZE == 0x40000000u, "DDR3 range");
	CHECK(MST_SDR_CLEAR_SIZE == 32u << 20, "SDRAM: the first 32 MiB");
	CHECK(MST_CLEAR_ADDR % 256 == 0 && MST_CLEAR_SIZE % 256 == 0, "whole 32-beat bursts");
	CHECK(MST_DESC_ADDR + 0x1000u <= MST_CLEAR_ADDR && MST_TEST_ADDR + MST_TEST_SIZE <= MST_CLEAR_ADDR,
	      "table and tools below the clear");
	CHECK(MST_LAYER_END == MST_CLEAR_ADDR + MST_CLEAR_SIZE, "1.4: layers up to the clear's end");
	CHECK(MST_S_CLEAR_CYCLES + 4 <= MST_STAT_SIZE, "the clear's length inside the status block");
	CHECK(!((MST_ST_DDR_CLEARED | MST_ST_SDR_CLEARED) & (MST_ST_REJ_VIDEO * 2 - 1)) &&
	      MST_ST_DDR_CLEARED != MST_ST_SDR_CLEARED, "clear bits above the 1.2 bits");
	CHECK(MST_VERSION == 0x00010004u, "version 1.4");
}

int main(void)
{
	test_blend();
	test_bilinear();
	test_csc();
	test_index();
	test_pack();
	test_checksum();
	test_bounds();
	test_clear();
	printf("%s (%d failures)\n", failures ? "FAILED" : "ok", failures);
	return failures ? 1 : 0;
}
