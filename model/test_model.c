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
	d.ui = (struct mst_rgb_layer){ 1, 1, 0, 1, 200, 0x22001000, 2560, 640, 360, 0, 0, 1920, 1080, 21845, 21845, 10922, 10922, 0 };
	d.bg = (struct mst_rgb_layer){ 1, 0, 1, 3, 255, 0x237BB000, 960, 480, 270, 0, 0, 1920, 1080, 16384, 16384, 8192, 8192, 1 };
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
	d.spr_list = 0x30000000;
	d.spr_count = 64;
	d.spr_npal = 4;

	mst_desc_pack(&d, raw);
	mst_desc_unpack(raw, &e);
	CHECK(memcmp(&d, &e, sizeof(d)) == 0, "pack / unpack");
	CHECK(raw[0] == 'M' && raw[1] == 'S' && raw[2] == 'T' && raw[3] == 'C', "magic bytes");
	CHECK((raw[MST_OFF_BG + 1] & 2) && !(raw[MST_OFF_UI + 1] & 2), "1.5: BILINEAR is bit 9 of the background's ctrl");
	CHECK(raw[MST_OFF_SPR_CTRL] == 64 && raw[MST_OFF_SPR_CTRL + 1] == 4, "1.6: sprite count and palettes");

	/* a table without sprites packs as before 1.6: 0x018 and 0x01C zero */
	d.spr_list = 0; d.spr_count = 0; d.spr_npal = 0;
	mst_desc_pack(&d, raw);
	CHECK(!raw[0x18] && !raw[0x19] && !raw[0x1A] && !raw[0x1B] && !raw[0x1C] && !raw[0x1D] && !raw[0x1E] && !raw[0x1F],
	      "no sprites: the reserved words of 1.5 stay zero");

	/* a sprite descriptor: an RGB layer's layout, PAL in ctrl[11:10] */
	{
		struct mst_sprite a = { 1, 1, 1, MST_FMT_PPAL8, 77, 3, 0x30001003, 1234, 300, 200, 10, 20, 450, 300,
		                        43690, 43690, -12345, 0x18000 }, b;
		uint8_t r[MST_SPR_SIZE];
		mst_sprite_pack(&a, r);
		mst_sprite_unpack(r, &b);
		CHECK(!memcmp(&a, &b, sizeof(a)), "sprite pack / unpack");
		CHECK(r[MST_L_CTRL] == 0x71 && r[MST_L_CTRL + 1] == 0x0F && r[MST_L_CTRL + 2] == 77, "sprite ctrl %02x %02x",
		      r[0], r[1]);
		CHECK(mst_sprite_bpp(0) == 4 && mst_sprite_bpp(2) == 4 && mst_sprite_bpp(3) == 2 && mst_sprite_bpp(5) == 2 &&
		      mst_sprite_bpp(6) == 1 && mst_sprite_bpp(7) == 1, "sprite bytes per pixel");
	}
}

/* 1.5: the bilinear background. At whole-pixel positions it is the nearest
 * layer exactly, in every format; half way between pixels it is their
 * average; the UI's bit 9 is ignored */
static uint8_t bil_mem[64 * 1024];
static uint8_t bounds_raw_bil[MST_DESC_SIZE];
static uint8_t rnd8(void);

static uint8_t raw_l2[MST_L2_SIZE];

static uint8_t bil_rd(void *ctx, uint32_t a)
{
	(void)ctx;
	if (a >= MST_DESC_ADDR && a < MST_DESC_ADDR + MST_DESC_SIZE)
		return bounds_raw_bil[a - MST_DESC_ADDR];
	if (a >= MST_L2_ADDR && a < MST_L2_ADDR + MST_L2_SIZE)
		return raw_l2[a - MST_L2_ADDR];
	return a >= MST_BUF0_ADDR && a - MST_BUF0_ADDR < sizeof(bil_mem) ? bil_mem[a - MST_BUF0_ADDR] : 0;
}

static void bil_frame(struct mst_frame *f)
{
	memset(f, 0, sizeof(*f));
	f->out_w = 64;
	f->out_h = 32;
	f->lfb.en = 1;
	f->lfb.fmt = 0x16;
	f->lfb.base = 0x22001000u;
	f->lfb.width = 64;
	f->lfb.height = 32;
	f->lfb.stride = 256;
	f->lfb.hmax = 63;
	f->lfb.vmax = 31;
	f->fb_shown = 1;
	f->rd = bil_rd;
}

static void test_bilinear_layer(void)
{
	static uint8_t a[64 * 32 * 3], b[64 * 32 * 3];
	struct mst_desc d;
	struct mst_config cfg;
	struct mst_frame f;

	for (uint32_t i = 0; i < sizeof(bil_mem); i++) bil_mem[i] = rnd8();
	bil_frame(&f);
	memset(&d, 0, sizeof(d));
	d.seq = 2;
	d.flags = MST_FLAG_ENABLE;
	d.bg_color = 0x204060;
	d.bg.enable = 1; d.bg.opacity = 255; d.bg.base = MST_BUF0_ADDR + 8; d.bg.stride = 300;
	d.bg.src_w = 70; d.bg.src_h = 40; d.bg.dst_x = 3; d.bg.dst_y = 2; d.bg.dst_w = 58; d.bg.dst_h = 28;
	d.bg.step_x = 0x10000; d.bg.step_y = 0x10000;
	for (unsigned fmt = 0; fmt <= 4; fmt++)
		for (int sw = 0; sw < 2; sw++)
			for (int32_t o = -3; o <= 50; o += 53) {
				d.bg.fmt = fmt; d.bg.swap_rb = sw;
				d.bg.offs_x = o * 65536; d.bg.offs_y = (o / 2) * 65536;
				d.bg.bilinear = 0;
				mst_desc_pack(&d, bounds_raw_bil);
				mst_ref_config(&f, NULL, &cfg);
				mst_ref_compose(&f, &cfg, a);
				d.bg.bilinear = 1;
				mst_desc_pack(&d, bounds_raw_bil);
				mst_ref_config(&f, NULL, &cfg);
				CHECK(cfg.layer[1].bilinear, "bilinear kept");
				mst_ref_compose(&f, &cfg, b);
				CHECK(!memcmp(a, b, sizeof(a)), "bilinear at whole pixels = nearest, fmt %u swap %d offs %d", fmt, sw, o);
			}

	/* XRGB8888, a source of two columns: half way, their average */
	memset(bil_mem, 0, 1024);
	for (int y = 0; y < 2; y++) {
		bil_mem[8 + 300 * y + 0] = 10;  bil_mem[8 + 300 * y + 1] = 100; bil_mem[8 + 300 * y + 2] = 200;
		bil_mem[8 + 300 * y + 4] = 30;  bil_mem[8 + 300 * y + 5] = 150; bil_mem[8 + 300 * y + 6] = 0;
	}
	d.bg.fmt = MST_FMT_XRGB8888; d.bg.swap_rb = 0; d.bg.src_w = 2; d.bg.src_h = 2;
	d.bg.dst_x = 0; d.bg.dst_y = 0; d.bg.dst_w = 1; d.bg.dst_h = 1;
	d.bg.offs_x = 0x8000; d.bg.offs_y = 0x4000; d.bg.bilinear = 1;
	mst_desc_pack(&d, bounds_raw_bil);
	mst_ref_config(&f, NULL, &cfg);
	mst_ref_compose(&f, &cfg, a);
	CHECK(a[0] == 100 && a[1] == 125 && a[2] == 20, "half way %d %d %d", a[0], a[1], a[2]);

	/* the UI's bit 9 is ignored: nearest */
	memset(&d, 0, sizeof(d));
	d.seq = 2;
	d.flags = MST_FLAG_ENABLE;
	d.ui.enable = 1; d.ui.opacity = 255; d.ui.fmt = MST_FMT_XRGB8888; d.ui.base = MST_BUF0_ADDR; d.ui.stride = 256;
	d.ui.src_w = 64; d.ui.src_h = 32; d.ui.dst_w = 64; d.ui.dst_h = 32; d.ui.step_x = 0x8000; d.ui.step_y = 0x8000;
	d.ui.offs_x = 0x4000; d.ui.offs_y = 0x4000; d.ui.bilinear = 1;
	mst_desc_pack(&d, bounds_raw_bil);
	mst_ref_config(&f, NULL, &cfg);
	CHECK(!cfg.layer[0].bilinear, "the UI is never bilinear");
}

/* 1.7: layer 2, the background's twin right over it, read at MST_L2_ADDR
 * only with MST_FLAG_LAYER2 */
static void compose_desc(const struct mst_desc *d, struct mst_config *cfg, uint8_t *rgb)
{
	struct mst_frame f;
	bil_frame(&f);
	mst_desc_pack(d, bounds_raw_bil);
	mst_layer2_pack(d, raw_l2);
	mst_ref_config(&f, NULL, cfg);
	mst_ref_compose(&f, cfg, rgb);
}

static void test_layer2(void)
{
	static uint8_t a[64 * 32 * 3], b[64 * 32 * 3], c[64 * 32 * 3];
	struct mst_desc d, e;
	struct mst_config cfg;
	struct mst_rgb_layer pic;
	uint8_t raw[MST_L2_SIZE];

	for (uint32_t i = 0; i < sizeof(bil_mem); i++) bil_mem[i] = rnd8();
	memset(&pic, 0, sizeof(pic));
	pic.enable = 1; pic.opacity = 255; pic.fmt = MST_FMT_XRGB8888; pic.bilinear = 1;
	pic.base = MST_BUF0_ADDR + 16; pic.stride = 160; pic.src_w = 40; pic.src_h = 20;
	pic.dst_x = 0; pic.dst_y = 0; pic.dst_w = 64; pic.dst_h = 32;
	mst_scale_centered(40, 64, &pic.step_x, &pic.offs_x);
	mst_scale_centered(20, 32, &pic.step_y, &pic.offs_y);

	/* pack / unpack */
	memset(&d, 0, sizeof(d));
	d.layer2 = pic;
	d.layer2.swap_rb = 1;
	d.layer2.offs_x = -12345;
	mst_layer2_pack(&d, raw);
	memset(&e, 0, sizeof(e));
	mst_layer2_unpack(raw, &e);
	CHECK(!memcmp(&d.layer2, &e.layer2, sizeof(pic)), "layer 2 pack / unpack");
	CHECK(raw[MST_L_CTRL + 1] & 2, "layer 2's BILINEAR is bit 9");

	/* without the flag, whatever lies at 0x200 is ignored: the frame of 1.6 */
	memset(&d, 0, sizeof(d));
	d.seq = 2;
	d.flags = MST_FLAG_ENABLE;
	d.bg_color = 0x102030;
	d.bg = pic;
	d.bg.opacity = 200;
	compose_desc(&d, &cfg, a);
	d.layer2 = pic;
	d.layer2.base += 4;
	compose_desc(&d, &cfg, b);
	CHECK(!cfg.layer[2].enable && !memcmp(a, b, sizeof(a)), "layer 2 ignored without its flag");

	/* the background's twin: the same picture in layer 2 alone, the same frame */
	memset(&d, 0, sizeof(d));
	d.seq = 2;
	d.flags = MST_FLAG_ENABLE | MST_FLAG_LAYER2;
	d.bg_color = 0x102030;
	d.layer2 = pic;
	d.layer2.opacity = 200;
	compose_desc(&d, &cfg, b);
	CHECK(cfg.layer[2].enable && !memcmp(a, b, sizeof(a)), "layer 2 alone draws as the background");

	/* a cross-fade: layer 2 over the background, each pixel the second
	 * blend over the first */
	d.bg = pic;
	d.bg.opacity = 0x77;
	d.layer2 = pic;
	d.layer2.base = MST_BUF0_ADDR + 8000;
	d.layer2.opacity = 0x87;
	d.layer2.dst_x = 5;
	d.layer2.dst_w = 59;
	compose_desc(&d, &cfg, c);
	e = d;
	e.flags = MST_FLAG_ENABLE;
	compose_desc(&e, &cfg, a);   /* the background alone */
	{
		int bad = 0;
		for (uint32_t y = 0; y < 32; y++)
			for (uint32_t x = 0; x < 64; x++) {
				uint8_t px[4];
				const uint8_t *o = c + 3 * (y * 64 + x), *u = a + 3 * (y * 64 + x);
				if (x < 5) {
					bad += memcmp(o, u, 3) != 0;
					continue;
				}
				{
					struct mst_frame f;
					bil_frame(&f);
					mst_desc_pack(&d, bounds_raw_bil);
					mst_layer2_pack(&d, raw_l2);
					mst_ref_config(&f, NULL, &cfg);
				}
				/* the layer's own pixel, from a frame of layer 2 alone over black */
				(void)px;
				for (int ch = 0; ch < 3; ch++) {
					uint32_t ay = cfg.layer[2].offs_y + y * cfg.layer[2].step_y;
					uint32_t ax = cfg.layer[2].offs_x + (x - 5) * cfg.layer[2].step_x;
					uint32_t x0, x1, y0, y1;
					uint8_t fx, fy, t[4];
					mst_bilinear_index((int32_t)ax, 40, &x0, &x1, &fx);
					mst_bilinear_index((int32_t)ay, 20, &y0, &y1, &fy);
					t[0] = bil_mem[8000 + 160 * y0 + 4 * x0 + 2 - ch];
					t[1] = bil_mem[8000 + 160 * y0 + 4 * x1 + 2 - ch];
					t[2] = bil_mem[8000 + 160 * y1 + 4 * x0 + 2 - ch];
					t[3] = bil_mem[8000 + 160 * y1 + 4 * x1 + 2 - ch];
					bad += o[ch] != mst_blend(mst_bilinear(t[0], t[1], t[2], t[3], fx, fy), u[ch], 255, 0x87, 0);
				}
			}
		CHECK(!bad, "cross-fade: layer 2 over the background (%d mismatches)", bad);
	}

	/* under the video and the UI, with VIDEO_ABOVE_UI too: the same order */
	d.flags |= MST_FLAG_VIDEO_ABOVE_UI;
	compose_desc(&d, &cfg, b);
	CHECK(!memcmp(b, c, sizeof(b)), "layer 2 under the others with VIDEO_ABOVE_UI");

	/* outside the regions: left out, state bit 15 */
	d.flags = MST_FLAG_ENABLE | MST_FLAG_LAYER2;
	d.layer2.base = 0x21000000u;
	compose_desc(&d, &cfg, b);
	CHECK(!cfg.layer[2].enable && (cfg.state & MST_ST_REJ_LAYER2) && !(cfg.state & MST_ST_REJ_BG),
	      "layer 2 outside the regions: left out, bit 15 (state %#x)", cfg.state);
	CHECK(!memcmp(a, b, sizeof(a)), "layer 2 left out: the background alone");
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

/* 1.6: the sprite layer */
static uint8_t spr_mem[0x80000];        /* at MST_CLEAR_ADDR: the sprite block, then sources */
static uint8_t spr_table[MST_DESC_SIZE];

static uint8_t spr_rd(void *ctx, uint32_t a)
{
	(void)ctx;
	if (a >= MST_DESC_ADDR && a < MST_DESC_ADDR + MST_DESC_SIZE)
		return spr_table[a - MST_DESC_ADDR];
	return a >= MST_CLEAR_ADDR && a - MST_CLEAR_ADDR < sizeof(spr_mem) ? spr_mem[a - MST_CLEAR_ADDR] : 0;
}

#define SPR_W 96
#define SPR_H 24
#define SPR_SRC (MST_CLEAR_ADDR + 0x2000u)

static void spr_frame(struct mst_frame *f)
{
	bil_frame(f);
	f->out_w = SPR_W;
	f->out_h = SPR_H;
	f->lfb.width = SPR_W; f->lfb.height = SPR_H; f->lfb.stride = SPR_W * 4;
	f->lfb.hmax = SPR_W - 1; f->lfb.vmax = SPR_H - 1;
	f->rd = spr_rd;
}

/* the frame of table d with sprites s[0..n-1] */
static uint32_t spr_compose(struct mst_desc *d, const struct mst_sprite *s, unsigned n, uint8_t *out,
                            struct mst_config *cfg)
{
	static struct mst_config c;
	struct mst_frame f;
	struct mst_config *k = cfg ? cfg : &c;
	spr_frame(&f);
	d->spr_list = MST_CLEAR_ADDR;
	d->spr_count = n;
	for (unsigned i = 0; i < n; i++) mst_sprite_pack(&s[i], spr_mem + i * MST_SPR_SIZE);
	mst_desc_pack(d, spr_table);
	mst_ref_config(&f, NULL, k);
	mst_ref_compose(&f, k, out);
	return k->state;
}

static struct mst_sprite spr_make(unsigned fmt, uint32_t x, uint32_t y, uint32_t w, uint32_t h)
{
	struct mst_sprite s;
	memset(&s, 0, sizeof(s));
	s.enable = 1; s.fmt = fmt; s.opacity = 255;
	s.base = SPR_SRC + 8; s.stride = 512; s.src_w = 40; s.src_h = 30;
	s.dst_x = x; s.dst_y = y; s.dst_w = w; s.dst_h = h;
	s.step_x = 0x10000; s.step_y = 0x10000;
	return s;
}

static void test_sprites(void)
{
	static uint8_t a[SPR_W * SPR_H * 3], b[SPR_W * SPR_H * 3], c[SPR_W * SPR_H * 3];
	struct mst_desc d;
	struct mst_config cfg;
	struct mst_sprite s[10];

	for (uint32_t i = 0; i < sizeof(spr_mem); i++) spr_mem[i] = rnd8();
	memset(&d, 0, sizeof(d));
	d.seq = 2;
	d.flags = MST_FLAG_ENABLE;
	d.bg_color = 0x406080;
	d.spr_npal = 4;

	/* no sprite: the frame of 1.5 */
	spr_compose(&d, s, 0, a, NULL);
	for (uint32_t i = 0; i < SPR_W * SPR_H; i++)
		CHECK(a[3 * i] == 0x40 && a[3 * i + 1] == 0x60 && a[3 * i + 2] == 0x80, "no sprite: bg_color");

	/* bilinear at whole pixels = nearest, in all eight formats */
	for (unsigned fmt = 0; fmt <= 7; fmt++)
		for (int sw = 0; sw < 2; sw++) {
			s[0] = spr_make(fmt, 5, 3, 50, 15);
			s[0].swap_rb = sw; s[0].pal = fmt & 3; s[0].offs_x = 3 << 16; s[0].offs_y = -(2 << 16);
			s[0].opacity = 200;
			CHECK(spr_compose(&d, s, 1, a, &cfg) == (MST_ST_DESC_ACTIVE | MST_ST_FB_SHOWN | MST_ST_LFB_EN) &&
			      cfg.spr_ok[0], "sprite fmt %u kept (%x)", fmt, cfg.state);
			s[0].bilinear = 1;
			spr_compose(&d, s, 1, b, NULL);
			CHECK(!memcmp(a, b, sizeof(a)), "sprite bilinear at whole pixels = nearest, fmt %u", fmt);
		}

	/* ARGB4444 and palettes decode */
	{
		struct mst_sprite t = spr_make(MST_FMT_ARGB4444, 0, 0, 1, 1);
		t.src_w = 1; t.src_h = 1;
		spr_mem[0x2008] = 0x5A; spr_mem[0x2009] = 0xF3;   /* A F, R 3, G 5, B A */
		spr_compose(&d, &t, 1, a, NULL);
		CHECK(a[0] == 0x33 && a[1] == 0x55 && a[2] == 0xAA, "ARGB4444 %02x %02x %02x", a[0], a[1], a[2]);
		t.fmt = MST_FMT_PAL8; t.pal = 2; t.swap_rb = 1;
		spr_mem[0x2008] = 7;
		memcpy(spr_mem + MST_SPR_PAL_OFF + 2 * MST_SPR_PAL_SIZE + 4 * 7, "\x11\x22\x33\xFF", 4);
		spr_compose(&d, &t, 1, a, NULL);
		CHECK(a[0] == 0x11 && a[1] == 0x22 && a[2] == 0x33, "PAL8 swapped %02x %02x %02x", a[0], a[1], a[2]);
		/* premultiplied entries: alpha 0 adds the colour */
		t.fmt = MST_FMT_PPAL8; t.swap_rb = 0;
		memcpy(spr_mem + MST_SPR_PAL_OFF + 2 * MST_SPR_PAL_SIZE + 4 * 7, "\x01\x02\x03\x00", 4);
		spr_compose(&d, &t, 1, a, NULL);
		CHECK(a[0] == 0x43 && a[1] == 0x62 && a[2] == 0x81, "PPAL8 %02x %02x %02x", a[0], a[1], a[2]);
		t.fmt = MST_FMT_PAL8;
		spr_compose(&d, &t, 1, a, NULL);
		CHECK(a[0] == 0x40 && a[1] == 0x60 && a[2] == 0x80, "PAL8 alpha 0");
	}

	/* the walker: a later span cuts the one before from its start; the first
	 * eight sprites of a line only; one span starts per pixel */
	for (int i = 0; i < 10; i++) {
		s[i] = spr_make(MST_FMT_XRGB8888, (uint32_t)(10 * i), 0, 8, SPR_H);
		s[i].base = SPR_SRC + 8 + 0x1000u * (uint32_t)i;
	}
	spr_compose(&d, s, 10, a, &cfg);
	for (int y = 0; y < SPR_H; y++)
		for (int x = 0; x < SPR_W; x++) {
			int k = x / 10, n = x % 10;
			int in = k < 8 && n < 8;
			const uint8_t *o = &a[3 * (y * SPR_W + x)];
			if (!in)
				CHECK(o[0] == 0x40 && o[1] == 0x60 && o[2] == 0x80, "walker gap %d,%d", x, y);
			else {
				const uint8_t *m = &spr_mem[0x2000 + 0x1000 * k + 8 + 512 * y + 4 * n];
				CHECK(o[0] == m[2] && o[1] == m[1] && o[2] == m[0], "walker sprite %d at %d,%d", k, x, y);
			}
		}
	/* overlapping: sprite 1 starts at 4 and cuts sprite 0 (which would end
	 * at 12); sprite 1 ends at 9, then nothing until sprite 2 */
	s[0].dst_x = 0; s[0].dst_w = 12;
	s[1].dst_x = 4; s[1].dst_w = 5;
	s[2].dst_x = 20; s[2].dst_w = 3;
	spr_compose(&d, s, 3, a, NULL);
	for (int x = 0; x < 30; x++) {
		const uint8_t *o = &a[3 * x];
		int k = x < 4 ? 0 : x < 9 ? 1 : (x >= 20 && x < 23) ? 2 : -1;
		int n = k == 0 ? x : k == 1 ? x - 4 : x - 20;
		if (k < 0)
			CHECK(o[0] == 0x40, "overlap gap %d", x);
		else
			CHECK(o[2] == spr_mem[0x2000 + 0x1000 * k + 8 + 4 * n], "overlap %d", x);
	}
	/* equal starts: the second span starts a pixel later, from its pixel 0 */
	s[1].dst_x = 0;
	spr_compose(&d, s, 2, a, NULL);
	CHECK(a[2] == spr_mem[0x2008] && a[5] == spr_mem[0x3008] && a[8] == spr_mem[0x300C], "equal starts");

	/* z-order: under the UI (UI opaque hides it), over the background */
	{
		struct mst_sprite t = spr_make(MST_FMT_XRGB8888, 0, 0, SPR_W, SPR_H);
		struct mst_desc e = d;
		e.ui.enable = 1; e.ui.fmt = MST_FMT_XRGB8888; e.ui.opacity = 255; e.ui.base = SPR_SRC + 0x40000;
		e.ui.stride = 4 * SPR_W; e.ui.src_w = SPR_W; e.ui.src_h = SPR_H; e.ui.dst_w = SPR_W; e.ui.dst_h = SPR_H;
		e.ui.step_x = e.ui.step_y = 0x10000;
		spr_compose(&e, &t, 1, a, NULL);
		spr_compose(&e, &t, 0, b, NULL);
		CHECK(!memcmp(a, b, sizeof(a)), "an opaque UI hides the sprites");
		e.ui.opacity = 0;
		e.flags |= MST_FLAG_VIDEO_ABOVE_UI;
		spr_compose(&e, &t, 1, c, NULL);
		CHECK(c[2] == spr_mem[0x2008], "VIDEO_ABOVE_UI: the sprites under a transparent UI");
	}

	/* left out: outside the regions, rows too long, palette not loaded,
	 * disabled (no bit); the block outside the regions */
	{
		struct mst_sprite t = spr_make(MST_FMT_RGB565, 0, 0, 10, 10);
		t.stride = 1024; t.src_w = 509; t.base = SPR_SRC + 6;     /* 1018 bytes after 6: fits */
		spr_compose(&d, &t, 1, a, &cfg);
		CHECK(cfg.spr_ok[0] && !(cfg.state & MST_ST_REJ_SPRITE), "a 1024-byte row with its offset fits");
		t.src_w = 510;
		CHECK(spr_compose(&d, &t, 1, a, &cfg) & MST_ST_REJ_SPRITE && !cfg.spr_ok[0], "a row past 1024 bytes");
		t.src_w = 512; t.base = SPR_SRC;
		CHECK(!(spr_compose(&d, &t, 1, a, &cfg) & MST_ST_REJ_SPRITE), "1024 aligned bytes fit");
		t.stride = 1026;
		CHECK(spr_compose(&d, &t, 1, a, &cfg) & MST_ST_REJ_SPRITE, "an odd stride: rows taken at offset 7");
		t = spr_make(MST_FMT_PAL8, 0, 0, 10, 10); t.pal = 3;
		d.spr_npal = 3;
		CHECK(spr_compose(&d, &t, 1, a, &cfg) & MST_ST_REJ_SPRITE, "palette 3 of 3 loaded");
		d.spr_npal = 4;
		CHECK(!(spr_compose(&d, &t, 1, a, &cfg) & MST_ST_REJ_SPRITE), "palette 3 of 4");
		t.base = MST_LAYER_END - 100;
		CHECK(spr_compose(&d, &t, 1, a, &cfg) & MST_ST_REJ_SPRITE, "a sprite past the regions' end");
		t.enable = 0;
		CHECK(!(spr_compose(&d, &t, 1, a, &cfg) & MST_ST_REJ_SPRITE), "a disabled sprite is not checked");
		/* the block: 4 KiB of descriptors and its palettes in the regions */
		{
			struct mst_frame f;
			spr_frame(&f);
			d.spr_list = MST_LAYER_END - MST_SPR_PAL_OFF - 4 * MST_SPR_PAL_SIZE;
			d.spr_count = 1;
			mst_desc_pack(&d, spr_table);
			mst_ref_config(&f, NULL, &cfg);
			CHECK(!(cfg.state & MST_ST_REJ_SPRLIST) && cfg.spr_n == 1, "a block up to the end");
			d.spr_list += 8;
			mst_desc_pack(&d, spr_table);
			mst_ref_config(&f, NULL, &cfg);
			CHECK((cfg.state & MST_ST_REJ_SPRLIST) && cfg.spr_n == 0, "a block past the end");
			d.spr_list = MST_BUF0_ADDR - 8;
			mst_desc_pack(&d, spr_table);
			mst_ref_config(&f, NULL, &cfg);
			CHECK((cfg.state & MST_ST_REJ_SPRLIST) && cfg.spr_n == 0, "a block below the regions");
			d.spr_count = 0;
			mst_desc_pack(&d, spr_table);
			mst_ref_config(&f, NULL, &cfg);
			CHECK(!(cfg.state & MST_ST_REJ_SPRLIST), "no sprites: the block is not checked");
			d.spr_count = 100; d.spr_list = MST_CLEAR_ADDR;
			mst_desc_pack(&d, spr_table);
			mst_ref_config(&f, NULL, &cfg);
			CHECK(cfg.spr_n == 64, "a count over 64 taken as 64 (%u)", cfg.spr_n);
		}
	}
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
	CHECK(MST_S_EVENTS + MST_EV_SLOTS * MST_EV_BYTES <= MST_STAT_SIZE && MST_STAT_ADDR + MST_STAT_SIZE <= MST_DESC_ADDR + 0x180u,
	      "2.2: the underrun events inside the status block, before the rasterizer's");
	CHECK(!((MST_ST_DDR_CLEARED | MST_ST_SDR_CLEARED) & (MST_ST_REJ_VIDEO * 2 - 1)) &&
	      MST_ST_DDR_CLEARED != MST_ST_SDR_CLEARED, "clear bits above the 1.2 bits");
	CHECK(!((MST_ST_REJ_SPRLIST | MST_ST_REJ_SPRITE) & (MST_ST_SDR_CLEARED * 2 - 1)) &&
	      MST_ST_REJ_SPRLIST != MST_ST_REJ_SPRITE, "1.6: sprite bits above the clear bits");
	CHECK(MST_ST_REJ_LAYER2 == (MST_ST_REJ_SPRITE << 1), "1.7: the layer 2 bit after the sprite bits");
	CHECK(MST_VERSION == 0x00010007u && MST_CORE_VERSION == 0x00020002u, "table 1.7, core 2.2");
	CHECK(MST_L2_ADDR >= MST_STAT_ADDR + MST_STAT_SIZE && MST_L2_ADDR + MST_L2_SIZE <= MST_BUF0_ADDR, "1.7: layer 2 in the table's page, after the status");
}

int main(void)
{
	test_blend();
	test_bilinear();
	test_csc();
	test_index();
	test_pack();
	test_bilinear_layer();
	test_layer2();
	test_checksum();
	test_bounds();
	test_sprites();
	test_clear();
	printf("%s (%d failures)\n", failures ? "FAILED" : "ok", failures);
	return failures ? 1 : 0;
}
