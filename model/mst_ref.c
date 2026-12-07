/* SPDX-License-Identifier: GPL-2.0-or-later
 *
 * MiSTerStation menu core: bit-exact reference model of the compositor.
 * See mst_ref.h and docs/compositor-abi.md.
 *
 * Copyright (C) 2026 MiSTerStation contributors
 */
#include <string.h>
#include "mst_ref.h"

/* ---- pixel formulas ---------------------------------------------------- */

uint8_t mst_blend(uint8_t src, uint8_t dst, uint8_t a, uint8_t op, int premul)
{
	uint32_t op9 = op + (op >> 7);
	uint32_t ae = (a * op9 + 128) >> 8;
	uint32_t a9 = ae + (ae >> 7);
	uint32_t ws = premul ? op9 : a9;
	uint32_t wd = 256 - a9;
	uint32_t t = src * ws + dst * wd + 128;
	return t >= 65536 ? 255 : (uint8_t)(t >> 8);
}

uint8_t mst_bilinear(uint8_t a, uint8_t b, uint8_t c, uint8_t d, uint8_t fx, uint8_t fy)
{
	int32_t ht = a * 256 + (b - a) * fx;
	int32_t hb = c * 256 + (d - c) * fx;
	int32_t v = ht * 256 + (hb - ht) * fy + 32768;
	return (uint8_t)(v >> 16);
}

/* arithmetic shift right, rounding towards minus infinity */
static int32_t asr(int32_t v, int n)
{
	return v >= 0 ? v >> n : -((-v + (1 << n) - 1) >> n);
}

static uint8_t clamp8(int32_t v)
{
	return v < 0 ? 0 : v > 255 ? 255 : (uint8_t)v;
}

void mst_yuv_to_rgb(const struct mst_csc *m, uint8_t y, uint8_t u, uint8_t v, uint8_t rgb[3])
{
	int32_t ys = (int32_t)y - m->y_off;
	int32_t us = (int32_t)u - 128;
	int32_t vs = (int32_t)v - 128;
	for (int i = 0; i < 3; i++) {
		int32_t s = m->c[3 * i] * ys + m->c[3 * i + 1] * us + m->c[3 * i + 2] * vs + 4096;
		rgb[i] = clamp8(asr(s, 13));
	}
}

/* Q13: round(coefficient * 8192) */
const struct mst_csc mst_csc_bt601_limited = {
	{ 9539, 0, 13075, 9539, -3209, -6660, 9539, 16525, 0 }, 16
};
const struct mst_csc mst_csc_bt709_limited = {
	{ 9539, 0, 14686, 9539, -1747, -4366, 9539, 17305, 0 }, 16
};
const struct mst_csc mst_csc_bt601_full = {
	{ 8192, 0, 11485, 8192, -2819, -5850, 8192, 14516, 0 }, 0
};

uint32_t mst_nearest_index(int32_t acc, uint32_t n)
{
	uint32_t fl;
	if (acc < 0)
		return 0;
	fl = (uint32_t)acc >> 16;
	return fl >= n ? n - 1 : fl;
}

void mst_bilinear_index(int32_t acc, uint32_t n, uint32_t *i0, uint32_t *i1, uint8_t *f)
{
	uint32_t fl = (uint32_t)acc >> 16;
	*f = (uint8_t)((uint32_t)acc >> 8);
	if (acc < 0) {
		*i0 = *i1 = 0;
	} else if (fl >= n - 1) {
		*i0 = *i1 = n - 1;
	} else {
		*i0 = fl;
		*i1 = fl + 1;
	}
}

void mst_scale_centered(uint32_t src_n, uint32_t dst_n, uint32_t *step, int32_t *offs)
{
	*step = (uint32_t)(((uint64_t)src_n << 16) / dst_n);
	*offs = (int32_t)(*step >> 1) - 32768;
}

void mst_scale_nearest(uint32_t src_n, uint32_t dst_n, uint32_t *step, int32_t *offs)
{
	*step = (uint32_t)(((uint64_t)src_n << 16) / dst_n);
	*offs = (int32_t)(*step >> 1);
}

/* ---- descriptor ------------------------------------------------------ */

static void put32(uint8_t *p, uint32_t v)
{
	p[0] = (uint8_t)v;
	p[1] = (uint8_t)(v >> 8);
	p[2] = (uint8_t)(v >> 16);
	p[3] = (uint8_t)(v >> 24);
}

static uint32_t get32(const uint8_t *p)
{
	return p[0] | (uint32_t)p[1] << 8 | (uint32_t)p[2] << 16 | (uint32_t)p[3] << 24;
}

static void pack_rgb(const struct mst_rgb_layer *l, uint8_t *p)
{
	put32(p + MST_L_CTRL, (l->enable ? MST_CTRL_EN : 0) | (l->follow_lfb ? MST_CTRL_FOLLOW_LFB : 0) |
	      MST_CTRL_FMT(l->fmt) | (l->swap_rb ? MST_CTRL_SWAP_RB : 0) | (l->bilinear ? MST_CTRL_BILINEAR : 0) |
	      MST_CTRL_OPACITY(l->opacity));
	put32(p + MST_L_BASE, l->base);
	put32(p + MST_L_STRIDE, l->stride & 0xFFFF);
	put32(p + MST_L_SRC, (l->src_w & 0xFFFF) | l->src_h << 16);
	put32(p + MST_L_DST_POS, (l->dst_x & 0xFFFF) | l->dst_y << 16);
	put32(p + MST_L_DST_SIZE, (l->dst_w & 0xFFFF) | l->dst_h << 16);
	put32(p + MST_L_STEP_X, l->step_x);
	put32(p + MST_L_STEP_Y, l->step_y);
	put32(p + MST_L_OFFS_X, (uint32_t)l->offs_x);
	put32(p + MST_L_OFFS_Y, (uint32_t)l->offs_y);
}

static void unpack_rgb(const uint8_t *p, struct mst_rgb_layer *l)
{
	uint32_t c = get32(p + MST_L_CTRL);
	l->enable = c & 1;
	l->follow_lfb = (c >> 1) & 1;
	l->fmt = (c >> 4) & 7;
	l->swap_rb = (c >> 8) & 1;
	l->bilinear = (c >> 9) & 1;
	l->opacity = (c >> 16) & 0xFF;
	l->base = get32(p + MST_L_BASE);
	l->stride = get32(p + MST_L_STRIDE) & 0xFFFF;
	l->src_w = get32(p + MST_L_SRC) & 0xFFF;
	l->src_h = (get32(p + MST_L_SRC) >> 16) & 0xFFF;
	l->dst_x = get32(p + MST_L_DST_POS) & 0xFFF;
	l->dst_y = (get32(p + MST_L_DST_POS) >> 16) & 0xFFF;
	l->dst_w = get32(p + MST_L_DST_SIZE) & 0xFFF;
	l->dst_h = (get32(p + MST_L_DST_SIZE) >> 16) & 0xFFF;
	l->step_x = get32(p + MST_L_STEP_X);
	l->step_y = get32(p + MST_L_STEP_Y);
	l->offs_x = (int32_t)get32(p + MST_L_OFFS_X);
	l->offs_y = (int32_t)get32(p + MST_L_OFFS_Y);
}

void mst_desc_pack(const struct mst_desc *d, uint8_t out[MST_DESC_SIZE])
{
	const struct mst_video_layer *v = &d->video;
	uint8_t *p = out + MST_OFF_VIDEO;
	uint8_t *c = out + MST_OFF_CSC;

	memset(out, 0, MST_DESC_SIZE);
	put32(out + MST_OFF_MAGIC, MST_MAGIC);
	put32(out + MST_OFF_VERSION, MST_VERSION);
	put32(out + MST_OFF_SEQ, d->seq);
	put32(out + MST_OFF_FLAGS, d->flags);
	put32(out + MST_OFF_BG_COLOR, d->bg_color & 0xFFFFFF);
	put32(out + MST_OFF_LFB_GUARD, d->lfb_guard);
	put32(out + MST_OFF_SPR_LIST, d->spr_list);
	put32(out + MST_OFF_SPR_CTRL, MST_SPR_CTRL(d->spr_count, d->spr_npal));
	pack_rgb(&d->ui, out + MST_OFF_UI);
	pack_rgb(&d->bg, out + MST_OFF_BG);

	put32(p + MST_V_CTRL, (v->enable ? MST_CTRL_EN : 0) | MST_CTRL_FMT(v->fmt) | MST_CTRL_OPACITY(v->opacity));
	put32(p + MST_V_BASE_Y, v->base_y);
	put32(p + MST_V_BASE_U, v->base_u);
	put32(p + MST_V_BASE_V, v->base_v);
	put32(p + MST_V_STRIDES, (v->stride_y & 0xFFFF) | v->stride_c << 16);
	put32(p + MST_V_SRC, (v->src_w & 0xFFFF) | v->src_h << 16);
	put32(p + MST_V_DST_POS, (v->dst_x & 0xFFFF) | v->dst_y << 16);
	put32(p + MST_V_DST_SIZE, (v->dst_w & 0xFFFF) | v->dst_h << 16);
	put32(p + MST_V_STEP_X, v->step_x);
	put32(p + MST_V_STEP_Y, v->step_y);
	put32(p + MST_V_OFFS_X, (uint32_t)v->offs_x);
	put32(p + MST_V_OFFS_Y, (uint32_t)v->offs_y);
	put32(p + MST_V_CSTEP_X, v->cstep_x);
	put32(p + MST_V_CSTEP_Y, v->cstep_y);
	put32(p + MST_V_COFFS_X, (uint32_t)v->coffs_x);
	put32(p + MST_V_COFFS_Y, (uint32_t)v->coffs_y);

	put32(c + MST_C_R, (uint16_t)v->csc.c[0] | (uint32_t)(uint16_t)v->csc.c[1] << 16);
	put32(c + MST_C_RV_GY, (uint16_t)v->csc.c[2] | (uint32_t)(uint16_t)v->csc.c[3] << 16);
	put32(c + MST_C_G, (uint16_t)v->csc.c[4] | (uint32_t)(uint16_t)v->csc.c[5] << 16);
	put32(c + MST_C_B, (uint16_t)v->csc.c[6] | (uint32_t)(uint16_t)v->csc.c[7] << 16);
	put32(c + MST_C_BV_YOFF, (uint16_t)v->csc.c[8] | (uint32_t)v->csc.y_off << 16);
}

void mst_desc_unpack(const uint8_t in[MST_DESC_SIZE], struct mst_desc *d)
{
	const uint8_t *p = in + MST_OFF_VIDEO;
	const uint8_t *c = in + MST_OFF_CSC;
	struct mst_video_layer *v = &d->video;
	uint32_t w;

	memset(d, 0, sizeof(*d));
	d->seq = get32(in + MST_OFF_SEQ);
	d->flags = get32(in + MST_OFF_FLAGS);
	d->bg_color = get32(in + MST_OFF_BG_COLOR) & 0xFFFFFF;
	d->lfb_guard = get32(in + MST_OFF_LFB_GUARD);
	d->spr_list = get32(in + MST_OFF_SPR_LIST);
	d->spr_count = get32(in + MST_OFF_SPR_CTRL) & 0x7F;
	d->spr_npal = (get32(in + MST_OFF_SPR_CTRL) >> 8) & 7;
	unpack_rgb(in + MST_OFF_UI, &d->ui);
	unpack_rgb(in + MST_OFF_BG, &d->bg);

	w = get32(p + MST_V_CTRL);
	v->enable = w & 1;
	v->fmt = (w >> 4) & 7;
	v->opacity = (w >> 16) & 0xFF;
	v->base_y = get32(p + MST_V_BASE_Y);
	v->base_u = get32(p + MST_V_BASE_U);
	v->base_v = get32(p + MST_V_BASE_V);
	v->stride_y = get32(p + MST_V_STRIDES) & 0xFFFF;
	v->stride_c = get32(p + MST_V_STRIDES) >> 16;
	v->src_w = get32(p + MST_V_SRC) & 0xFFF;
	v->src_h = (get32(p + MST_V_SRC) >> 16) & 0xFFF;
	v->dst_x = get32(p + MST_V_DST_POS) & 0xFFF;
	v->dst_y = (get32(p + MST_V_DST_POS) >> 16) & 0xFFF;
	v->dst_w = get32(p + MST_V_DST_SIZE) & 0xFFF;
	v->dst_h = (get32(p + MST_V_DST_SIZE) >> 16) & 0xFFF;
	v->step_x = get32(p + MST_V_STEP_X);
	v->step_y = get32(p + MST_V_STEP_Y);
	v->offs_x = (int32_t)get32(p + MST_V_OFFS_X);
	v->offs_y = (int32_t)get32(p + MST_V_OFFS_Y);
	v->cstep_x = get32(p + MST_V_CSTEP_X);
	v->cstep_y = get32(p + MST_V_CSTEP_Y);
	v->coffs_x = (int32_t)get32(p + MST_V_COFFS_X);
	v->coffs_y = (int32_t)get32(p + MST_V_COFFS_Y);

	v->csc.c[0] = (int16_t)get32(c + MST_C_R);
	v->csc.c[1] = (int16_t)(get32(c + MST_C_R) >> 16);
	v->csc.c[2] = (int16_t)get32(c + MST_C_RV_GY);
	v->csc.c[3] = (int16_t)(get32(c + MST_C_RV_GY) >> 16);
	v->csc.c[4] = (int16_t)get32(c + MST_C_G);
	v->csc.c[5] = (int16_t)(get32(c + MST_C_G) >> 16);
	v->csc.c[6] = (int16_t)get32(c + MST_C_B);
	v->csc.c[7] = (int16_t)(get32(c + MST_C_B) >> 16);
	v->csc.c[8] = (int16_t)get32(c + MST_C_BV_YOFF);
	v->csc.y_off = (uint8_t)(get32(c + MST_C_BV_YOFF) >> 16);
}

void mst_layer2_pack(const struct mst_desc *d, uint8_t out[MST_L2_SIZE])
{
	memset(out, 0, MST_L2_SIZE);
	pack_rgb(&d->layer2, out);
}

void mst_layer2_unpack(const uint8_t in[MST_L2_SIZE], struct mst_desc *d)
{
	unpack_rgb(in, &d->layer2);
}

uint32_t mst_sprite_bpp(unsigned fmt)
{
	return fmt <= 2 ? 4 : fmt <= 5 ? 2 : 1;
}

void mst_sprite_pack(const struct mst_sprite *sp, uint8_t out[MST_SPR_SIZE])
{
	struct mst_rgb_layer l;
	memset(&l, 0, sizeof(l));
	memset(out, 0, MST_SPR_SIZE);
	l.enable = sp->enable; l.swap_rb = sp->swap_rb; l.bilinear = sp->bilinear;
	l.fmt = sp->fmt; l.opacity = sp->opacity;
	l.base = sp->base; l.stride = sp->stride;
	l.src_w = sp->src_w; l.src_h = sp->src_h; l.dst_x = sp->dst_x; l.dst_y = sp->dst_y;
	l.dst_w = sp->dst_w; l.dst_h = sp->dst_h;
	l.step_x = sp->step_x; l.step_y = sp->step_y; l.offs_x = sp->offs_x; l.offs_y = sp->offs_y;
	pack_rgb(&l, out);
	put32(out + MST_L_CTRL, get32(out + MST_L_CTRL) | MST_CTRL_PAL(sp->pal));
}

void mst_sprite_unpack(const uint8_t in[MST_SPR_SIZE], struct mst_sprite *sp)
{
	struct mst_rgb_layer l;
	unpack_rgb(in, &l);
	memset(sp, 0, sizeof(*sp));
	sp->enable = l.enable; sp->swap_rb = l.swap_rb; sp->bilinear = l.bilinear;
	sp->fmt = l.fmt; sp->opacity = l.opacity; sp->pal = (get32(in + MST_L_CTRL) >> 10) & 3;
	sp->base = l.base; sp->stride = l.stride;
	sp->src_w = l.src_w; sp->src_h = l.src_h; sp->dst_x = l.dst_x; sp->dst_y = l.dst_y;
	sp->dst_w = l.dst_w; sp->dst_h = l.dst_h;
	sp->step_x = l.step_x; sp->step_y = l.step_y; sp->offs_x = l.offs_x; sp->offs_y = l.offs_y;
}

/* ---- whole frame --------------------------------------------------------- */

static int lfb_fmt32(unsigned fmt) { return (fmt & 7) == 6; }
static int lfb_fmt16(unsigned fmt) { return (fmt & 7) == 4; }
static int lfb_fmt8(unsigned fmt) { return (fmt & 7) == 3; }

static int lfb_ok(const struct mst_lfb *l)
{
	return l->en && (lfb_fmt32(l->fmt) || lfb_fmt16(l->fmt) || lfb_fmt8(l->fmt)) && (l->width & 0xFFF) &&
	       (l->height & 0xFFF);
}

/* the core's default placement: Main's window, nearest, step = src/dst */
static void lfb_window(const struct mst_lfb *s, struct mst_rgb_layer *l)
{
	l->dst_x = s->hmin & 0xFFF;
	l->dst_y = s->vmin & 0xFFF;
	l->dst_w = (s->hmax - s->hmin + 1) & 0xFFF;
	l->dst_h = (s->vmax - s->vmin + 1) & 0xFFF;
	l->step_x = l->dst_w ? (uint32_t)(((uint64_t)l->src_w << 16) / l->dst_w) & 0x0FFFFFFF : 0x0FFFFFFF;
	l->step_y = l->dst_h ? (uint32_t)(((uint64_t)l->src_h << 16) / l->dst_h) & 0x0FFFFFFF : 0x0FFFFFFF;
	l->offs_x = (int32_t)(l->step_x >> 1);
	l->offs_y = (int32_t)(l->step_y >> 1);
}

static void lfb_follow(const struct mst_lfb *s, struct mst_rgb_layer *l)
{
	l->base = s->base;
	l->stride = s->stride & 0x3FFF;
	l->src_w = s->width & 0xFFF;
	l->src_h = s->height & 0xFFF;
	l->swap_rb = !((s->fmt >> 4) & 1);
	if (lfb_fmt16(s->fmt))
		l->fmt = ((s->fmt >> 3) & 1) ? MST_FMT_ARGB1555 : MST_FMT_RGB565;
	else if (lfb_fmt8(s->fmt))
		l->fmt = MST_FMT_LFB_PAL8;
	else if (l->fmt > 2)
		l->fmt = MST_FMT_XRGB8888;
}

/* a layer read from the table (not Main's framebuffer) lies in the
 * regions: from base to the end of its last line, with a source size */
static int layer_bounded(uint32_t base, uint32_t w, uint32_t h, uint32_t stride, uint32_t bytes)
{
	uint64_t end = (uint64_t)base + (uint64_t)((h - 1) & 0xFFF) * stride + bytes;
	return w && h && base >= MST_LAYER_MIN && end <= MST_LAYER_END;
}

/* the core modelled has the sprite layer (1.6 - 1.7), or not (2.0) */
static int model_sprites = 1;

void mst_ref_set_sprites(int on)
{
	model_sprites = on;
}

void mst_ref_config(const struct mst_frame *f, const struct mst_config *prev, struct mst_config *cfg)
{
	uint8_t raw[MST_DESC_SIZE];
	struct mst_desc d;
	uint32_t magic, version;
	const struct mst_lfb *s = &f->lfb;
	uint32_t base_state = (f->fb_shown ? MST_ST_FB_SHOWN : 0) | (s->en ? MST_ST_LFB_EN : 0);
	int def = 0;

	for (uint32_t i = 0; i < MST_DESC_SIZE; i++)
		raw[i] = f->rd(f->ctx, MST_DESC_ADDR + i);
	magic = get32(raw + MST_OFF_MAGIC);
	version = get32(raw + MST_OFF_VERSION);
	mst_desc_unpack(raw, &d);

	if (magic != MST_MAGIC || (version >> 16) != 1) {
		cfg->state = base_state | MST_ST_BAD_MAGIC;
		def = 1;
	} else if (d.seq & 1) {
		if (prev && prev->desc_mode) {
			*cfg = *prev;
			cfg->state = base_state | MST_ST_TORN | MST_ST_DESC_ACTIVE;
			return;
		}
		cfg->state = base_state | MST_ST_TORN;
		def = 1;
	} else if (!(d.flags & MST_FLAG_ENABLE)) {
		cfg->state = base_state | MST_ST_DISABLED;
		def = 1;
	} else if (!f->fb_shown || !s->en) {
		cfg->state = base_state;
		def = 1;
	} else if (d.lfb_guard && ((d.lfb_guard & 0xFFF) != (s->width & 0xFFF) ||
	                           ((d.lfb_guard >> 16) & 0xFFF) != (s->height & 0xFFF))) {
		cfg->state = base_state | MST_ST_GUARD;
		def = 1;
	}

	if (def) {
		struct mst_rgb_layer *ui = &cfg->layer[0];
		cfg->spr_n = 0;
		cfg->spr_npal = 0;
		cfg->desc_mode = 0;
		cfg->noise = !s->en;
		cfg->bg_color = 0;
		cfg->video_above_ui = 0;
		memset(&cfg->video, 0, sizeof(cfg->video));
		memset(&cfg->layer[1], 0, sizeof(cfg->layer[1]));
		memset(&cfg->layer[2], 0, sizeof(cfg->layer[2]));
		memset(ui, 0, sizeof(*ui));
		ui->enable = lfb_ok(s);
		ui->follow_lfb = 1;
		ui->opacity = 255;
		ui->fmt = MST_FMT_XRGB8888;
		lfb_follow(s, ui);
		lfb_window(s, ui);
		if (!s->en)
			cfg->state |= MST_ST_NOISE;
		return;
	}

	cfg->desc_mode = 1;
	cfg->noise = 0;
	cfg->state = base_state | MST_ST_DESC_ACTIVE;
	cfg->video_above_ui = (d.flags & MST_FLAG_VIDEO_ABOVE_UI) != 0;
	cfg->bg_color = d.bg_color;
	cfg->layer[0] = d.ui;
	cfg->layer[1] = d.bg;
	cfg->layer[0].bilinear = 0;   /* the UI is nearest (bit 9 reserved there) */
	cfg->layer[1].follow_lfb = 0;
	/* 1.7: layer 2, read in the same vertical blank when the flag says so */
	memset(&cfg->layer[2], 0, sizeof(cfg->layer[2]));
	if (d.flags & MST_FLAG_LAYER2) {
		uint8_t l2[MST_L2_SIZE];
		for (uint32_t i = 0; i < MST_L2_SIZE; i++)
			l2[i] = f->rd(f->ctx, MST_L2_ADDR + i);
		mst_layer2_unpack(l2, &d);
		cfg->layer[2] = d.layer2;
		cfg->layer[2].follow_lfb = 0;
	}
	cfg->video = d.video;
	cfg->video.enable = d.video.enable && d.video.fmt == 0;
	if (cfg->layer[0].follow_lfb) {
		struct mst_rgb_layer *ui = &cfg->layer[0];
		lfb_follow(s, ui);
		if (!lfb_ok(s))
			ui->enable = 0;
		if (!ui->dst_w || !ui->dst_h) {
			lfb_window(s, ui);
		}
	}
	for (int i = 0; i < 3; i++) {
		struct mst_rgb_layer *l = &cfg->layer[i];
		if (l->enable && !l->follow_lfb &&
		    !layer_bounded(l->base, l->src_w, l->src_h, l->stride, l->src_w * (l->fmt <= 2 ? 4 : 2))) {
			l->enable = 0;
			cfg->state |= i == 2 ? MST_ST_REJ_LAYER2 : i ? MST_ST_REJ_BG : MST_ST_REJ_UI;
		}
	}
	if (cfg->video.enable) {
		const struct mst_video_layer *v = &cfg->video;
		uint32_t cw = (v->src_w + 1) >> 1, ch = (v->src_h + 1) >> 1;
		if (!layer_bounded(v->base_y, v->src_w, v->src_h, v->stride_y, v->src_w) ||
		    !layer_bounded(v->base_u, cw, ch, v->stride_c, cw) || !layer_bounded(v->base_v, cw, ch, v->stride_c, cw)) {
			cfg->video.enable = 0;
			cfg->state |= MST_ST_REJ_VIDEO;
		}
	}

	/* 1.6: the sprite block, read in the same vertical blank (2.0: no
	 * sprite layer, the block ignored) */
	cfg->spr_n = 0;
	cfg->spr_npal = 0;
	if (d.spr_count && model_sprites) {
		uint32_t n = d.spr_count > MST_SPR_MAX ? MST_SPR_MAX : d.spr_count;
		uint32_t npal = d.spr_npal > MST_SPR_PAL_MAX ? MST_SPR_PAL_MAX : d.spr_npal;
		uint32_t list = d.spr_list & ~7u;
		uint64_t end = (uint64_t)list + MST_SPR_PAL_OFF + npal * MST_SPR_PAL_SIZE;
		if (list < MST_LAYER_MIN || end > MST_LAYER_END) {
			cfg->state |= MST_ST_REJ_SPRLIST;
		} else {
			cfg->spr_n = n;
			cfg->spr_npal = npal;
			cfg->spr_pal = list + MST_SPR_PAL_OFF;
			for (uint32_t i = 0; i < n; i++) {
				uint8_t raw[MST_SPR_SIZE];
				struct mst_sprite *sp = &cfg->spr[i];
				for (uint32_t b = 0; b < MST_SPR_SIZE; b++)
					raw[b] = f->rd(f->ctx, list + i * MST_SPR_SIZE + b);
				mst_sprite_unpack(raw, sp);
				cfg->spr_ok[i] = 0;
				if (!sp->enable)
					continue;
				{
					uint32_t bytes = sp->src_w * mst_sprite_bpp(sp->fmt);
					uint32_t off = (sp->stride & 7) ? 7 : (sp->base & 7);
					int ok = layer_bounded(sp->base, sp->src_w, sp->src_h, sp->stride, bytes) &&
					         bytes + off <= MST_SPR_ROW_MAX && (sp->fmt < MST_FMT_PAL8 || sp->pal < npal);
					cfg->spr_ok[i] = ok;
					if (!ok)
						cfg->state |= MST_ST_REJ_SPRITE;
				}
			}
		}
	}
}

static int inside(uint32_t v, uint32_t v0, uint32_t n)
{
	return v >= v0 && v < v0 + n;
}

/* one pixel of an RGB layer's source, decoded to R, G, B, A */
static void rgb_texel(const struct mst_frame *f, const struct mst_rgb_layer *l, uint32_t line, uint32_t idx,
                      uint8_t px[4])
{
	int b32 = l->fmt <= 2;
	uint32_t addr, p;
	uint8_t r = 0, g = 0, b = 0, a = 0;

	if (l->fmt == MST_FMT_LFB_PAL8) {
		/* the palette entry, as the scaler shows it: opaque, no swap */
		uint32_t e = l->base - 4096 + 4 * f->rd(f->ctx, l->base + line * l->stride + idx);
		px[0] = f->rd(f->ctx, e + 2);
		px[1] = f->rd(f->ctx, e + 1);
		px[2] = f->rd(f->ctx, e);
		px[3] = 255;
		return;
	}
	addr = l->base + line * l->stride + idx * (b32 ? 4 : 2);
	p = f->rd(f->ctx, addr) | (uint32_t)f->rd(f->ctx, addr + 1) << 8;

	if (b32)
		p |= (uint32_t)f->rd(f->ctx, addr + 2) << 16 | (uint32_t)f->rd(f->ctx, addr + 3) << 24;

	switch (l->fmt) {
	case 0: case 1: case 2:
		r = (uint8_t)(p >> 16);
		g = (uint8_t)(p >> 8);
		b = (uint8_t)p;
		a = l->fmt == 0 ? 255 : (uint8_t)(p >> 24);
		break;
	case 3:
		r = (uint8_t)((p >> 11 & 31) << 3 | (p >> 13 & 7));
		g = (uint8_t)((p >> 5 & 63) << 2 | (p >> 9 & 3));
		b = (uint8_t)((p & 31) << 3 | (p >> 2 & 7));
		a = 255;
		break;
	case 4:
		r = (uint8_t)((p >> 10 & 31) << 3 | (p >> 12 & 7));
		g = (uint8_t)((p >> 5 & 31) << 3 | (p >> 7 & 7));
		b = (uint8_t)((p & 31) << 3 | (p >> 2 & 7));
		a = (p >> 15) & 1 ? 255 : 0;
		break;
	default:
		break;
	}
	if (l->swap_rb) {
		uint8_t t = r;
		r = b;
		b = t;
	}
	px[0] = r;
	px[1] = g;
	px[2] = b;
	px[3] = a;
}

/* the layer's pixel at output (x, y): nearest, or (1.5, background)
 * bilinear over the four decoded neighbours, each channel (alpha too) as
 * the video's planes */
static void rgb_pixel(const struct mst_frame *f, const struct mst_rgb_layer *l, uint32_t x, uint32_t y,
                      uint8_t px[4])
{
	uint32_t ay = l->offs_y + (y - l->dst_y) * l->step_y;
	uint32_t ax = l->offs_x + (x - l->dst_x) * l->step_x;

	if (l->bilinear) {
		uint32_t x0, x1, y0, y1;
		uint8_t fx, fy, t[4][4];
		mst_bilinear_index((int32_t)ax, l->src_w, &x0, &x1, &fx);
		mst_bilinear_index((int32_t)ay, l->src_h, &y0, &y1, &fy);
		rgb_texel(f, l, y0, x0, t[0]);
		rgb_texel(f, l, y0, x1, t[1]);
		rgb_texel(f, l, y1, x0, t[2]);
		rgb_texel(f, l, y1, x1, t[3]);
		for (int c = 0; c < 4; c++)
			px[c] = mst_bilinear(t[0][c], t[1][c], t[2][c], t[3][c], fx, fy);
		return;
	}
	rgb_texel(f, l, mst_nearest_index((int32_t)ay, l->src_h), mst_nearest_index((int32_t)ax, l->src_w), px);
}

static uint8_t plane_sample(const struct mst_frame *f, uint32_t base, uint32_t stride, uint32_t w, uint32_t h,
                            int32_t ax, int32_t ay)
{
	uint32_t x0, x1, y0, y1;
	uint8_t fx, fy;
	mst_bilinear_index(ax, w, &x0, &x1, &fx);
	mst_bilinear_index(ay, h, &y0, &y1, &fy);
	return mst_bilinear(f->rd(f->ctx, base + y0 * stride + x0), f->rd(f->ctx, base + y0 * stride + x1),
	                    f->rd(f->ctx, base + y1 * stride + x0), f->rd(f->ctx, base + y1 * stride + x1), fx, fy);
}

static void video_pixel(const struct mst_frame *f, const struct mst_video_layer *v, uint32_t x, uint32_t y,
                        uint8_t rgb[3])
{
	uint32_t n = x - v->dst_x, m = y - v->dst_y;
	uint32_t cw = (v->src_w + 1) >> 1, ch = (v->src_h + 1) >> 1;
	int32_t ax = (int32_t)(v->offs_x + n * v->step_x);
	int32_t ay = (int32_t)(v->offs_y + m * v->step_y);
	int32_t cx = (int32_t)(v->coffs_x + n * v->cstep_x);
	int32_t cy = (int32_t)(v->coffs_y + m * v->cstep_y);
	uint8_t Y = plane_sample(f, v->base_y, v->stride_y, v->src_w, v->src_h, ax, ay);
	uint8_t U = plane_sample(f, v->base_u, v->stride_c, cw, ch, cx, cy);
	uint8_t V = plane_sample(f, v->base_v, v->stride_c, cw, ch, cx, cy);
	mst_yuv_to_rgb(&v->csc, Y, U, V, rgb);
}

/* 1.6: one pixel of a sprite's source, decoded to R, G, B, A: the RGB
 * layers' formats, ARGB4444, or an 8-bit index into one of the block's
 * palettes (0xAARRGGBB entries); SWAP_RB exchanges red and blue in all */
static void sprite_texel(const struct mst_frame *f, const struct mst_config *cfg, const struct mst_sprite *sp,
                         uint32_t line, uint32_t idx, uint8_t px[4])
{
	uint32_t bpp = mst_sprite_bpp(sp->fmt);
	uint32_t addr = sp->base + line * sp->stride + idx * bpp, p = 0;
	uint8_t r = 0, g = 0, b = 0, a = 0;

	for (uint32_t i = 0; i < bpp; i++)
		p |= (uint32_t)f->rd(f->ctx, addr + i) << (8 * i);
	if (sp->fmt >= MST_FMT_PAL8) {
		uint32_t e = cfg->spr_pal + sp->pal * MST_SPR_PAL_SIZE + 4 * p;
		p = f->rd(f->ctx, e) | (uint32_t)f->rd(f->ctx, e + 1) << 8 | (uint32_t)f->rd(f->ctx, e + 2) << 16 |
		    (uint32_t)f->rd(f->ctx, e + 3) << 24;
	}
	switch (sp->fmt) {
	case 0: case 1: case 2: case 6: case 7:
		r = (uint8_t)(p >> 16);
		g = (uint8_t)(p >> 8);
		b = (uint8_t)p;
		a = sp->fmt == 0 ? 255 : (uint8_t)(p >> 24);
		break;
	case 3:
		r = (uint8_t)((p >> 11 & 31) << 3 | (p >> 13 & 7));
		g = (uint8_t)((p >> 5 & 63) << 2 | (p >> 9 & 3));
		b = (uint8_t)((p & 31) << 3 | (p >> 2 & 7));
		a = 255;
		break;
	case 4:
		r = (uint8_t)((p >> 10 & 31) << 3 | (p >> 12 & 7));
		g = (uint8_t)((p >> 5 & 31) << 3 | (p >> 7 & 7));
		b = (uint8_t)((p & 31) << 3 | (p >> 2 & 7));
		a = (p >> 15) & 1 ? 255 : 0;
		break;
	default: /* 5: ARGB4444 */
		a = (uint8_t)((p >> 12 & 15) * 17);
		r = (uint8_t)((p >> 8 & 15) * 17);
		g = (uint8_t)((p >> 4 & 15) * 17);
		b = (uint8_t)((p & 15) * 17);
		break;
	}
	if (sp->swap_rb) {
		uint8_t t = r;
		r = b;
		b = t;
	}
	px[0] = r;
	px[1] = g;
	px[2] = b;
	px[3] = a;
}

/* a sprite's pixel at its n-th pixel of line y: the background's
 * positions, nearest or bilinear */
static void sprite_pixel(const struct mst_frame *f, const struct mst_config *cfg, const struct mst_sprite *sp,
                         uint32_t n, uint32_t y, uint8_t px[4])
{
	uint32_t ay = sp->offs_y + (y - sp->dst_y) * sp->step_y;
	uint32_t ax = sp->offs_x + n * sp->step_x;

	if (sp->bilinear) {
		uint32_t x0, x1, y0, y1;
		uint8_t fx, fy, t[4][4];
		mst_bilinear_index((int32_t)ax, sp->src_w, &x0, &x1, &fx);
		mst_bilinear_index((int32_t)ay, sp->src_h, &y0, &y1, &fy);
		sprite_texel(f, cfg, sp, y0, x0, t[0]);
		sprite_texel(f, cfg, sp, y0, x1, t[1]);
		sprite_texel(f, cfg, sp, y1, x0, t[2]);
		sprite_texel(f, cfg, sp, y1, x1, t[3]);
		for (int c = 0; c < 4; c++)
			px[c] = mst_bilinear(t[0][c], t[1][c], t[2][c], t[3][c], fx, fy);
		return;
	}
	sprite_texel(f, cfg, sp, mst_nearest_index((int32_t)ay, sp->src_h), mst_nearest_index((int32_t)ax, sp->src_w),
	             px);
}

/* The sprite layer's pixels of line y (1.6): the line's spans are the
 * first MST_SPR_LINE_MAX drawn sprites (list order) whose rows hold y. A
 * walker goes along the line: at each pixel x it starts the next span when
 * that span's dst_x <= x (one span per pixel), which then draws from x on
 * (its n-th pixel at x + n) until its dst_x + dst_w; a span started cuts
 * the one before it. Sprites listed by increasing dst_x start at their
 * dst_x. spr[x] gets the span's index or -1, n[x] the pixel's n. */
static void sprite_line(const struct mst_config *cfg, uint32_t y, uint32_t w, int *spr, uint32_t *n)
{
	int span[MST_SPR_LINE_MAX], ns = 0, p = 0, cur = -1;
	uint32_t x0 = 0, x1 = 0;

	for (uint32_t i = 0; i < cfg->spr_n && ns < (int)MST_SPR_LINE_MAX; i++)
		if (cfg->spr_ok[i] && inside(y, cfg->spr[i].dst_y, cfg->spr[i].dst_h))
			span[ns++] = (int)i;
	for (uint32_t x = 0; x < w; x++) {
		if (p < ns && cfg->spr[span[p]].dst_x <= x) {
			cur = span[p++];
			x0 = x;
			x1 = cfg->spr[cur].dst_x + cfg->spr[cur].dst_w;
		}
		spr[x] = (cur >= 0 && x < x1) ? cur : -1;
		n[x] = x - x0;
	}
}

static void over(uint8_t d[3], const uint8_t s[3], uint8_t a, uint8_t op, int premul)
{
	for (int i = 0; i < 3; i++)
		d[i] = mst_blend(s[i], d[i], a, op, premul);
}

void mst_ref_compose(const struct mst_frame *f, const struct mst_config *cfg, uint8_t *rgb)
{
	const struct mst_rgb_layer *ui = &cfg->layer[0], *bg = &cfg->layer[1], *l2 = &cfg->layer[2];
	const struct mst_video_layer *v = &cfg->video;
	static int spr[MST_MAX_OUT_W];
	static uint32_t sn[MST_MAX_OUT_W];

	for (uint32_t y = 0; y < f->out_h; y++) {
		int ui_y = ui->enable && inside(y, ui->dst_y, ui->dst_h);
		int bg_y = bg->enable && inside(y, bg->dst_y, bg->dst_h);
		int l2_y = l2->enable && inside(y, l2->dst_y, l2->dst_h);
		int v_y = v->enable && inside(y, v->dst_y, v->dst_h);

		sprite_line(cfg, y, f->out_w < MST_MAX_OUT_W ? f->out_w : MST_MAX_OUT_W, spr, sn);
		for (uint32_t x = 0; x < f->out_w; x++) {
			uint8_t *o = rgb + 3 * (y * f->out_w + x);
			uint8_t px[4], vid[3], sp[4];
			int ui_in = ui_y && inside(x, ui->dst_x, ui->dst_w);
			int v_in = v_y && inside(x, v->dst_x, v->dst_w);
			const struct mst_sprite *s = x < MST_MAX_OUT_W && spr[x] >= 0 ? &cfg->spr[spr[x]] : NULL;

			if (cfg->noise) {
				if (f->scaler)
					f->scaler(f->ctx, x, y, o);
				else
					o[0] = o[1] = o[2] = 0;
			} else {
				o[0] = (uint8_t)(cfg->bg_color >> 16);
				o[1] = (uint8_t)(cfg->bg_color >> 8);
				o[2] = (uint8_t)cfg->bg_color;
			}

			if (bg_y && inside(x, bg->dst_x, bg->dst_w)) {
				rgb_pixel(f, bg, x, y, px);
				over(o, px, px[3], (uint8_t)bg->opacity, bg->fmt == MST_FMT_PARGB8888);
			}
			/* 1.7: layer 2, right over the background */
			if (l2_y && inside(x, l2->dst_x, l2->dst_w)) {
				rgb_pixel(f, l2, x, y, px);
				over(o, px, px[3], (uint8_t)l2->opacity, l2->fmt == MST_FMT_PARGB8888);
			}

			if (v_in)
				video_pixel(f, v, x, y, vid);
			if (ui_in)
				rgb_pixel(f, ui, x, y, px);
			if (s)
				sprite_pixel(f, cfg, s, sn[x], y, sp);

			/* the sprites lie right under the UI: background, video,
			 * sprites, UI, or with VIDEO_ABOVE_UI background, sprites,
			 * UI, video */
			if (!cfg->video_above_ui) {
				if (v_in)
					over(o, vid, 255, (uint8_t)v->opacity, 0);
				if (s)
					over(o, sp, sp[3], (uint8_t)s->opacity,
					     s->fmt == MST_FMT_PARGB8888 || s->fmt == MST_FMT_PPAL8);
				if (ui_in)
					over(o, px, px[3], (uint8_t)ui->opacity, ui->fmt == MST_FMT_PARGB8888);
			} else {
				if (s)
					over(o, sp, sp[3], (uint8_t)s->opacity,
					     s->fmt == MST_FMT_PARGB8888 || s->fmt == MST_FMT_PPAL8);
				if (ui_in)
					over(o, px, px[3], (uint8_t)ui->opacity, ui->fmt == MST_FMT_PARGB8888);
				if (v_in)
					over(o, vid, 255, (uint8_t)v->opacity, 0);
			}
		}
	}
}

uint32_t mst_crc32(uint32_t crc, const uint8_t *p, size_t n)
{
	/* reflected CRC-32, polynomial 0xEDB88320, four bits at a time */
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

uint32_t mst_frame_checksum(const uint8_t *rgb, uint32_t w, uint32_t h)
{
	return mst_crc32(0, rgb, (size_t)w * h * 3);
}
