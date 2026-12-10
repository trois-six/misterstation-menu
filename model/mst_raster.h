/* SPDX-License-Identifier: GPL-2.0-or-later
 *
 * MiSTerStation menu core: the textured-quad rasterizer (phase P0 of
 * MiSTerStation's docs/research/mister-fpga-rasterizer.md), its command
 * list ABI (1.7-draft) and its bit-exact reference model.
 *
 * The rasterizer draws a list of axis-aligned quads (solid or textured,
 * nearest or bilinear, tinted, blended source-over or copied) into a
 * rectangle of a page in DDR, band by band in an on-chip band buffer, each
 * output pixel written to DDR once. MiSTerStation (or the board tool)
 * writes the list, then a new sequence number into the control block; the
 * core draws and writes a status block. See docs/rasterizer.md.
 *
 * The per-pixel arithmetic is the software renderer's
 * (src/core/renderer/software.rs in MiSTerStation): mul255, llvmpipe's
 * two-step 8-bit lerp, the source-over blend with or without the kept
 * alpha. The texel coordinates are 16.16 steppers (the study's "motion
 * mode"): nearest columns are the software's own stepping, rows and
 * bilinear taps approximate its per-row and per-column floats (exact
 * tables are phase P2).
 *
 * Copyright (C) 2026 MiSTerStation contributors
 */
#ifndef MST_RASTER_H
#define MST_RASTER_H

#include <stddef.h>
#include <stdint.h>
#include "mst_abi.h"

#ifdef __cplusplus
extern "C" {
#endif

/* ---- addresses (in the descriptor table's 4 KiB page) ------------------ */

#define MST_RC_ADDR        (MST_DESC_ADDR + 0x400u)   /* control block, written by MiSTerStation */
#define MST_RC_SIZE        64u
#define MST_RS_ADDR        (MST_DESC_ADDR + 0x180u)   /* status, written by the core */
#define MST_RS_SIZE        64u

#define MST_RC_MAGIC       0x5254534Du   /* "MSTR", at MST_RC_MAGIC_OFF */
#define MST_RS_MAGIC       0x5352534Du   /* "MSRS" */
#define MST_R_VERSION      0x00020002u   /* the core's, 2.2 (2.0: 1.8-draft before the sprite layer went, the P0 - P2 prototype; 2.1: AFFINE; 2.2: the compositor's underrun events) */

/* control block */
#define MST_RC_SEQ         0x00   /* a value other than the status's seq starts a frame */
#define MST_RC_LIST        0x04   /* physical address of the first descriptor (8-byte aligned) */
#define MST_RC_COUNT       0x08   /* descriptors (more than MST_R_QUADS_MAX taken as the maximum) */
#define MST_RC_TARGET      0x0C   /* the page's base (8-byte aligned) */
#define MST_RC_STRIDE      0x10   /* the page's row stride in bytes, [15:0], a multiple of 8 */
#define MST_RC_AREA        0x14   /* the repainted rectangle: x | y << 16 (x even) */
#define MST_RC_AREA_SIZE   0x18   /* w | h << 16 (w even, 2 - MST_R_AREA_W_MAX; h >= 1) */
#define MST_RC_FLAGS       0x1C   /* bits 15:8 the rate cap (MST_RC_PACE); the others reserved (0) */
#define MST_RC_CLEAR       0x20   /* 0xAARRGGBB: every pixel of the area before the first quad */
#define MST_RC_MAGIC_OFF   0x3C

/* status */
#define MST_RS_MAGIC_OFF   0x00
#define MST_RS_VERSION     0x04
#define MST_RS_SEQ         0x08   /* the last frame drawn or refused */
#define MST_RS_STATE       0x0C   /* bit 0: the frame was refused (control block); bit 1: stopped by the
                                     watchdog (core 2.2 from 2026-12-10); bits 31:16 quads refused */
#define MST_RS_QUADS       0x10   /* quads drawn */
#define MST_RS_BUSY        0x14   /* clocks (133.33 MHz) from the start to the last write */
#define MST_RS_WAIT        0x18   /* clocks the pixel pipeline waited for texture rows */
#define MST_RS_CRC         0x1C   /* CRC-32 (zlib) of the area as written, rows in order, 4 bytes a pixel */
#define MST_RS_PIXELS      0x20   /* layer-pixels drawn */
#define MST_RS_STARVE      0x24   /* clocks the pixel pipeline had no row to draw */
#define MST_RS_BANDWAIT    0x28   /* clocks the pixel pipeline waited for a band's write-out */
#define MST_RS_RD_BEATS    0x2C   /* 8-byte words read (list and texels) */
#define MST_RS_WR_BEATS    0x30   /* 8-byte words written (the area) */
#define MST_RS_FRAMES      0x34   /* frames drawn since the core's load */

#define MST_RS_ST_REFUSED  (1u << 0)
/* the frame made no progress for 2^24 clocks (126 ms) and was stopped,
 * partly written (a safety net: never seen since the band-end fix) */
#define MST_RS_ST_ABORTED  (1u << 1)

/* The rate cap (flags bits 15:8, n): 0 none (the core's 853 MB/s pacing a
 * port); n >= 1: on each port the rasterizer moves at most 4 / n beats a
 * clock on average, 4,267 / n MB/s at 133.33 MHz (n <= 5 adds nothing to
 * the core's own pacing). Each of its bursts adds its beats to a debt
 * paid back 4 / n a clock; it asks for the port again once the debt is
 * paid. It changes no pixel. MiSTerStation sets it while the compositor
 * scans a full-size page out (P2): a 1080p page reads 498 MB/s on ram1. */
#define MST_RC_PACE(n)     (((uint32_t)(n) & 0xFFu) << 8)
#define MST_RC_PACE_OF(f)  (((f) >> 8) & 0xFFu)

/* ---- the quad descriptor (64 bytes) ------------------------------------ */

#define MST_RQ_SIZE        64u
#define MST_RQ_OP          0x00
#define MST_RQ_P0          0x04   /* px0 | py0 << 16: first pixel (page coordinates) */
#define MST_RQ_P1          0x08   /* px1 | py1 << 16: past the last pixel */
#define MST_RQ_BASE        0x0C   /* texel (0, 0), 4-byte aligned */
#define MST_RQ_STRIDE      0x10   /* bytes, [15:0] */
#define MST_RQ_SIZE_WH     0x14   /* w | h << 16 (texels) */
#define MST_RQ_WRAP        0x18   /* QUAD: reserved (0); AFFINE: the row table's address (8-byte aligned) */
#define MST_RQ_TABLE       0x18
#define MST_RQ_U0          0x1C   /* signed 16.16 texel column of pixel px0 (bilinear: half a texel taken off) */
#define MST_RQ_DU          0x20   /* per pixel */
#define MST_RQ_V0          0x24   /* row of pixel row py0 */
#define MST_RQ_DV          0x28   /* per pixel row */
#define MST_RQ_COLOR       0x2C   /* 0xRRGGBBAA, ES's colour order: the tint */

/* op word */
#define MST_RQ_OP_MASK     0xFu
#define MST_RQ_OP_NOP      0u
#define MST_RQ_OP_QUAD     1u
#define MST_RQ_OP_AFFINE   2u   /* a turned textured triangle: spans and starts from a row table (P3) */
#define MST_RQ_TEX         (1u << 4)   /* textured, else the colour alone */
#define MST_RQ_LINEAR      (1u << 5)   /* GL_LINEAR, else nearest */
#define MST_RQ_BLEND(b)    (((uint32_t)(b) & 3u) << 6)
#define MST_RQ_KEEP        (1u << 8)   /* source-over keeps the alpha byte: a + mul255(d_a, 255 - a) */
#define MST_RQ_XRGB        (1u << 9)   /* texels opaque (alpha read as 255) */

enum mst_rblend {
	MST_RB_OVER = 0,   /* SRC_ALPHA, ONE_MINUS_SRC_ALPHA */
	MST_RB_COPY = 1,   /* ONE, ZERO */
};

/* ---- limits ------------------------------------------------------------ */

#define MST_R_QUADS_MAX    256u
#define MST_R_AREA_W_MAX   1024u   /* the band buffer's width */
#define MST_R_BAND_H       16u     /* rows of a band */
#define MST_R_TEX_W_MAX    2047u   /* texels of a row (the row cache's 2,048, with its first word's offset) */
#define MST_R_COORD_MAX    4096u   /* page coordinates are 12-bit */

/* ---- model -------------------------------------------------------------- */

struct mst_rctl {
	uint32_t seq, list, count, target, stride;
	uint32_t area_x, area_y, area_w, area_h;
	uint32_t flags, clear;
};

/* AFFINE (P3): the triangle's box [px0, px1) x [py0, py1); its row table at
 * MST_RQ_TABLE, one MST_RT_SIZE entry per row py0 .. py1 - 1:
 *   +0  x0 | x1 << 16: the row's pixels [x0, x1) (page coordinates; a
 *       row with x0 >= x1, or outside [px0, px1), draws nothing)
 *   +8  u, +16 v: signed 32.32 texel coordinates at pixel x0 (the
 *       software's Affine::start, half a texel not taken off)
 * and the steps per pixel along a row, su and sv (signed 32.32), in the
 * QUAD's u0 / du (su's low / high words) and v0 / dv (sv's). Pixel x of a
 * row samples at (u + (x - x0) su, v + (x - x0) sv): GL_LINEAR at the 24.8
 * coordinates (t >> 24) - 128 (Sampler::taps, clamped, the software's
 * bilinear), or the texel (t >> 32) clamped; then the tint and the blend
 * as a QUAD's. TEX is required. The software renderer's
 * triangle::affine rows, given its spans (its inside tests) and starts. */
#define MST_RT_SIZE        32u
#define MST_R_AFF_H_MAX    4095u   /* texture rows (the tile cache's coordinates) */

struct mst_rquad {
	unsigned op;
	int tex, linear, keep, xrgb;
	unsigned blend;
	uint32_t px0, py0, px1, py1;
	uint32_t base, stride, w, h;
	uint32_t u0, du, v0, dv;   /* signed 16.16, two's complement (AFFINE: su, sv's words) */
	uint32_t table;            /* AFFINE: the row table */
	uint32_t color;            /* 0xRRGGBBAA */
};

void mst_rctl_pack(const struct mst_rctl *c, uint8_t out[MST_RC_SIZE]);
/* returns 1 when the magic is there */
int mst_rctl_unpack(const uint8_t in[MST_RC_SIZE], struct mst_rctl *c);
void mst_rquad_pack(const struct mst_rquad *q, uint8_t out[MST_RQ_SIZE]);
void mst_rquad_unpack(const uint8_t in[MST_RQ_SIZE], struct mst_rquad *q);

/* The most beats the rasterizer can move on one port in `clocks` clocks
 * under the rate cap `pace` (MST_RC_PACE_OF): clocks * 4 / pace, plus the
 * burst that may start at the window's end (64 beats); `clocks` without a
 * cap or with pace <= 4. */
uint64_t mst_raster_pace_max_beats(uint64_t clocks, uint32_t pace);

/* the count the core takes */
uint32_t mst_raster_count(const struct mst_rctl *c);
/* 1 when the core draws the frame, 0 when it refuses it */
int mst_raster_ctl_ok(const struct mst_rctl *c);
/* 1 drawn, 0 skipped (NOP or another op), -1 refused */
int mst_raster_quad_ok(const struct mst_rctl *c, const struct mst_rquad *q);

/* AFFINE: the steps, from the quad's words */
static inline int64_t mst_rquad_su(const struct mst_rquad *q) { return (int64_t)((uint64_t)q->du << 32 | q->u0); }
static inline int64_t mst_rquad_sv(const struct mst_rquad *q) { return (int64_t)((uint64_t)q->dv << 32 | q->v0); }

/* the software renderer's integer core */
uint32_t mst_r_mul255(uint32_t a, uint32_t b);
/* a + floor((b - a) * w / 256), per 8-bit value, w 0 - 255 */
uint32_t mst_r_lerp(uint32_t a, uint32_t b, uint32_t w);
/* blends source [r, g, b, a] over the 0xAARRGGBB pixel *d */
void mst_r_blend(uint32_t *d, const uint32_t s[4], unsigned blend, int keep);

typedef uint32_t (*mst_rd32)(void *ctx, uint32_t addr);
typedef void (*mst_wr32)(void *ctx, uint32_t addr, uint32_t v);

/* AFFINE: the colour before the blend of the pixel at 32.32 coordinates
 * (u, v), [r, g, b, a] */
void mst_raster_sample_affine(const struct mst_rquad *q, int64_t u, int64_t v, mst_rd32 rd, void *ctx, uint32_t s[4]);

/* the quad's colour at a pixel before the blend, [r, g, b, a] */
void mst_raster_sample(const struct mst_rquad *q, uint32_t x, uint32_t y, mst_rd32 rd, void *ctx, uint32_t s[4]);

struct mst_rstat {
	uint32_t seq, state, quads, refused, crc, pixels;
};

/* Draws the frame the control block c describes as the core does: reads
 * the list and the texels with rd, writes the area of the page with wr,
 * fills st as the core's status (seq, state, counts, CRC). A refused frame
 * writes nothing. */
void mst_raster_draw(const struct mst_rctl *c, mst_rd32 rd, mst_wr32 wr, void *ctx, struct mst_rstat *st);

/* ---- synthetic scenes (the bench, the model's tests, the board tool) ---- */

enum mst_rscene {
	MST_SC_BATOCERA = 0,   /* carbon-batocera's half-size motion frame: two 1280x720 pictures
	                          cross-fading, a 1920x1080 mostly transparent overlay, logos,
	                          text-like quads, solids */
	MST_SC_BATOCERA_LV,    /* the same with the overlay's 2x2 level (960x540, 1:1) */
	MST_SC_BILIN_1X,       /* four blended bilinear full-area layers, 1:1 with a half-texel offset */
	MST_SC_BILIN_DOWN,     /* four blended bilinear layers, 2:1 down */
	MST_SC_BILIN_UP,       /* four blended bilinear layers, 1:2 up */
	MST_SC_NEAREST_1X,     /* four blended nearest layers, 1:1 */
	MST_SC_SOLID,          /* eight blended solid full-area layers */
	MST_SC_GLYPHS,         /* 1,500 small nearest quads (12x16) from an atlas */
	MST_SC_RANDOM,         /* random quads of every kind (seeded) */
	MST_SC_TURNED,         /* P3: a wheel of turned logos (AFFINE pairs) over a picture, Hypermax-like */
	MST_SC_TURNED_RANDOM,  /* P3: random turned triangles of every kind (seeded), odd tables included */
	MST_SC_TURNED_BIG,     /* P3: large turned pictures (Hypermax's card, panel and logo), the cache's reuse */
	MST_SC_EMPTY_TAIL,     /* eight blended solid layers over rows 0 - 99, the bands below without a quad
	                          (the core's hang of 2026-12-10 before the band-end fix) */
	MST_SC_COUNT
};

const char *mst_rscene_name(int scene);

/* where a scene puts things */
#define MST_SC_LIST        (MST_TEST_ADDR + 0x200000u)   /* the command list, after the page */
#define MST_SC_PAGE        MST_TEST_ADDR          /* the 960x540 target page, stride 3840 */
#define MST_SC_TEX         0x38000000u            /* textures, in the cores' DDR3 */
#define MST_SC_TEX_SIZE    0x04000000u            /* at most 64 MiB */

/* Writes the scene's textures and list with wr, fills the control block
 * (seq 0: the caller sets it). seed varies MST_SC_RANDOM. Area: the whole
 * 960x540 page, but MST_SC_RANDOM, which also tries offset areas. */
void mst_rscene_build(int scene, uint32_t seed, mst_wr32 wr, void *ctx, struct mst_rctl *c);

/* CRC-32 of zlib (as mst_crc32 of mst_ref.c, repeated so that the raster
 * model stands alone) */
uint32_t mst_r_crc32(uint32_t crc, const uint8_t *p, size_t n);

#ifdef __cplusplus
}
#endif

#endif
