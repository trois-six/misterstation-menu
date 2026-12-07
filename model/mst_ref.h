/* SPDX-License-Identifier: GPL-2.0-or-later
 *
 * MiSTerStation menu core: bit-exact reference model of the compositor.
 *
 * Integer formulas only, the same as the RTL: the Verilator testbench
 * checks the core's pixels against it, and MiSTerStation's software
 * fallback (step 3) uses the same formulas so that both paths draw the same
 * picture.
 *
 * Copyright (C) 2026 MiSTerStation contributors
 */
#ifndef MST_REF_H
#define MST_REF_H

#include <stddef.h>
#include <stdint.h>
#include "mst_abi.h"

#ifdef __cplusplus
extern "C" {
#endif

/* ---- pixel formulas ---------------------------------------------------- */

/* src over dst, one channel. a: source alpha, op: layer opacity,
 * premul: source colour already multiplied by its alpha. */
uint8_t mst_blend(uint8_t src, uint8_t dst, uint8_t a, uint8_t op, int premul);

/* bilinear: A/B = left/right samples of the top line, C/D of the bottom
 * line, fx/fy = 8-bit fractions. */
uint8_t mst_bilinear(uint8_t a, uint8_t b, uint8_t c, uint8_t d, uint8_t fx, uint8_t fy);

/* colour matrix: coefficients in signed Q13 (8192 = 1.0), order
 * ry ru rv gy gu gv by bu bv. */
struct mst_csc {
	int16_t c[9];
	uint8_t y_off;
};
void mst_yuv_to_rgb(const struct mst_csc *m, uint8_t y, uint8_t u, uint8_t v, uint8_t rgb[3]);

extern const struct mst_csc mst_csc_bt601_limited;
extern const struct mst_csc mst_csc_bt709_limited;
extern const struct mst_csc mst_csc_bt601_full;

/* nearest and bilinear source positions (16.16 accumulators) */
uint32_t mst_nearest_index(int32_t acc, uint32_t n);
void mst_bilinear_index(int32_t acc, uint32_t n, uint32_t *i0, uint32_t *i1, uint8_t *f);

/* step and offset that map dst pixels onto src pixels with pixel centres
 * aligned: src = (dst + 0.5) * src_n / dst_n - 0.5. For bilinear layers. */
void mst_scale_centered(uint32_t src_n, uint32_t dst_n, uint32_t *step, int32_t *offs);
/* nearest layers: src = floor((dst + 0.5) * src_n / dst_n), as the core's
 * default placement of Main's framebuffer. */
void mst_scale_nearest(uint32_t src_n, uint32_t dst_n, uint32_t *step, int32_t *offs);

/* ---- descriptor ------------------------------------------------------ */

/* internal format of a UI layer that follows Main's 8 bpp framebuffer:
 * 8-bit indices into the 256 0x00RRGGBB entries 4 KiB below it (never
 * from a table, whose FMT has 3 bits) */
#define MST_FMT_LFB_PAL8   8u

struct mst_rgb_layer {
	int enable, follow_lfb, swap_rb;
	unsigned fmt, opacity;
	uint32_t base, stride;
	uint32_t src_w, src_h, dst_x, dst_y, dst_w, dst_h;
	uint32_t step_x, step_y;
	int32_t offs_x, offs_y;
	int bilinear;   /* 1.5, background (1.7: and layer 2) only: bilinear sampling, else nearest */
};

struct mst_video_layer {
	int enable;
	unsigned fmt, opacity;
	uint32_t base_y, base_u, base_v, stride_y, stride_c;
	uint32_t src_w, src_h, dst_x, dst_y, dst_w, dst_h;
	uint32_t step_x, step_y, cstep_x, cstep_y;
	int32_t offs_x, offs_y, coffs_x, coffs_y;
	struct mst_csc csc;
};

struct mst_desc {
	uint32_t seq, flags, bg_color, lfb_guard;
	struct mst_rgb_layer ui, bg;
	struct mst_video_layer video;
	/* 1.6: the sprite block (0 sprites: no sprite layer, as before 1.6) */
	uint32_t spr_list;
	unsigned spr_count, spr_npal;
	/* 1.7: layer 2, at MST_L2_ADDR (not in the 256-byte table), used with
	 * MST_FLAG_LAYER2 */
	struct mst_rgb_layer layer2;
};

void mst_desc_pack(const struct mst_desc *d, uint8_t out[MST_DESC_SIZE]);
void mst_desc_unpack(const uint8_t in[MST_DESC_SIZE], struct mst_desc *d);
/* 1.7: layer 2's 64 bytes at MST_L2_ADDR (d->layer2) */
void mst_layer2_pack(const struct mst_desc *d, uint8_t out[MST_L2_SIZE]);
void mst_layer2_unpack(const uint8_t in[MST_L2_SIZE], struct mst_desc *d);

/* 1.6: a sprite of the sprite block, laid out as an RGB layer (fmt 0 - 7,
 * enum mst_rgb_fmt and enum mst_spr_fmt) with its palette pal (0 - 3,
 * PAL8 formats) */
struct mst_sprite {
	int enable, swap_rb, bilinear;
	unsigned fmt, opacity, pal;
	uint32_t base, stride;
	uint32_t src_w, src_h, dst_x, dst_y, dst_w, dst_h;
	uint32_t step_x, step_y;
	int32_t offs_x, offs_y;
};

void mst_sprite_pack(const struct mst_sprite *s, uint8_t out[MST_SPR_SIZE]);
void mst_sprite_unpack(const uint8_t in[MST_SPR_SIZE], struct mst_sprite *s);
/* bytes per pixel of a sprite format: 4, 2 or 1 */
uint32_t mst_sprite_bpp(unsigned fmt);

/* ---- whole frame --------------------------------------------------------- */

/* Main's Linux framebuffer registers as the core sees them */
struct mst_lfb {
	int en;
	unsigned fmt;   /* LFB_FMT */
	uint32_t base, width, height, stride;
	uint32_t hmin, hmax, vmin, vmax;
};

typedef uint8_t (*mst_read8)(void *ctx, uint32_t addr);
/* the scaler's output pixel (the core's own video, the menu's noise) */
typedef void (*mst_scaler_px)(void *ctx, uint32_t x, uint32_t y, uint8_t rgb[3]);

struct mst_frame {
	uint32_t out_w, out_h;      /* the HDMI mode's active size */
	struct mst_lfb lfb;
	int fb_shown;
	mst_read8 rd;               /* DDR contents */
	mst_scaler_px scaler;       /* the base picture when Main's framebuffer is off */
	void *ctx;
};

/* The configuration the core derives from DDR (descriptor) and the LFB
 * registers at the start of a frame: what mst_ref_compose draws. */
struct mst_config {
	int desc_mode, noise, video_above_ui;
	uint32_t bg_color;
	struct mst_rgb_layer layer[3];   /* 0 UI, 1 background, 2 layer 2 (1.7, right over the background) */
	struct mst_video_layer video;
	uint32_t state;                  /* MST_ST_* bits */
	/* 1.6: the sprite layer, between the video (or the background with
	 * VIDEO_ABOVE_UI) and the UI. spr_ok[i]: sprite i is drawn (enabled,
	 * inside the regions, its rows short enough, its palette loaded) */
	unsigned spr_n, spr_npal;
	uint32_t spr_pal;                /* address of palette 0 */
	struct mst_sprite spr[MST_SPR_MAX];
	int spr_ok[MST_SPR_MAX];
};

/* Decode the descriptor at MST_DESC_ADDR as the core does. prev is the
 * configuration of the previous frame (kept on a torn read), or NULL. */
void mst_ref_config(const struct mst_frame *f, const struct mst_config *prev, struct mst_config *cfg);

/* The core modelled: with the sprite layer (1.6 - 1.7, the default), or
 * without it (on = 0: the 2.0 core, which ignores the table's sprite
 * block: no sprite drawn, state bits 13 and 14 never set). */
void mst_ref_set_sprites(int on);

/* Draw the frame: rgb gets out_w * out_h * 3 bytes. */
void mst_ref_compose(const struct mst_frame *f, const struct mst_config *cfg, uint8_t *rgb);

/* CRC-32 of zlib / IEEE 802.3 (reflected, polynomial 0xEDB88320, initial
 * and final value inverted): mst_crc32(0, p, n) = zlib's crc32(0, p, n),
 * and calls chain as zlib's do. */
uint32_t mst_crc32(uint32_t crc, const uint8_t *p, size_t n);

/* The core's checksum of a composed frame (status block, ABI 1.1): the
 * CRC-32 of its pixels in raster order as the bytes R, G, B (the frame
 * as packed RGB24, w * h * 3 bytes). */
uint32_t mst_frame_checksum(const uint8_t *rgb, uint32_t w, uint32_t h);

#ifdef __cplusplus
}
#endif

#endif
