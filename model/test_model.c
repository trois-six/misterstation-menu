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

int main(void)
{
	test_blend();
	test_bilinear();
	test_csc();
	test_index();
	test_pack();
	printf("%s (%d failures)\n", failures ? "FAILED" : "ok", failures);
	return failures ? 1 : 0;
}
