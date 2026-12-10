/* SPDX-License-Identifier: GPL-2.0-or-later
 *
 * MiSTerStation menu core: the rasterizer's reference model and synthetic
 * scenes. See mst_raster.h and docs/rasterizer.md.
 *
 * Copyright (C) 2026 MiSTerStation contributors
 */
#include <math.h>
#include <stdlib.h>
#include <string.h>
#include "mst_raster.h"

/* ---- packing -------------------------------------------------------------- */

static void put32(uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t)v; p[1] = (uint8_t)(v >> 8); p[2] = (uint8_t)(v >> 16); p[3] = (uint8_t)(v >> 24);
}

static uint32_t get32(const uint8_t *p)
{
	return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24;
}

void mst_rctl_pack(const struct mst_rctl *c, uint8_t out[MST_RC_SIZE])
{
	memset(out, 0, MST_RC_SIZE);
	put32(out + MST_RC_SEQ, c->seq);
	put32(out + MST_RC_LIST, c->list);
	put32(out + MST_RC_COUNT, c->count);
	put32(out + MST_RC_TARGET, c->target);
	put32(out + MST_RC_STRIDE, c->stride & 0xFFFFu);
	put32(out + MST_RC_AREA, (c->area_x & 0xFFFFu) | c->area_y << 16);
	put32(out + MST_RC_AREA_SIZE, (c->area_w & 0xFFFFu) | c->area_h << 16);
	put32(out + MST_RC_FLAGS, c->flags);
	put32(out + MST_RC_CLEAR, c->clear);
	put32(out + MST_RC_MAGIC_OFF, MST_RC_MAGIC);
}

int mst_rctl_unpack(const uint8_t in[MST_RC_SIZE], struct mst_rctl *c)
{
	uint32_t a = get32(in + MST_RC_AREA), s = get32(in + MST_RC_AREA_SIZE);
	c->seq = get32(in + MST_RC_SEQ);
	c->list = get32(in + MST_RC_LIST);
	c->count = get32(in + MST_RC_COUNT);
	c->target = get32(in + MST_RC_TARGET);
	c->stride = get32(in + MST_RC_STRIDE) & 0xFFFFu;
	c->area_x = a & 0xFFFFu; c->area_y = a >> 16;
	c->area_w = s & 0xFFFFu; c->area_h = s >> 16;
	c->flags = get32(in + MST_RC_FLAGS);
	c->clear = get32(in + MST_RC_CLEAR);
	return get32(in + MST_RC_MAGIC_OFF) == MST_RC_MAGIC;
}

void mst_rquad_pack(const struct mst_rquad *q, uint8_t out[MST_RQ_SIZE])
{
	uint32_t op = (q->op & MST_RQ_OP_MASK) | (q->tex ? MST_RQ_TEX : 0) | (q->linear ? MST_RQ_LINEAR : 0)
		| MST_RQ_BLEND(q->blend) | (q->keep ? MST_RQ_KEEP : 0) | (q->xrgb ? MST_RQ_XRGB : 0);
	memset(out, 0, MST_RQ_SIZE);
	put32(out + MST_RQ_OP, op);
	put32(out + MST_RQ_P0, (q->px0 & 0xFFFFu) | q->py0 << 16);
	put32(out + MST_RQ_P1, (q->px1 & 0xFFFFu) | q->py1 << 16);
	put32(out + MST_RQ_BASE, q->base);
	put32(out + MST_RQ_STRIDE, q->stride & 0xFFFFu);
	put32(out + MST_RQ_SIZE_WH, (q->w & 0xFFFFu) | q->h << 16);
	put32(out + MST_RQ_TABLE, q->table);
	put32(out + MST_RQ_U0, q->u0);
	put32(out + MST_RQ_DU, q->du);
	put32(out + MST_RQ_V0, q->v0);
	put32(out + MST_RQ_DV, q->dv);
	put32(out + MST_RQ_COLOR, q->color);
}

void mst_rquad_unpack(const uint8_t in[MST_RQ_SIZE], struct mst_rquad *q)
{
	uint32_t op = get32(in + MST_RQ_OP), p0 = get32(in + MST_RQ_P0), p1 = get32(in + MST_RQ_P1);
	uint32_t wh = get32(in + MST_RQ_SIZE_WH);
	q->op = op & MST_RQ_OP_MASK;
	q->tex = !!(op & MST_RQ_TEX);
	q->linear = !!(op & MST_RQ_LINEAR);
	q->blend = (op >> 6) & 3u;
	q->keep = !!(op & MST_RQ_KEEP);
	q->xrgb = !!(op & MST_RQ_XRGB);
	q->px0 = p0 & 0xFFFFu; q->py0 = p0 >> 16;
	q->px1 = p1 & 0xFFFFu; q->py1 = p1 >> 16;
	q->base = get32(in + MST_RQ_BASE);
	q->stride = get32(in + MST_RQ_STRIDE) & 0xFFFFu;
	q->w = wh & 0xFFFFu; q->h = wh >> 16;
	q->table = get32(in + MST_RQ_TABLE);
	q->u0 = get32(in + MST_RQ_U0);
	q->du = get32(in + MST_RQ_DU);
	q->v0 = get32(in + MST_RQ_V0);
	q->dv = get32(in + MST_RQ_DV);
	q->color = get32(in + MST_RQ_COLOR);
}

/* ---- rules ------------------------------------------------------------------ */

uint64_t mst_raster_pace_max_beats(uint64_t clocks, uint32_t pace)
{
	if (pace <= 4)
		return clocks;
	return clocks * 4 / pace + 64;
}

uint32_t mst_raster_count(const struct mst_rctl *c)
{
	return c->count > MST_R_QUADS_MAX ? MST_R_QUADS_MAX : c->count;
}

int mst_raster_ctl_ok(const struct mst_rctl *c)
{
	uint64_t end;
	if (c->area_w < 2 || c->area_w > MST_R_AREA_W_MAX || (c->area_w & 1) || (c->area_x & 1) || c->area_h == 0)
		return 0;
	if (c->area_x + c->area_w > MST_R_COORD_MAX || c->area_y + c->area_h > MST_R_COORD_MAX)
		return 0;
	if ((c->target & 7) || (c->stride & 7) || (c->list & 7))
		return 0;
	if (c->target < MST_LAYER_MIN || c->list < MST_LAYER_MIN)
		return 0;
	end = (uint64_t)c->target + (uint64_t)(c->area_y + c->area_h - 1) * c->stride + (uint64_t)(c->area_x + c->area_w) * 4;
	if (end > MST_LAYER_END)
		return 0;
	if ((uint64_t)c->list + (uint64_t)mst_raster_count(c) * MST_RQ_SIZE > MST_LAYER_END)
		return 0;
	return 1;
}

int mst_raster_quad_ok(const struct mst_rctl *c, const struct mst_rquad *q)
{
	if (q->op != MST_RQ_OP_QUAD && q->op != MST_RQ_OP_AFFINE)
		return 0;
	if (q->op == MST_RQ_OP_AFFINE) {
		uint64_t end;
		if (!q->tex || (q->table & 7) || q->table < MST_LAYER_MIN || q->w > MST_R_COORD_MAX - 1
		    || q->h > MST_R_AFF_H_MAX)
			return -1;
		end = (uint64_t)q->table + (uint64_t)(q->py1 > q->py0 ? q->py1 - q->py0 : 0) * MST_RT_SIZE;
		if (end > MST_LAYER_END)
			return -1;
	}
	if (q->blend > MST_RB_COPY)
		return -1;
	if (q->px0 >= q->px1 || q->py0 >= q->py1)
		return -1;
	if (q->px0 < c->area_x || q->px1 > c->area_x + c->area_w || q->py0 < c->area_y || q->py1 > c->area_y + c->area_h)
		return -1;
	if (q->tex) {
		uint64_t end;
		if (q->w == 0 || q->h == 0 || (q->op == MST_RQ_OP_QUAD && q->w > MST_R_TEX_W_MAX) || q->h > MST_R_COORD_MAX)
			return -1;
		if ((q->base & 3) || q->base < MST_LAYER_MIN)
			return -1;
		end = (uint64_t)q->base + (uint64_t)(q->h - 1) * q->stride + (uint64_t)q->w * 4;
		if (end > MST_LAYER_END)
			return -1;
	}
	return 1;
}

/* ---- the software renderer's integer core -------------------------------- */

uint32_t mst_r_mul255(uint32_t a, uint32_t b)
{
	uint32_t t = a * b + 128;
	return (t + (t >> 8)) >> 8;
}

uint32_t mst_r_lerp(uint32_t a, uint32_t b, uint32_t w)
{
	return (a * (256 - w) + b * w) >> 8;
}

void mst_r_blend(uint32_t *d, const uint32_t s[4], unsigned blend, int keep)
{
	uint32_t da = *d >> 24, dr = (*d >> 16) & 255, dg = (*d >> 8) & 255, db = *d & 255;
	uint32_t a = s[3], ia = 255 - a, alpha;
	if (blend == MST_RB_COPY) {
		/* blend_k's general factors: mul255(s, 255) + mul255(d, 0), opaque */
		*d = 0xFF000000u | s[0] << 16 | s[1] << 8 | s[2];
		return;
	}
	if (a == 0 && !keep)
		return;   /* blend_k returns: the pixel as it was, alpha too */
	alpha = keep ? a + mst_r_mul255(da, ia) : 255;
	*d = alpha << 24
		| (mst_r_mul255(s[0], a) + mst_r_mul255(dr, ia)) << 16
		| (mst_r_mul255(s[1], a) + mst_r_mul255(dg, ia)) << 8
		| (mst_r_mul255(s[2], a) + mst_r_mul255(db, ia));
}

/* ---- sampling --------------------------------------------------------------- */

/* the texel index of a 16.16 coordinate: its integer part, arithmetic */
static int32_t texel_index(uint32_t t)
{
	return (int32_t)(int16_t)(uint16_t)(t >> 16);
}

static uint32_t clampi(int32_t i, uint32_t n)
{
	return i < 0 ? 0 : (uint32_t)i > n - 1 ? n - 1 : (uint32_t)i;
}

static void texel(const struct mst_rquad *q, uint32_t col, uint32_t row, mst_rd32 rd, void *ctx, uint32_t t[4])
{
	uint32_t p = rd(ctx, q->base + row * q->stride + col * 4);
	t[0] = (p >> 16) & 255;
	t[1] = (p >> 8) & 255;
	t[2] = p & 255;
	t[3] = q->xrgb ? 255 : p >> 24;
}

void mst_raster_sample(const struct mst_rquad *q, uint32_t x, uint32_t y, mst_rd32 rd, void *ctx, uint32_t s[4])
{
	uint32_t t[4] = { 255, 255, 255, 255 };
	uint32_t u = q->u0 + (x - q->px0) * q->du;
	uint32_t v = q->v0 + (y - q->py0) * q->dv;
	uint32_t c[4] = { q->color >> 24, (q->color >> 16) & 255, (q->color >> 8) & 255, q->color & 255 };
	if (q->tex && !q->linear) {
		texel(q, clampi(texel_index(u), q->w), clampi(texel_index(v), q->h), rd, ctx, t);
	} else if (q->tex) {
		/* Sampler::taps and bilinear: 24.8 coordinates (u >> 8), the
		 * taps clamped, each lerp floored to 8 bits, along the row first */
		int32_t i = texel_index(u), j = texel_index(v);
		uint32_t wx = (u >> 8) & 255, wy = (v >> 8) & 255;
		uint32_t a = clampi(i, q->w), b = clampi(i + 1, q->w);
		uint32_t r0 = clampi(j, q->h), r1 = clampi(j + 1, q->h);
		uint32_t t00[4], t01[4], t10[4], t11[4];
		texel(q, a, r0, rd, ctx, t00);
		texel(q, b, r0, rd, ctx, t01);
		texel(q, a, r1, rd, ctx, t10);
		texel(q, b, r1, rd, ctx, t11);
		for (int k = 0; k < 4; k++)
			t[k] = mst_r_lerp(mst_r_lerp(t00[k], t01[k], wx), mst_r_lerp(t10[k], t11[k], wx), wy);
	}
	/* modulate */
	for (int k = 0; k < 4; k++)
		s[k] = mst_r_mul255(t[k], c[k]);
}

/* the bilinear sample of the texels around the 24.8 coordinates (iu, iv)
 * (Sampler::taps, clamped) and the nearest texel's, [r, g, b, a] */
static void sample_at(const struct mst_rquad *q, int32_t iu, int32_t iv, int linear, mst_rd32 rd, void *ctx,
                      uint32_t t[4])
{
	if (!linear) {
		texel(q, clampi(iu, q->w), clampi(iv, q->h), rd, ctx, t);
		return;
	}
	{
		int32_t i = iu >> 8, j = iv >> 8;
		uint32_t wx = (uint32_t)iu & 255, wy = (uint32_t)iv & 255;
		uint32_t a = clampi(i, q->w), b = clampi(i + 1, q->w);
		uint32_t r0 = clampi(j, q->h), r1 = clampi(j + 1, q->h);
		uint32_t t00[4], t01[4], t10[4], t11[4];
		texel(q, a, r0, rd, ctx, t00);
		texel(q, b, r0, rd, ctx, t01);
		texel(q, a, r1, rd, ctx, t10);
		texel(q, b, r1, rd, ctx, t11);
		for (int k = 0; k < 4; k++)
			t[k] = mst_r_lerp(mst_r_lerp(t00[k], t01[k], wx), mst_r_lerp(t10[k], t11[k], wx), wy);
	}
}

void mst_raster_sample_affine(const struct mst_rquad *q, int64_t u, int64_t v, mst_rd32 rd, void *ctx, uint32_t s[4])
{
	uint32_t t[4];
	uint32_t c[4] = { q->color >> 24, (q->color >> 16) & 255, (q->color >> 8) & 255, q->color & 255 };
	if (q->linear)
		/* affine.rs's fixed_linear: (t >> 24) as i32 - 128 */
		sample_at(q, (int32_t)(uint32_t)(u >> 24) - 128, (int32_t)(uint32_t)(v >> 24) - 128, 1, rd, ctx, t);
	else
		/* fetch_argb(u >> 16, v >> 16): ((u >> 16) >> 16) as i32 */
		sample_at(q, (int32_t)(uint32_t)(u >> 32), (int32_t)(uint32_t)(v >> 32), 0, rd, ctx, t);
	for (int k = 0; k < 4; k++)
		s[k] = mst_r_mul255(t[k], c[k]);
}

/* AFFINE: the triangle's rows from its table; returns the pixels drawn */
static uint32_t draw_affine(const struct mst_rctl *c, const struct mst_rquad *q, uint32_t *area, mst_rd32 rd, void *ctx)
{
	uint32_t drawn = 0;
	int64_t su = mst_rquad_su(q), sv = mst_rquad_sv(q);
	for (uint32_t y = q->py0; y < q->py1; y++) {
		uint32_t e = q->table + (y - q->py0) * MST_RT_SIZE, xs = rd(ctx, e);
		uint32_t x0 = xs & 0xFFFFu, x1 = xs >> 16;
		int64_t u = (int64_t)((uint64_t)rd(ctx, e + 12) << 32 | rd(ctx, e + 8));
		int64_t v = (int64_t)((uint64_t)rd(ctx, e + 20) << 32 | rd(ctx, e + 16));
		if (x0 >= x1 || x0 < q->px0 || x1 > q->px1)
			continue;
		for (uint32_t x = x0; x < x1; x++) {
			uint32_t s[4];
			mst_raster_sample_affine(q, u, v, rd, ctx, s);
			mst_r_blend(&area[(size_t)(y - c->area_y) * c->area_w + (x - c->area_x)], s, q->blend, q->keep);
			u = (int64_t)((uint64_t)u + (uint64_t)su);
			v = (int64_t)((uint64_t)v + (uint64_t)sv);
		}
		drawn += x1 - x0;
	}
	return drawn;
}

void mst_raster_draw(const struct mst_rctl *c, mst_rd32 rd, mst_wr32 wr, void *ctx, struct mst_rstat *st)
{
	uint32_t n = mst_raster_count(c), *area;
	memset(st, 0, sizeof *st);
	st->seq = c->seq;
	if (!mst_raster_ctl_ok(c)) {
		st->state = MST_RS_ST_REFUSED;
		return;
	}
	area = (uint32_t *)malloc((size_t)c->area_w * c->area_h * 4);
	if (!area)
		abort();
	for (size_t i = 0; i < (size_t)c->area_w * c->area_h; i++)
		area[i] = c->clear;
	for (uint32_t k = 0; k < n; k++) {
		uint8_t b[MST_RQ_SIZE];
		struct mst_rquad q;
		int ok;
		for (uint32_t i = 0; i < MST_RQ_SIZE; i += 4)
			put32(b + i, rd(ctx, c->list + k * MST_RQ_SIZE + i));
		mst_rquad_unpack(b, &q);
		ok = mst_raster_quad_ok(c, &q);
		if (ok < 0)
			st->refused++;
		if (ok <= 0)
			continue;
		st->quads++;
		if (q.op == MST_RQ_OP_AFFINE) {
			st->pixels += draw_affine(c, &q, area, rd, ctx);
			continue;
		}
		st->pixels += (q.px1 - q.px0) * (q.py1 - q.py0);
		for (uint32_t y = q.py0; y < q.py1; y++)
			for (uint32_t x = q.px0; x < q.px1; x++) {
				uint32_t s[4];
				mst_raster_sample(&q, x, y, rd, ctx, s);
				mst_r_blend(&area[(size_t)(y - c->area_y) * c->area_w + (x - c->area_x)], s, q.blend, q.keep);
			}
	}
	st->crc = 0;
	for (uint32_t y = 0; y < c->area_h; y++) {
		uint32_t row = c->target + (c->area_y + y) * c->stride + c->area_x * 4;
		for (uint32_t x = 0; x < c->area_w; x++) {
			uint8_t p[4];
			uint32_t v = area[(size_t)y * c->area_w + x];
			put32(p, v);
			st->crc = mst_r_crc32(st->crc, p, 4);
			wr(ctx, row + x * 4, v);
		}
	}
	st->state = st->refused << 16;
	free(area);
}

uint32_t mst_r_crc32(uint32_t crc, const uint8_t *p, size_t n)
{
	static const uint32_t t[16] = {
		0x00000000, 0x1DB71064, 0x3B6E20C8, 0x26D930AC, 0x76DC4190, 0x6B6B51F4, 0x4DB26158, 0x5005713C,
		0xEDB88320, 0xF00F9344, 0xD6D6A3E8, 0xCB61B38C, 0x9B64C2B0, 0x86D3D2D4, 0xA00AE278, 0xBDBDF21C,
	};
	crc = ~crc;
	while (n--) {
		crc ^= *p++;
		crc = (crc >> 4) ^ t[crc & 15];
		crc = (crc >> 4) ^ t[crc & 15];
	}
	return ~crc;
}

/* ---- synthetic scenes ------------------------------------------------------- */

static const char *const scene_names[MST_SC_COUNT] = {
	"batocera", "batocera-lv", "bilin-1x", "bilin-down", "bilin-up", "nearest-1x", "solid", "glyphs", "random",
	"turned", "turned-random", "turned-big", "empty-tail",
};

const char *mst_rscene_name(int scene)
{
	return scene >= 0 && scene < MST_SC_COUNT ? scene_names[scene] : "?";
}

struct builder {
	mst_wr32 wr;
	void *ctx;
	uint32_t tex_next;   /* next free texture byte */
	uint32_t n;          /* quads written */
	uint32_t rng;
};

static uint32_t brnd(struct builder *b)
{
	b->rng ^= b->rng << 13; b->rng ^= b->rng >> 17; b->rng ^= b->rng << 5;
	return b->rng;
}

static uint32_t brange(struct builder *b, uint32_t lo, uint32_t hi)   /* [lo, hi] */
{
	return lo + brnd(b) % (hi - lo + 1);
}

/* texture kinds */
enum { TX_PICTURE, TX_OVERLAY, TX_LOGO, TX_ATLAS, TX_NOISE, TX_PLAIN };

static uint32_t isqrt_u(uint32_t v)
{
	uint32_t r = 0, bit = 1u << 30;
	while (bit > v) bit >>= 2;
	while (bit) {
		if (v >= r + bit) { v -= r + bit; r = (r >> 1) + bit; }
		else r >>= 1;
		bit >>= 2;
	}
	return r;
}

static uint32_t texel_of(int kind, uint32_t seed, uint32_t x, uint32_t y, uint32_t w, uint32_t h)
{
	uint32_t hsh = (x * 0x9E3779B1u) ^ (y * 0x85EBCA77u) ^ (seed * 0xC2B2AE3Du);
	hsh ^= hsh >> 15; hsh *= 0x2C1B3C6Du; hsh ^= hsh >> 12;
	switch (kind) {
	case TX_PICTURE: {
		uint32_t r = (x * 255 / w + seed * 37) & 255, g = (y * 255 / h + seed * 91) & 255;
		uint32_t b = ((x ^ y) + seed * 13) & 255;
		return 0xFF000000u | r << 16 | g << 8 | b;
	}
	case TX_OVERLAY: {
		/* transparent but the bottom quarter (a vertical ramp) and a left band */
		uint32_t a = 0;
		if (y >= h * 3 / 4) a = (y - h * 3 / 4) * 200 / (h / 4 + 1);
		if (x < w / 16) a = a > 120 ? a : 120;
		return a << 24 | 0x00101820u;
	}
	case TX_LOGO: {
		/* an ellipse with a soft edge, colour bands */
		int32_t dx = (int32_t)(2 * x + 1) - (int32_t)w, dy = (int32_t)(2 * y + 1) - (int32_t)h;
		uint64_t d2 = (uint64_t)((int64_t)dx * dx) * h * h + (uint64_t)((int64_t)dy * dy) * w * w;
		uint64_t r2 = (uint64_t)w * w * h * h;
		uint32_t a, c = ((x / 8 + seed) & 1) ? 0x00F0C040u : 0x0040A0F0u;
		if (d2 >= r2) a = 0;
		else {
			uint32_t d = isqrt_u((uint32_t)((r2 - d2) * 1024 / r2));   /* 0 - 32 */
			a = d >= 8 ? 255 : d * 32;
		}
		return a << 24 | c;
	}
	case TX_ATLAS: {
		/* 12x16 cells of glyph-like strokes */
		uint32_t cx = x % 12, cy = y % 16, cell = (x / 12) * 31 + (y / 16) * 7 + seed;
		uint32_t on = ((cx == 2 + cell % 7) || (cy == 3 + cell % 9) || (cx + cy == 8 + cell % 5)) && cx > 0 && cx < 11 && cy > 1 && cy < 15;
		return on ? 0xFFFFFFFFu : (hsh & 3) == 0 ? 0x80FFFFFFu : 0x00FFFFFFu;
	}
	case TX_NOISE: {
		/* random texels, alpha runs of 0 and 255 included */
		uint32_t a = hsh >> 24;
		if ((hsh & 0x30) == 0) a = 0;
		else if ((hsh & 0x30) == 0x10) a = 255;
		return a << 24 | (hsh & 0xFFFFFFu);
	}
	default:
		return 0xFF000000u | (hsh & 0xFFFFFFu);
	}
}

/* writes a texture, returns its base */
static uint32_t add_texture(struct builder *b, int kind, uint32_t seed, uint32_t w, uint32_t h, uint32_t stride, uint32_t align_off)
{
	uint32_t base = b->tex_next + align_off;
	for (uint32_t y = 0; y < h; y++)
		for (uint32_t x = 0; x < w; x++)
			b->wr(b->ctx, base + y * stride + x * 4, texel_of(kind, seed, x, y, w, h));
	b->tex_next = (base + h * stride + 255) & ~255u;
	return base;
}

static void add_quad(struct builder *b, const struct mst_rquad *q)
{
	uint8_t p[MST_RQ_SIZE];
	mst_rquad_pack(q, p);
	for (uint32_t i = 0; i < MST_RQ_SIZE; i += 4)
		b->wr(b->ctx, MST_SC_LIST + b->n * MST_RQ_SIZE + i, get32(p + i));
	b->n++;
}

/* a texture of tw x th drawn onto [x, x + dw) x [y, y + dh), pixel centres
 * aligned (mst_scale_centered for bilinear) */
static void image(struct builder *b, uint32_t base, uint32_t tw, uint32_t th, uint32_t stride,
	uint32_t x, uint32_t y, uint32_t dw, uint32_t dh, int linear, uint32_t color, int xrgb)
{
	struct mst_rquad q;
	memset(&q, 0, sizeof q);
	q.op = MST_RQ_OP_QUAD;
	q.tex = 1;
	q.linear = linear;
	q.xrgb = xrgb;
	q.blend = MST_RB_OVER;
	q.px0 = x; q.py0 = y; q.px1 = x + dw; q.py1 = y + dh;
	q.base = base; q.stride = stride; q.w = tw; q.h = th;
	q.du = (uint32_t)(((uint64_t)tw << 16) / dw);
	q.dv = (uint32_t)(((uint64_t)th << 16) / dh);
	q.u0 = q.du / 2 - (linear ? 0x8000u : 0);
	q.v0 = q.dv / 2 - (linear ? 0x8000u : 0);
	q.color = color;
	add_quad(b, &q);
}

static void solid(struct builder *b, uint32_t x, uint32_t y, uint32_t w, uint32_t h, uint32_t color, int keep)
{
	struct mst_rquad q;
	memset(&q, 0, sizeof q);
	q.op = MST_RQ_OP_QUAD;
	q.blend = MST_RB_OVER;
	q.keep = keep;
	q.px0 = x; q.py0 = y; q.px1 = x + w; q.py1 = y + h;
	q.color = color;
	add_quad(b, &q);
}

static void scene_batocera(struct builder *b, int level)
{
	uint32_t pa = add_texture(b, TX_PICTURE, 1, 1280, 720, 1280 * 4, 0);
	uint32_t pb = add_texture(b, TX_PICTURE, 2, 1280, 720, 1280 * 4, 0);
	uint32_t ow = level ? 960 : 1920, oh = level ? 540 : 1080;
	uint32_t ov = add_texture(b, TX_OVERLAY, 3, ow, oh, ow * 4, 0);
	uint32_t logo[5], atlas;
	static const uint32_t lx[5] = { 0, 120, 300, 600, 780 }, lw[5] = { 180, 270, 360, 270, 180 };
	for (int i = 0; i < 5; i++)
		logo[i] = add_texture(b, TX_LOGO, 10 + i, 600, 200, 600 * 4, 0);
	atlas = add_texture(b, TX_ATLAS, 4, 384, 64, 384 * 4, 0);
	/* the two pictures cross-fading, the overlay */
	image(b, pa, 1280, 720, 1280 * 4, 0, 0, 960, 540, 1, 0xFFFFFFFFu, 1);
	image(b, pb, 1280, 720, 1280 * 4, 0, 0, 960, 540, 1, 0xFFFFFF80u, 1);
	image(b, ov, ow, oh, ow * 4, 0, 0, 960, 540, 1, 0xFFFFFFFFu, 0);
	/* a panel, the bars */
	solid(b, 520, 40, 400, 300, 0x101010A0u, 0);
	solid(b, 0, 0, 960, 48, 0x00000080u, 0);
	solid(b, 0, 470, 960, 40, 0xFFFFFF40u, 0);
	/* the carousel's logos (the centred one the largest) */
	for (int i = 0; i < 5; i++) {
		uint32_t h = lw[i] / 3;
		image(b, logo[i], 600, 200, 600 * 4, lx[i], 340 - h / 2, lw[i], h, 1, i == 2 ? 0xFFFFFFFFu : 0xFFFFFFA0u, 0);
	}
	/* text-like quads: 2 lines of glyphs, nearest, tinted */
	for (uint32_t i = 0; b->n < MST_R_QUADS_MAX && i < 100; i++) {
		struct mst_rquad q;
		uint32_t g = i % 128;
		memset(&q, 0, sizeof q);
		q.op = MST_RQ_OP_QUAD; q.tex = 1; q.blend = MST_RB_OVER;
		q.px0 = 20 + (i % 50) * 13; q.py0 = 60 + (i / 50) * 20; q.px1 = q.px0 + 12; q.py1 = q.py0 + 16;
		q.base = atlas + (g / 32) * 16 * 384 * 4 + (g % 32) * 12 * 4;   /* 32 cells across, 4 down */
		q.stride = 384 * 4; q.w = 12; q.h = 16;
		q.du = 0x10000; q.dv = 0x10000; q.u0 = 0x8000; q.v0 = 0x8000;
		q.color = i < 50 ? 0xFFFFFFFFu : 0xC0C0C0FFu;
		add_quad(b, &q);
	}
}

static void scene_layers(struct builder *b, uint32_t tw, uint32_t th, int linear, int frac)
{
	uint32_t t = add_texture(b, TX_PICTURE, 5, tw, th, tw * 4, 0);
	for (int i = 0; i < 4; i++) {
		struct mst_rquad q;
		memset(&q, 0, sizeof q);
		q.op = MST_RQ_OP_QUAD; q.tex = 1; q.linear = linear; q.blend = MST_RB_OVER;
		q.px0 = 0; q.py0 = 0; q.px1 = 960; q.py1 = 540;
		q.base = t; q.stride = tw * 4; q.w = tw; q.h = th;
		q.du = (uint32_t)(((uint64_t)tw << 16) / 960);
		q.dv = (uint32_t)(((uint64_t)th << 16) / 540);
		q.u0 = q.du / 2 - (linear ? 0x8000u : 0) + (frac ? 0x4000u * (uint32_t)(i + 1) / 2 : 0);
		q.v0 = q.dv / 2 - (linear ? 0x8000u : 0) + (frac ? 0x3000u * (uint32_t)(i + 1) / 2 : 0);
		q.color = 0xFFFFFFC8u;
		add_quad(b, &q);
	}
}

static void scene_random(struct builder *b, struct mst_rctl *c)
{
	uint32_t ntex = 6, tb[6], tw[6], th[6], ts[6];
	uint32_t n;
	/* the area: the whole page, or a part of it */
	if (brnd(b) % 3 == 0) {
		c->area_w = brange(b, 1, 480) * 2;
		c->area_h = brange(b, 1, 540);
		c->area_x = brange(b, 0, (960 - c->area_w) / 2) * 2;
		c->area_y = brange(b, 0, 540 - c->area_h);
	}
	c->clear = brnd(b);
	for (uint32_t i = 0; i < ntex; i++) {
		switch (i) {
		case 0: tw[i] = brange(b, 1, 4); th[i] = brange(b, 1, 4); break;       /* tiny */
		case 1: tw[i] = 2047; th[i] = brange(b, 2, 6); break;                  /* the widest */
		default: tw[i] = brange(b, 1, 400); th[i] = brange(b, 1, 300); break;
		}
		ts[i] = tw[i] * 4 + brange(b, 0, 3) * 4;   /* odd strides (multiples of 4) */
		tb[i] = add_texture(b, i == 5 ? TX_LOGO : TX_NOISE, brnd(b), tw[i], th[i], ts[i], brange(b, 0, 7) * 4);
	}
	n = brange(b, 20, MST_R_QUADS_MAX);
	for (uint32_t k = 0; k < n; k++) {
		struct mst_rquad q;
		uint32_t t = brnd(b) % ntex, kind = brnd(b) % 16, w, h;
		memset(&q, 0, sizeof q);
		q.op = MST_RQ_OP_QUAD;
		q.tex = kind != 0;
		q.linear = brnd(b) & 1;
		q.blend = brnd(b) % 5 == 0 ? MST_RB_COPY : MST_RB_OVER;
		q.keep = brnd(b) & 1;
		q.xrgb = brnd(b) % 4 == 0;
		switch (brnd(b) % 6) {
		case 0: w = 1; h = brange(b, 1, 40); break;
		case 1: w = brange(b, 1, 40); h = 1; break;
		case 2: w = brange(b, 1, 16); h = brange(b, 1, 16); break;
		default: w = brange(b, 1, c->area_w); h = brange(b, 1, c->area_h); break;
		}
		if (w > c->area_w) w = c->area_w;
		if (h > c->area_h) h = c->area_h;
		q.px0 = c->area_x + brange(b, 0, c->area_w - w);
		q.py0 = c->area_y + brange(b, 0, c->area_h - h);
		q.px1 = q.px0 + w; q.py1 = q.py0 + h;
		q.base = tb[t]; q.stride = ts[t]; q.w = tw[t]; q.h = th[t];
		/* scales from 1:8 up to 8:1, positions off the texture too */
		q.du = (uint32_t)((int32_t)brange(b, 0x2000, 0x80000) * (brnd(b) % 8 == 0 ? -1 : 1));
		q.dv = (uint32_t)((int32_t)brange(b, 0x2000, 0x80000) * (brnd(b) % 8 == 0 ? -1 : 1));
		q.u0 = (uint32_t)((int32_t)brange(b, 0, (tw[t] + 4) << 16) - (2 << 16));
		q.v0 = (uint32_t)((int32_t)brange(b, 0, (th[t] + 4) << 16) - (2 << 16));
		q.color = brnd(b);
		if (brnd(b) % 3 == 0) q.color |= 0xFFu;
		if (brnd(b) % 5 == 0) q.color = 0xFFFFFFFFu;
		/* a few the core refuses or skips */
		switch (brnd(b) % 40) {
		case 0: q.op = MST_RQ_OP_NOP; break;
		case 1: q.px1 = c->area_x + c->area_w + 2; break;
		case 2: if (q.tex) q.base |= 2; break;
		case 3: if (q.tex) q.w = 0; break;
		case 4: q.blend = 2; break;
		case 5: q.py1 = q.py0; break;
		default: break;
		}
		add_quad(b, &q);
	}
}

/* P3: a triangle of page-space vertices p (pixels) and texel coordinates t
 * (in texels of a w x h texture) as an AFFINE quad, its row table written
 * after the textures: each row's pixels whose centres lie inside (edges
 * at or above 0, `strict`: the shared edge's pixels left to the other
 * triangle), the start at the first, the steps of the exact affine map,
 * rounded to 32.32 as the software's Affine does */
static void affine_tri(struct builder *b, const double p[3][2], const double t[3][2], uint32_t base,
	uint32_t w, uint32_t h, uint32_t stride, int linear, uint32_t color, unsigned blend, int keep, int xrgb,
	int strict)
{
	struct mst_rquad q;
	double area = (p[1][0] - p[0][0]) * (p[2][1] - p[0][1]) - (p[1][1] - p[0][1]) * (p[2][0] - p[0][0]);
	double minx = p[0][0], maxx = p[0][0], miny = p[0][1], maxy = p[0][1], k[2], gx[2], gy[2];
	uint32_t table, rows;
	int32_t x0, x1, y0, y1;
	if (area == 0)
		return;
	for (int i = 1; i < 3; i++) {
		if (p[i][0] < minx) minx = p[i][0];
		if (p[i][0] > maxx) maxx = p[i][0];
		if (p[i][1] < miny) miny = p[i][1];
		if (p[i][1] > maxy) maxy = p[i][1];
	}
	x0 = (int32_t)minx; x1 = (int32_t)maxx + 1; y0 = (int32_t)miny; y1 = (int32_t)maxy + 1;
	if (x0 < 0) x0 = 0;
	if (y0 < 0) y0 = 0;
	if (x1 > 960) x1 = 960;
	if (y1 > 540) y1 = 540;
	if (x0 >= x1 || y0 >= y1)
		return;
	/* the barycentric weights' planes, then the texel coordinates' */
	for (int a = 0; a < 2; a++) {
		double L[3][3];   /* weight i = L[i][0] + L[i][1] x + L[i][2] y */
		for (int i = 0; i < 3; i++) {
			const double *P = p[(i + 1) % 3], *Q = p[(i + 2) % 3];
			L[i][1] = (P[1] - Q[1]) / area;
			L[i][2] = (Q[0] - P[0]) / area;
			L[i][0] = (P[0] * Q[1] - Q[0] * P[1]) / area;
		}
		k[a] = gx[a] = gy[a] = 0;
		for (int i = 0; i < 3; i++) {
			k[a] += t[i][a] * L[i][0];
			gx[a] += t[i][a] * L[i][1];
			gy[a] += t[i][a] * L[i][2];
		}
	}
	rows = (uint32_t)(y1 - y0);
	table = (b->tex_next + 7) & ~7u;
	b->tex_next = (table + rows * MST_RT_SIZE + 255) & ~255u;
	for (int32_t y = y0; y < y1; y++) {
		double yc = y + 0.5;
		int32_t f = -1, l = -1;
		for (int32_t x = x0; x < x1; x++) {
			double xc = x + 0.5, e[3];
			int in = 1;
			for (int i = 0; i < 3; i++) {
				const double *P = p[(i + 1) % 3], *Q = p[(i + 2) % 3];
				e[i] = ((Q[0] - P[0]) * (yc - P[1]) - (Q[1] - P[1]) * (xc - P[0])) * (area > 0 ? 1 : -1);
				if (e[i] < 0 || (strict && i == 0 && e[i] == 0))
					in = 0;
			}
			if (in) {
				if (f < 0) f = x;
				l = x + 1;
			}
		}
		{
			uint32_t e = table + (uint32_t)(y - y0) * MST_RT_SIZE;
			int64_t u = 0, v = 0;
			if (f >= 0) {
				u = (int64_t)llround((k[0] + gx[0] * (f + 0.5) + gy[0] * yc) * 4294967296.0);
				v = (int64_t)llround((k[1] + gx[1] * (f + 0.5) + gy[1] * yc) * 4294967296.0);
			}
			b->wr(b->ctx, e, f >= 0 ? (uint32_t)f | (uint32_t)l << 16 : 0);
			b->wr(b->ctx, e + 4, 0);
			b->wr(b->ctx, e + 8, (uint32_t)u);
			b->wr(b->ctx, e + 12, (uint32_t)((uint64_t)u >> 32));
			b->wr(b->ctx, e + 16, (uint32_t)v);
			b->wr(b->ctx, e + 20, (uint32_t)((uint64_t)v >> 32));
			b->wr(b->ctx, e + 24, 0);
			b->wr(b->ctx, e + 28, 0);
		}
	}
	memset(&q, 0, sizeof q);
	q.op = MST_RQ_OP_AFFINE; q.tex = 1; q.linear = linear; q.xrgb = xrgb; q.blend = blend; q.keep = keep;
	q.px0 = (uint32_t)x0; q.py0 = (uint32_t)y0; q.px1 = (uint32_t)x1; q.py1 = (uint32_t)y1;
	q.base = base; q.stride = stride; q.w = w; q.h = h;
	q.table = table;
	{
		int64_t su = (int64_t)llround(gx[0] * 4294967296.0), sv = (int64_t)llround(gx[1] * 4294967296.0);
		q.u0 = (uint32_t)su; q.du = (uint32_t)((uint64_t)su >> 32);
		q.v0 = (uint32_t)sv; q.dv = (uint32_t)((uint64_t)sv >> 32);
	}
	q.color = color;
	add_quad(b, &q);
}

/* a texture of tw x th turned by `deg` degrees about (cx, cy), drawn dw x
 * dh: two AFFINE triangles sharing a diagonal (the second leaves it to
 * the first) */
static void turned(struct builder *b, uint32_t base, uint32_t tw, uint32_t th, uint32_t stride, double cx,
	double cy, double dw, double dh, double deg, int linear, uint32_t color, unsigned blend, int keep, int xrgb,
	double t0x, double t0y, double t1x, double t1y)
{
	double r = deg * 3.14159265358979323846 / 180.0, cs = cos(r), sn = sin(r), p[4][2], t[4][2];
	double cxs[4] = { -dw / 2, dw / 2, -dw / 2, dw / 2 }, cys[4] = { -dh / 2, -dh / 2, dh / 2, dh / 2 };
	for (int i = 0; i < 4; i++) {
		p[i][0] = cx + cxs[i] * cs - cys[i] * sn;
		p[i][1] = cy + cxs[i] * sn + cys[i] * cs;
		t[i][0] = (i & 1) ? t1x * tw : t0x * tw;
		t[i][1] = (i & 2) ? t1y * th : t0y * th;
	}
	{
		double pa[3][2] = { { p[0][0], p[0][1] }, { p[1][0], p[1][1] }, { p[2][0], p[2][1] } };
		double ta[3][2] = { { t[0][0], t[0][1] }, { t[1][0], t[1][1] }, { t[2][0], t[2][1] } };
		double pb[3][2] = { { p[3][0], p[3][1] }, { p[1][0], p[1][1] }, { p[2][0], p[2][1] } };
		double tb[3][2] = { { t[3][0], t[3][1] }, { t[1][0], t[1][1] }, { t[2][0], t[2][1] } };
		affine_tri(b, pa, ta, base, tw, th, stride, linear, color, blend, keep, xrgb, 0);
		/* (the edge opposite vertex 0, 1 - 2, is the diagonal) */
		affine_tri(b, pb, tb, base, tw, th, stride, linear, color, blend, keep, xrgb, 1);
	}
}

/* Hypermax-like: a picture, then a wheel of 14 logos turned from -65 to 65
 * degrees, translucent away from the centre, the centre one larger */
static void scene_turned(struct builder *b)
{
	uint32_t pic = add_texture(b, TX_PICTURE, 3, 640, 360, 640 * 4, 0);
	uint32_t logo[3];
	image(b, pic, 640, 360, 640 * 4, 0, 0, 960, 540, 1, 0xFFFFFFFFu, 1);
	for (int i = 0; i < 3; i++)
		logo[i] = add_texture(b, i == 2 ? TX_NOISE : TX_LOGO, 11 + i, 320, 80, 320 * 4, 0);
	for (int i = 0; i < 14; i++) {
		double a = -65.0 + 10.0 * i, r = a * 3.14159265358979323846 / 180.0;
		double cx = 700 + 420 * cos(r) - 420, cy = 270 + 420 * sin(r);
		int centre = i == 7;
		turned(b, logo[i % 3], 320, 80, 320 * 4, cx, cy, centre ? 230 : 160, centre ? 58 : 40, a, i % 4 != 3,
		       centre ? 0xFFFFFFFFu : 0xFFFFFF80u | (uint32_t)(i * 9), MST_RB_OVER, i % 5 == 0, 0, 0, 0, 1, 1);
	}
	/* a turned panel past the texture's edges (clamped taps), nearest */
	turned(b, pic, 640, 360, 640 * 4, 200, 400, 300, 120, 17.5, 0, 0xE0F0FFFFu, MST_RB_OVER, 1, 1, -0.1, -0.2, 1.3, 1.1);
}

/* Hypermax's large turned pictures (its frames' heaviest triangles): a
 * 640 x 480 card drawn 494 x 368 turned by -4 degrees, a 512 x 858 panel
 * drawn 255 x 530 turned by 8, a 540 x 123 logo drawn 272 x 45 turned by
 * -9, over a picture: rows of 250 to 500 pixels that walk across more
 * tiles than the cache's width */
static void scene_turned_big(struct builder *b)
{
	uint32_t pic = add_texture(b, TX_PICTURE, 3, 640, 360, 640 * 4, 0);
	uint32_t card = add_texture(b, TX_PICTURE, 31, 640, 480, 640 * 4, 0);
	uint32_t panel = add_texture(b, TX_NOISE, 32, 512, 858, 512 * 4, 0);
	uint32_t logo = add_texture(b, TX_LOGO, 33, 540, 123, 540 * 4, 0);
	image(b, pic, 640, 360, 640 * 4, 0, 0, 960, 540, 1, 0xFFFFFFFFu, 1);
	turned(b, panel, 512, 858, 512 * 4, 120, 278, 255, 530, 8.0, 1, 0xFFFFFFFFu, MST_RB_OVER, 0, 0, 0, 0, 1, 1);
	turned(b, card, 640, 480, 640 * 4, 432, 262, 494, 368, -4.0, 1, 0xFFFFFFFFu, MST_RB_OVER, 0, 0, 0, 0, 1, 1);
	turned(b, logo, 540, 123, 540 * 4, 374, 28, 272, 45, -9.0, 1, 0xFFFFFFFFu, MST_RB_OVER, 0, 0, 0, 0, 1, 1);
}

/* random turned triangles: angles, scales from 1:8 to 8:1, linear and
 * nearest, every blend and flag, coordinates off the texture, tiny and
 * huge, odd tables (empty rows, spans outside the box) */
static void scene_turned_random(struct builder *b)
{
	uint32_t tex[4];
	tex[0] = add_texture(b, TX_PICTURE, 21, 300, 200, 300 * 4, 0);
	tex[1] = add_texture(b, TX_NOISE, 22, 61, 33, 64 * 4, 4);
	tex[2] = add_texture(b, TX_LOGO, 23, 2600, 9, 2600 * 4, 0);
	tex[3] = add_texture(b, TX_NOISE, 24, 1, 1, 8, 0);
	uint32_t tw[4] = { 300, 61, 2600, 1 }, th[4] = { 200, 33, 9, 1 }, ts[4] = { 300 * 4, 64 * 4, 2600 * 4, 8 };
	for (int i = 0; i < 40; i++) {
		int k = (int)brange(b, 0, 3);
		double p[3][2], t[3][2];
		for (int j = 0; j < 3; j++) {
			p[j][0] = (double)brange(b, 0, 1100) - 70 + brange(b, 0, 255) / 256.0;
			p[j][1] = (double)brange(b, 0, 640) - 50 + brange(b, 0, 255) / 256.0;
			t[j][0] = ((double)brange(b, 0, 4000) - 1000) / 2000.0 * tw[k];
			t[j][1] = ((double)brange(b, 0, 4000) - 1000) / 2000.0 * th[k];
		}
		if (i % 4 == 0) {
			/* small ones */
			for (int j = 1; j < 3; j++) {
				p[j][0] = p[0][0] + (double)brange(b, 0, 12) - 6;
				p[j][1] = p[0][1] + (double)brange(b, 0, 12) - 6;
			}
		}
		affine_tri(b, p, t, tex[k], tw[k], th[k], ts[k], (int)(brnd(b) & 1), brnd(b) | 0x40u,
		           (unsigned)(brnd(b) % 3 == 0), (int)(brnd(b) & 1), (int)((brnd(b) & 7) == 0), 0);
	}
	/* odd tables: rows empty, reversed, past the box on either side, then
	 * whole rows of the box, at a step of 3.7 texels a pixel down-left */
	{
		struct mst_rquad q;
		uint32_t table = (b->tex_next + 7) & ~7u;
		b->tex_next = (table + 8 * MST_RT_SIZE + 255) & ~255u;
		for (uint32_t r = 0; r < 8; r++) {
			uint32_t e = table + r * MST_RT_SIZE, xs;
			int64_t u = (int64_t)(r * 37) << 30, v = ((int64_t)200 << 32) - ((int64_t)r << 31);
			switch (r) {
			case 0: xs = 300 | 300u << 16; break;   /* empty */
			case 1: xs = 340 | 310u << 16; break;   /* reversed */
			case 2: xs = 290 | 320u << 16; break;   /* starts left of the box */
			case 3: xs = 320 | 401u << 16; break;   /* ends right of it */
			default: xs = 300 | 400u << 16; break;
			}
			b->wr(b->ctx, e, xs);
			b->wr(b->ctx, e + 4, 0);
			b->wr(b->ctx, e + 8, (uint32_t)u);
			b->wr(b->ctx, e + 12, (uint32_t)((uint64_t)u >> 32));
			b->wr(b->ctx, e + 16, (uint32_t)v);
			b->wr(b->ctx, e + 20, (uint32_t)((uint64_t)v >> 32));
			b->wr(b->ctx, e + 24, 0);
			b->wr(b->ctx, e + 28, 0);
		}
		memset(&q, 0, sizeof q);
		q.op = MST_RQ_OP_AFFINE; q.tex = 1; q.linear = 1; q.blend = MST_RB_OVER;
		q.px0 = 300; q.py0 = 20; q.px1 = 400; q.py1 = 28;
		q.base = tex[0]; q.stride = ts[0]; q.w = tw[0]; q.h = th[0]; q.table = table;
		{
			int64_t su = (int64_t)(3.7 * 4294967296.0), sv = -(int64_t)(1.3 * 4294967296.0);
			q.u0 = (uint32_t)su; q.du = (uint32_t)((uint64_t)su >> 32);
			q.v0 = (uint32_t)sv; q.dv = (uint32_t)((uint64_t)sv >> 32);
		}
		q.color = 0xFFFFFFFFu;
		add_quad(b, &q);
	}
}

void mst_rscene_build(int scene, uint32_t seed, mst_wr32 wr, void *ctx, struct mst_rctl *c)
{
	struct builder b = { wr, ctx, MST_SC_TEX, 0, seed * 2654435761u + 0x1234567u };
	memset(c, 0, sizeof *c);
	c->list = MST_SC_LIST;
	c->target = MST_SC_PAGE;
	c->stride = 960 * 4;
	c->area_w = 960;
	c->area_h = 540;
	c->clear = 0xFF000000u;
	switch (scene) {
	case MST_SC_BATOCERA: scene_batocera(&b, 0); break;
	case MST_SC_BATOCERA_LV: scene_batocera(&b, 1); break;
	case MST_SC_BILIN_1X: scene_layers(&b, 960, 540, 1, 1); break;
	case MST_SC_BILIN_DOWN: scene_layers(&b, 1920, 1080, 1, 1); break;
	case MST_SC_BILIN_UP: scene_layers(&b, 480, 270, 1, 1); break;
	case MST_SC_NEAREST_1X: scene_layers(&b, 960, 540, 0, 0); break;
	case MST_SC_SOLID:
		for (int i = 0; i < 8; i++)
			solid(&b, 0, 0, 960, 540, 0x20408000u | (uint32_t)(i * 30 + 10), i & 1);
		break;
	case MST_SC_EMPTY_TAIL:
		for (int i = 0; i < 8; i++)
			solid(&b, 0, 0, 960, 100, 0x20408000u | (uint32_t)(i * 30 + 10), i & 1);
		break;
	case MST_SC_GLYPHS: {
		uint32_t atlas = add_texture(&b, TX_ATLAS, 4, 384, 64, 384 * 4, 0);
		for (uint32_t i = 0; i < MST_R_QUADS_MAX; i++) {
			struct mst_rquad q;
			uint32_t g = i % 128;
			memset(&q, 0, sizeof q);
			q.op = MST_RQ_OP_QUAD; q.tex = 1; q.blend = MST_RB_OVER;
			q.px0 = 10 + (i % 64) * 14; q.py0 = 100 + (i / 64) * 24; q.px1 = q.px0 + 12; q.py1 = q.py0 + 16;
			q.base = atlas + (g / 32) * 16 * 384 * 4 + (g % 32) * 12 * 4;   /* 32 cells across, 4 down */
			q.stride = 384 * 4; q.w = 12; q.h = 16;
			q.du = 0x10000; q.dv = 0x10000; q.u0 = 0x8000; q.v0 = 0x8000;
			q.color = 0xE0E0FFFFu;
			add_quad(&b, &q);
		}
		break;
	}
	case MST_SC_TURNED: scene_turned(&b); break;
	case MST_SC_TURNED_RANDOM: scene_turned_random(&b); break;
	case MST_SC_TURNED_BIG: scene_turned_big(&b); break;
	default: scene_random(&b, c); break;
	}
	c->count = b.n;
}
