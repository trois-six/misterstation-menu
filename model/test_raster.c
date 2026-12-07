/* SPDX-License-Identifier: GPL-2.0-or-later
 *
 * MiSTerStation menu core: checks of the rasterizer's reference model:
 * its pixel arithmetic against the software renderer's (the functions of
 * MiSTerStation's src/core/renderer/software.rs, transcribed below as
 * they are written there), the descriptor's packing, the rules, and
 * identities of whole frames. Build and run: make -C model test
 *
 * Copyright (C) 2026 MiSTerStation contributors
 */
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "mst_raster.h"

static int failures;

#define CHECK(c, ...) do { if (!(c)) { failures++; printf("FAIL %s:%d: ", __FILE__, __LINE__); printf(__VA_ARGS__); printf("\n"); } } while (0)

static uint32_t rng = 1;
static uint32_t rnd(void) { rng ^= rng << 13; rng ^= rng >> 17; rng ^= rng << 5; return rng; }

/* ---- software.rs, transcribed ---------------------------------------------- */

/* fn lerp_texel: two channels per 32-bit lane pair */
static uint32_t sw_lerp_texel(uint32_t a, uint32_t b, uint32_t w)
{
	uint32_t iw = 256 - w;
	uint32_t rb = (((a & 0x00FF00FFu) * iw + (b & 0x00FF00FFu) * w) >> 8) & 0x00FF00FFu;
	uint32_t ag = (((a >> 8) & 0x00FF00FFu) * iw + ((b >> 8) & 0x00FF00FFu) * w) & 0xFF00FF00u;
	return rb | ag;
}

/* fn bilinear */
static uint32_t sw_bilinear(uint32_t r00, uint32_t r01, uint32_t r10, uint32_t r11, uint32_t wx, uint32_t wy)
{
	return sw_lerp_texel(sw_lerp_texel(r00, r01, wx), sw_lerp_texel(r10, r11, wx), wy);
}

static uint32_t sw_mul255(uint32_t a, uint32_t b)
{
	uint32_t t = a * b + 128;
	return (t + (t >> 8)) >> 8;
}

/* fn blend_k, the source-over branch (K: keep the alpha byte), and the
 * general factors for (One, Zero) */
static void sw_blend_k(uint32_t *dst, const uint32_t s[4], int over, int k)
{
	uint32_t d[3] = { (*dst >> 16) & 0xFF, (*dst >> 8) & 0xFF, *dst & 0xFF }, out[3];
	if (over) {
		if (s[3] == 0) return;
		if (s[3] == 255) {
			out[0] = s[0]; out[1] = s[1]; out[2] = s[2];
		} else if (k) {
			uint32_t a = s[3], ia = 255 - a;
			uint32_t alpha = a + sw_mul255(*dst >> 24, ia);
			*dst = alpha << 24 | (sw_mul255(s[0], a) + sw_mul255(d[0], ia)) << 16
				| (sw_mul255(s[1], a) + sw_mul255(d[1], ia)) << 8 | (sw_mul255(s[2], a) + sw_mul255(d[2], ia));
			return;
		} else {
			uint32_t a = s[3], ia = 255 - a;
			for (int c = 0; c < 3; c++) out[c] = sw_mul255(s[c], a) + sw_mul255(d[c], ia);
		}
	} else {
		for (int c = 0; c < 3; c++) {
			uint32_t v = sw_mul255(s[c], 255) + sw_mul255(d[c], 0);
			out[c] = v > 255 ? 255 : v;
		}
	}
	*dst = 0xFF000000u | out[0] << 16 | out[1] << 8 | out[2];
}

/* ---- checks ------------------------------------------------------------------- */

static void test_arith(void)
{
	/* the per-channel lerp is lerp_texel's, every value and weight of a
	 * channel, and bilinear's two steps on random texels */
	for (uint32_t a = 0; a < 256; a++)
		for (uint32_t b = 0; b < 256; b++)
			for (uint32_t w = 0; w < 256; w += 3) {
				uint32_t p = sw_lerp_texel(a | a << 8 | a << 16 | a << 24, b | b << 8 | b << 16 | b << 24, w);
				uint32_t m = mst_r_lerp(a, b, w);
				CHECK((p & 255) == m && ((p >> 8) & 255) == m && ((p >> 16) & 255) == m && (p >> 24) == m,
					"lerp a=%u b=%u w=%u", a, b, w);
				/* a + floor((b - a) * w / 256), the RTL's form */
				CHECK((uint32_t)((int32_t)a + (((int32_t)b - (int32_t)a) * (int32_t)w >> 8)) == m, "lerp floor form a=%u b=%u w=%u", a, b, w);
			}
	for (int i = 0; i < 200000; i++) {
		uint32_t t[4] = { rnd(), rnd(), rnd(), rnd() }, wx = rnd() & 255, wy = rnd() & 255;
		uint32_t p = sw_bilinear(t[0], t[1], t[2], t[3], wx, wy);
		for (int c = 0; c < 4; c++) {
			uint32_t sh = 8 * (uint32_t)c;
			uint32_t m = mst_r_lerp(mst_r_lerp((t[0] >> sh) & 255, (t[1] >> sh) & 255, wx),
				mst_r_lerp((t[2] >> sh) & 255, (t[3] >> sh) & 255, wx), wy);
			CHECK(((p >> sh) & 255) == m, "bilinear channel %d", c);
		}
	}
	/* mul255 by 255 keeps, mul255 is the software's */
	for (uint32_t a = 0; a < 256; a++) {
		CHECK(mst_r_mul255(a, 255) == a, "mul255 by 255 a=%u", a);
		for (uint32_t b = 0; b < 256; b++)
			CHECK(mst_r_mul255(a, b) == sw_mul255(a, b), "mul255 a=%u b=%u", a, b);
	}
	/* the blend is blend_k's: over with and without the kept alpha, copy */
	for (int i = 0; i < 2000000; i++) {
		uint32_t s[4] = { rnd() & 255, rnd() & 255, rnd() & 255, rnd() & 255 }, d = rnd();
		uint32_t m, w;
		if (i % 7 == 0) s[3] = 0;
		if (i % 7 == 1) s[3] = 255;
		for (int mode = 0; mode < 3; mode++) {
			m = d; w = d;
			mst_r_blend(&m, s, mode == 2 ? MST_RB_COPY : MST_RB_OVER, mode == 1);
			sw_blend_k(&w, s, mode != 2, mode == 1);
			CHECK(m == w, "blend mode %d s=%u,%u,%u,%u d=%08x: %08x / %08x", mode, s[0], s[1], s[2], s[3], d, m, w);
		}
	}
}

static void test_pack(void)
{
	for (int i = 0; i < 1000; i++) {
		struct mst_rquad q, r;
		struct mst_rctl c, d;
		uint8_t b[MST_RQ_SIZE], cb[MST_RC_SIZE];
		memset(&q, 0, sizeof q);
		q.op = rnd() & 15; q.tex = rnd() & 1; q.linear = rnd() & 1; q.blend = rnd() & 3; q.keep = rnd() & 1; q.xrgb = rnd() & 1;
		q.px0 = rnd() & 0xFFFF; q.py0 = rnd() & 0xFFFF; q.px1 = rnd() & 0xFFFF; q.py1 = rnd() & 0xFFFF;
		q.base = rnd(); q.stride = rnd() & 0xFFFF; q.w = rnd() & 0xFFFF; q.h = rnd() & 0xFFFF;
		q.u0 = rnd(); q.du = rnd(); q.v0 = rnd(); q.dv = rnd(); q.color = rnd();
		mst_rquad_pack(&q, b);
		mst_rquad_unpack(b, &r);
		CHECK(!memcmp(&q, &r, sizeof q), "quad pack round trip");
		memset(&c, 0, sizeof c);
		c.seq = rnd(); c.list = rnd(); c.count = rnd(); c.target = rnd(); c.stride = rnd() & 0xFFFF;
		c.area_x = rnd() & 0xFFFF; c.area_y = rnd() & 0xFFFF; c.area_w = rnd() & 0xFFFF; c.area_h = rnd() & 0xFFFF;
		c.flags = rnd(); c.clear = rnd();
		mst_rctl_pack(&c, cb);
		CHECK(mst_rctl_unpack(cb, &d) == 1 && !memcmp(&c, &d, sizeof c), "control pack round trip");
		cb[MST_RC_MAGIC_OFF] ^= 1;
		CHECK(mst_rctl_unpack(cb, &d) == 0, "control magic");
	}
	/* the beats the RTL reads: op and the corners in the first two */
	{
		struct mst_rquad q;
		uint8_t b[MST_RQ_SIZE];
		memset(&q, 0, sizeof q);
		q.op = 1; q.tex = 1; q.px0 = 3; q.py0 = 4; q.px1 = 5; q.py1 = 6; q.color = 0x11223344u;
		mst_rquad_pack(&q, b);
		CHECK(b[0] == 0x11 && b[4] == 3 && b[6] == 4 && b[8] == 5 && b[10] == 6 && b[0x2C] == 0x44, "descriptor layout");
	}
}

static void test_pace(void)
{
	CHECK(MST_RC_PACE_OF(MST_RC_PACE(16)) == 16 && MST_RC_PACE(16) == 0x1000u, "pace field");
	CHECK(MST_RC_PACE_OF(0xFFFF00FFu) == 0, "pace field alone");
	CHECK(mst_raster_pace_max_beats(1000, 0) == 1000 && mst_raster_pace_max_beats(1000, 4) == 1000, "no cap");
	CHECK(mst_raster_pace_max_beats(1600, 16) == 400 + 64, "pace 16: a beat every 4 clocks");
	CHECK(mst_raster_pace_max_beats(1000, 5) == 800 + 64, "pace 5: the core's 853 MB/s");
}

static struct mst_rctl good_ctl(void)
{
	struct mst_rctl c;
	memset(&c, 0, sizeof c);
	c.list = MST_SC_LIST; c.count = 4; c.target = MST_SC_PAGE; c.stride = 3840;
	c.area_w = 960; c.area_h = 540;
	return c;
}

static void test_rules(void)
{
	struct mst_rctl c = good_ctl(), d;
	struct mst_rquad q;
	CHECK(mst_raster_ctl_ok(&c), "good control block");
	d = c; d.area_w = 0; CHECK(!mst_raster_ctl_ok(&d), "width 0");
	d = c; d.area_w = 1026; CHECK(!mst_raster_ctl_ok(&d), "width over the band");
	d = c; d.area_w = 1024; d.stride = 4096; CHECK(mst_raster_ctl_ok(&d), "1024 wide");
	d = c; d.area_w = 961; CHECK(!mst_raster_ctl_ok(&d), "odd width");
	d = c; d.area_x = 1; d.area_w = 958; CHECK(!mst_raster_ctl_ok(&d), "odd x");
	d = c; d.area_h = 0; CHECK(!mst_raster_ctl_ok(&d), "height 0");
	d = c; d.target += 4; CHECK(!mst_raster_ctl_ok(&d), "target alignment");
	d = c; d.stride += 4; CHECK(!mst_raster_ctl_ok(&d), "stride alignment");
	d = c; d.list += 4; CHECK(!mst_raster_ctl_ok(&d), "list alignment");
	d = c; d.target = MST_DESC_ADDR; CHECK(!mst_raster_ctl_ok(&d), "target below the regions");
	d = c; d.target = 0x3FFFF000u; CHECK(!mst_raster_ctl_ok(&d), "target past the regions");
	d = c; d.target = 0x40000000u - 540 * 3840; CHECK(mst_raster_ctl_ok(&d), "target up to the end");
	d = c; d.target = 0x40000000u - 540 * 3840 + 8; CHECK(!mst_raster_ctl_ok(&d), "target one word past the end");
	d = c; d.count = 1000; CHECK(mst_raster_count(&d) == MST_R_QUADS_MAX, "count capped");
	memset(&q, 0, sizeof q);
	q.op = MST_RQ_OP_QUAD; q.px0 = 0; q.py0 = 0; q.px1 = 960; q.py1 = 540;
	CHECK(mst_raster_quad_ok(&c, &q) == 1, "solid quad");
	q.op = MST_RQ_OP_NOP; CHECK(mst_raster_quad_ok(&c, &q) == 0, "nop");
	q.op = 7; CHECK(mst_raster_quad_ok(&c, &q) == 0, "unknown op skipped");
	q.op = MST_RQ_OP_QUAD; q.px1 = 961; CHECK(mst_raster_quad_ok(&c, &q) == -1, "past the area");
	q.px1 = 960; q.py1 = 0; CHECK(mst_raster_quad_ok(&c, &q) == -1, "empty");
	q.py1 = 540; q.blend = 2; CHECK(mst_raster_quad_ok(&c, &q) == -1, "reserved blend");
	q.blend = 0; q.tex = 1; q.base = MST_SC_TEX; q.stride = 400; q.w = 100; q.h = 10;
	CHECK(mst_raster_quad_ok(&c, &q) == 1, "textured");
	q.w = 2048; CHECK(mst_raster_quad_ok(&c, &q) == -1, "too wide");
	q.w = 2047; q.stride = 8188; CHECK(mst_raster_quad_ok(&c, &q) == 1, "widest");
	q.base += 2; CHECK(mst_raster_quad_ok(&c, &q) == -1, "texel alignment");
	q.base = 0x40000000u - 9 * 8188 - 2047 * 4; q.h = 10; CHECK(mst_raster_quad_ok(&c, &q) == 1, "texture up to the end");
	q.base += 4; CHECK(mst_raster_quad_ok(&c, &q) == -1, "texture past the end");
}

/* ---- frames --------------------------------------------------------------------- */

#define MEM_LO   0x21800000u
#define MEM_LO_N 0x02800000u    /* to 0x23FFFFFF */
#define MEM_HI   MST_SC_TEX
#define MEM_HI_N MST_SC_TEX_SIZE

static uint8_t *mem_lo, *mem_hi;

static uint8_t *at(uint32_t a)
{
	if (a >= MEM_LO && a - MEM_LO < MEM_LO_N - 3) return mem_lo + (a - MEM_LO);
	if (a >= MEM_HI && a - MEM_HI < MEM_HI_N - 3) return mem_hi + (a - MEM_HI);
	fprintf(stderr, "address %08x outside the test memory\n", a);
	abort();
}

static uint32_t rd(void *ctx, uint32_t a) { const uint8_t *p = at(a); (void)ctx; return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }
static void wr(void *ctx, uint32_t a, uint32_t v) { uint8_t *p = at(a); (void)ctx; p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); p[2] = (uint8_t)(v >> 16); p[3] = (uint8_t)(v >> 24); }

static void test_frames(void)
{
	struct mst_rctl c;
	struct mst_rstat st;
	mem_lo = calloc(MEM_LO_N, 1);
	mem_hi = calloc(MEM_HI_N, 1);
	if (!mem_lo || !mem_hi) abort();

	/* bilinear at whole texels is nearest */
	{
		struct mst_rquad q;
		uint8_t b[MST_RQ_SIZE];
		uint32_t s1[4], s2[4];
		mst_rscene_build(MST_SC_RANDOM, 3, wr, NULL, &c);
		memset(&q, 0, sizeof q);
		q.op = 1; q.tex = 1; q.base = MST_SC_TEX; q.stride = 4 * 50; q.w = 50; q.h = 40; q.color = 0xFFFFFFFFu;
		q.px0 = 0; q.py0 = 0; q.px1 = 100; q.py1 = 100;
		for (int i = 0; i < 2000; i++) {
			uint32_t x = rnd() % 100, y = rnd() % 100;
			q.u0 = (uint32_t)((int32_t)(rnd() % 80) - 20) << 16; q.du = (rnd() % 3) << 16;
			q.v0 = (uint32_t)((int32_t)(rnd() % 80) - 20) << 16; q.dv = (rnd() % 3) << 16;
			q.linear = 0; mst_raster_sample(&q, x, y, rd, NULL, s1);
			q.linear = 1; mst_raster_sample(&q, x, y, rd, NULL, s2);
			CHECK(!memcmp(s1, s2, sizeof s1), "bilinear at whole texels");
		}
		(void)b;
	}

	/* every scene draws; the random ones refuse some quads; a frame drawn
	 * twice is the same */
	for (int sc = 0; sc < MST_SC_COUNT; sc++) {
		uint32_t crc1;
		memset(mem_lo, 0, MEM_LO_N);
		mst_rscene_build(sc, 7, wr, NULL, &c);
		CHECK(mst_raster_ctl_ok(&c), "scene %s control block", mst_rscene_name(sc));
		mst_raster_draw(&c, rd, wr, NULL, &st);
		crc1 = st.crc;
		printf("  scene %-12s %3u quads, %3u refused, %8u layer-pixels, crc %08x\n",
			mst_rscene_name(sc), st.quads, st.refused, st.pixels, st.crc);
		CHECK(st.quads > 0, "scene %s draws", mst_rscene_name(sc));
		mst_raster_draw(&c, rd, wr, NULL, &st);
		CHECK(st.crc == crc1, "scene %s again", mst_rscene_name(sc));
		/* the rate cap changes no pixel */
		c.flags = MST_RC_PACE(1 + rnd() % 255);
		CHECK(mst_raster_ctl_ok(&c), "scene %s with a rate cap", mst_rscene_name(sc));
		mst_raster_draw(&c, rd, wr, NULL, &st);
		CHECK(st.crc == crc1 && st.state == st.refused << 16, "scene %s with a rate cap", mst_rscene_name(sc));
		c.flags = 0;
		/* the CRC is that of the page's area */
		{
			uint32_t crc = 0;
			for (uint32_t y = 0; y < c.area_h; y++)
				crc = mst_r_crc32(crc, at(c.target + (c.area_y + y) * c.stride + c.area_x * 4), c.area_w * 4);
			CHECK(crc == st.crc, "scene %s: the status CRC is the page's", mst_rscene_name(sc));
		}
	}
	{
		uint32_t refused = 0;
		for (uint32_t seed = 0; seed < 20; seed++) {
			mst_rscene_build(MST_SC_RANDOM, seed, wr, NULL, &c);
			mst_raster_draw(&c, rd, wr, NULL, &st);
			refused += st.refused;
			CHECK(st.state == st.refused << 16, "state word");
		}
		CHECK(refused > 0, "the random scenes refuse quads");
	}
	/* a refused frame writes nothing */
	{
		uint32_t before = rd(NULL, MST_SC_PAGE);
		mst_rscene_build(MST_SC_SOLID, 0, wr, NULL, &c);
		c.target += 4;
		mst_raster_draw(&c, rd, wr, NULL, &st);
		CHECK(st.state == MST_RS_ST_REFUSED && rd(NULL, MST_SC_PAGE) == before, "refused frame");
	}
	free(mem_lo);
	free(mem_hi);
}

int main(void)
{
	test_arith();
	test_pack();
	test_pace();
	test_rules();
	test_frames();
	if (failures) {
		printf("raster model: %d failures\n", failures);
		return 1;
	}
	printf("raster model: all checks pass\n");
	return 0;
}
