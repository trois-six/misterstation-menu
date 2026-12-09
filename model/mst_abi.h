/* SPDX-License-Identifier: GPL-2.0-or-later
 *
 * MiSTerStation menu core: compositor descriptor ABI, version 1.7.
 *
 * The descriptor table is 256 bytes at physical address MST_DESC_ADDR,
 * little-endian 32-bit fields. The core reads it once per frame during its
 * vertical blank and writes a status block at MST_STAT_ADDR (40 bytes, 112
 * from the 2.2 core: the underrun events). From
 * 1.6 the table may point to a sprite block (sprite descriptors and their
 * palettes), read in the same vertical blank; from 1.7 a second picture
 * layer's descriptor at MST_L2_ADDR, valid with MST_FLAG_LAYER2. See
 * docs/compositor-abi.md
 * for the rules (sequence lock, alignment, limits).
 *
 * Copyright (C) 2026 MiSTerStation contributors
 */
#ifndef MST_ABI_H
#define MST_ABI_H

#include <stdint.h>

#define MST_DESC_ADDR      0x21800000u
#define MST_DESC_SIZE      256u
#define MST_STAT_ADDR      (MST_DESC_ADDR + 0x100u)
#define MST_STAT_SIZE      112u   /* 40 before the 2.2 core (MST_S_EV_COUNT, MST_S_EVENTS) */

/* Free DDR the core never touches, for MiSTerStation's buffers. */
#define MST_BUF0_ADDR      (MST_DESC_ADDR + 0x1000u)   /* to 0x21FFFFFF */
#define MST_BUF0_SIZE      (0x00800000u - 0x1000u)
#define MST_BUF1_ADDR      0x237BB000u                 /* to 0x23FFFFFF */
#define MST_BUF1_SIZE      (0x24000000u - 0x237BB000u)

/* Where a layer read from the table may lie: the two free regions, Main's
 * framebuffers between them and, from 1.4, the cores' DDR3 after them
 * (MST_CLEAR_ADDR to 0x3FFFFFFF: the core clears it when it is loaded). A
 * layer outside is left out (1.2). */
#define MST_LAYER_MIN      MST_BUF0_ADDR
#define MST_LAYER_END      0x40000000u

/* The board tools' scratch region (mstctl setup, devmem_bw): the end of
 * BUF1, after MiSTerStation's video ring (8 x 512 KiB from MST_BUF1_ADDR,
 * to 0x23BBAFFF). MiSTerStation keeps its buffers out of it. */
#define MST_TEST_ADDR      0x23C00000u
#define MST_TEST_SIZE      0x00400000u

#define MST_MAGIC          0x4354534Du   /* "MSTC" */
#define MST_STAT_MAGIC     0x5354534Du   /* "MSTS" */
#define MST_VERSION        0x00010007u   /* the table's: major 1, minor 7 (1.1: CRC-32 checksum, 1.2: layers bounded, 1.3: clear status, 1.4: layers in the cores' DDR3, 1.5: bilinear background, read through a second port, 1.6: sprite layer, 1.7: layer 2); a core takes any 1.x table */
#define MST_CORE_VERSION   0x00020002u   /* the core's (status words 0x104 and the rasterizer's): 2.0, 1.8's features without 1.6's sprite layer (the table's sprite words ignored); 2.1, the rasterizer's turned triangles (AFFINE); 2.2, the underrun events in the status block */

/* header */
#define MST_OFF_MAGIC      0x000
#define MST_OFF_VERSION    0x004
#define MST_OFF_SEQ        0x008   /* sequence lock: odd while being written */
#define MST_OFF_FLAGS      0x00C
#define MST_OFF_BG_COLOR   0x010   /* 0x00RRGGBB */
#define MST_OFF_LFB_GUARD  0x014   /* 0, or LFB width | height << 16 */
#define MST_OFF_SPR_LIST   0x018   /* 1.6 - 1.7: physical address of the sprite block (8-byte aligned), or 0; ignored by 2.0 */
#define MST_OFF_SPR_CTRL   0x01C   /* 1.6: sprites [6:0] (0 - 64), palettes [10:8] (0 - 4) */

#define MST_FLAG_ENABLE         (1u << 0)
#define MST_FLAG_VIDEO_ABOVE_UI (1u << 1)
/* 1.7: the descriptor at MST_L2_ADDR is valid (layer 2, right over the
 * background); written as zero before 1.7, so the core ignores it */
#define MST_FLAG_LAYER2         (1u << 2)

/* 1.7: layer 2, the background's twin, laid out as an RGB layer (MST_L_*
 * offsets, BILINEAR as the background's), in the table's page */
#define MST_L2_ADDR        (MST_DESC_ADDR + 0x200u)
#define MST_L2_SIZE        64u

/* RGB layers (UI, background): 64 bytes each */
#define MST_OFF_UI         0x020
#define MST_OFF_BG         0x060
#define MST_L_CTRL         0x00   /* EN, FOLLOW_LFB (UI), FMT, SWAP_RB, BILINEAR (background), OPACITY */
#define MST_L_BASE         0x04
#define MST_L_STRIDE       0x08   /* bytes, [15:0] */
#define MST_L_SRC          0x0C   /* width | height << 16 */
#define MST_L_DST_POS      0x10   /* x | y << 16 */
#define MST_L_DST_SIZE     0x14   /* w | h << 16 */
#define MST_L_STEP_X       0x18   /* u16.16 */
#define MST_L_STEP_Y       0x1C
#define MST_L_OFFS_X       0x20   /* s16.16 */
#define MST_L_OFFS_Y       0x24

#define MST_CTRL_EN             (1u << 0)
#define MST_CTRL_FOLLOW_LFB     (1u << 1)
#define MST_CTRL_FMT(f)         (((uint32_t)(f) & 7u) << 4)
#define MST_CTRL_SWAP_RB        (1u << 8)
/* 1.5, background layer only: bilinear sampling (sub-pixel positions, as
 * the video layer), else nearest; reserved (0) on the UI layer */
#define MST_CTRL_BILINEAR       (1u << 9)
#define MST_CTRL_OPACITY(o)     (((uint32_t)(o) & 0xFFu) << 16)

enum mst_rgb_fmt {
	MST_FMT_XRGB8888 = 0,   /* u32 0xXXRRGGBB, opaque */
	MST_FMT_ARGB8888 = 1,   /* u32 0xAARRGGBB, straight alpha */
	MST_FMT_PARGB8888 = 2,  /* u32 0xAARRGGBB, premultiplied alpha */
	MST_FMT_RGB565 = 3,     /* u16 RRRRRGGGGGGBBBBB, opaque */
	MST_FMT_ARGB1555 = 4    /* u16 ARRRRRGGGGGBBBBB, 1-bit alpha */
};

/* video layer: 64 bytes */
#define MST_OFF_VIDEO      0x0A0
#define MST_V_CTRL         0x00   /* EN, FMT (0 = I420), OPACITY */
#define MST_V_BASE_Y       0x04
#define MST_V_BASE_U       0x08
#define MST_V_BASE_V       0x0C
#define MST_V_STRIDES      0x10   /* luma [15:0] | chroma [31:16] */
#define MST_V_SRC          0x14   /* luma width | height << 16 */
#define MST_V_DST_POS      0x18
#define MST_V_DST_SIZE     0x1C
#define MST_V_STEP_X       0x20
#define MST_V_STEP_Y       0x24
#define MST_V_OFFS_X       0x28
#define MST_V_OFFS_Y       0x2C
#define MST_V_CSTEP_X      0x30
#define MST_V_CSTEP_Y      0x34
#define MST_V_COFFS_X      0x38
#define MST_V_COFFS_Y      0x3C

/* colour matrix: signed Q13 coefficients, y offset */
#define MST_OFF_CSC        0x0E0
#define MST_C_R            0x00   /* c_ry | c_ru << 16 */
#define MST_C_RV_GY        0x04   /* c_rv | c_gy << 16 */
#define MST_C_G            0x08   /* c_gu | c_gv << 16 */
#define MST_C_B            0x0C   /* c_by | c_bu << 16 */
#define MST_C_BV_YOFF      0x10   /* c_bv | y_off << 16 */

/* 1.6: the sprite layer. The table's spr_list points to a sprite block:
 * MST_SPR_MAX descriptors of MST_SPR_SIZE bytes (the first spr_count are
 * read), then, at MST_SPR_PAL_OFF, spr_npal palettes of 256 u32
 * 0xAARRGGBB entries. The block (MST_SPR_PAL_OFF + npal * MST_SPR_PAL_SIZE
 * bytes) must lie in the regions. A sprite descriptor is laid out as an
 * RGB layer (MST_L_* offsets, 64 bytes) with PAL in ctrl[11:10]. */
#define MST_SPR_SIZE       64u
#define MST_SPR_MAX        64u
#define MST_SPR_PAL_OFF    0x1000u
#define MST_SPR_PAL_SIZE   0x400u
#define MST_SPR_PAL_MAX    4u
#define MST_SPR_LINE_MAX   8u      /* sprites drawn on one output line */
#define MST_SPR_ROW_MAX    1024u   /* bytes of a sprite row, with its first word's offset */
#define MST_SPR_CTRL(n, npal)  (((uint32_t)(n) & 0x7Fu) | ((uint32_t)(npal) & 7u) << 8)
#define MST_CTRL_PAL(p)    (((uint32_t)(p) & 3u) << 10)

enum mst_spr_fmt {
	/* 0 - 4: enum mst_rgb_fmt */
	MST_FMT_ARGB4444 = 5,   /* u16 AAAARRRRGGGGBBBB, straight alpha */
	MST_FMT_PAL8 = 6,       /* 8-bit index into palette PAL, entries straight alpha */
	MST_FMT_PPAL8 = 7       /* 8-bit index, entries premultiplied */
};

/* status block, written by the core after each read */
#define MST_S_MAGIC        0x00
#define MST_S_VERSION      0x04
#define MST_S_FRAME        0x08   /* frames since the core started */
#define MST_S_SEQ          0x0C   /* sequence of the descriptor in use */
#define MST_S_STATE        0x10
#define MST_S_UNDERRUNS    0x14   /* lines shown before their data arrived */
#define MST_S_OUT_SIZE     0x18   /* output width | height << 16 */
#define MST_S_LFB_SIZE     0x1C   /* Main's framebuffer width | height << 16 */
#define MST_S_CHECKSUM     0x20   /* CRC-32 of the last composed frame (mst_frame_checksum) */
#define MST_S_CLEAR_CYCLES 0x24   /* 1.3: the DDR3 clear's length in 133.33 MHz clocks (counting until done) */
#define MST_S_EV_COUNT     0x28   /* 2.2: underrun events since the core started (written after the events) */
#define MST_S_EVENTS       0x30   /* 2.2: the last MST_EV_SLOTS events, event n at slot n % MST_EV_SLOTS */

/* 2.2: an underrun event, a run of consecutive late lines of one frame:
 * two 64-bit words, the first ending at +8 */
#define MST_EV_SLOTS       4u
#define MST_EV_BYTES       16u
#define MST_EV_LINE(w0)    ((w0) & 0xFFFu)           /* its first line */
#define MST_EV_LINES(w0)   ((w0) >> 12 & 0xFFFu)     /* its length in lines (saturated) */
#define MST_EV_LATE(w0)    ((w0) >> 24 & 0xFu)       /* the layers late on one of its lines (MST_EV_UI ...) */
#define MST_EV_NEED(w0)    ((w0) >> 28 & 0xFu)       /* the layers one of its lines shows */
/* w1 (+0x04): the frame (MST_S_FRAME) of its first line */
#define MST_EV_WAIT1(w2)   ((w2) & 0xFFFFu)          /* the core's port: the longest wait for read data, clocks */
#define MST_EV_WAIT2(w2)   ((w2) >> 16)              /* the second port's, likewise (since the last line on time) */
#define MST_EV_FETCH(w3)   ((w3) & 0xFFFu)           /* the line being fetched at its first line */
#define MST_EV_STATE(w3)   ((w3) >> 12 & 0x1Fu)      /* the fetch state machine's state then */
#define MST_EV_HALF        (1u << 17)                /* w3: the UI layer magnified (a half-size page) */
#define MST_EV_RAST        (1u << 18)                /* w3: the rasterizer drew since the last line on time */
#define MST_EV_UI          (1u << 0)
#define MST_EV_BG          (1u << 1)
#define MST_EV_LAYER2      (1u << 2)
#define MST_EV_VIDEO       (1u << 3)

#define MST_ST_DESC_ACTIVE (1u << 0)
#define MST_ST_FB_SHOWN    (1u << 1)
#define MST_ST_LFB_EN      (1u << 2)
#define MST_ST_TORN        (1u << 3)
#define MST_ST_GUARD       (1u << 4)
#define MST_ST_BAD_MAGIC   (1u << 5)
#define MST_ST_DISABLED    (1u << 6)
#define MST_ST_NOISE       (1u << 7)
#define MST_ST_REJ_UI      (1u << 8)    /* 1.2: the UI layer lies outside the regions */
#define MST_ST_REJ_BG      (1u << 9)    /* 1.2: the background layer, likewise */
#define MST_ST_REJ_VIDEO   (1u << 10)   /* 1.2: a video plane, likewise */
#define MST_ST_DDR_CLEARED (1u << 11)   /* 1.3: the DDR3 from MST_CLEAR_ADDR is cleared since the core's load */
#define MST_ST_SDR_CLEARED (1u << 12)   /* 1.3: the SDRAM's first 32 MiB, likewise */
#define MST_ST_REJ_SPRLIST (1u << 13)   /* 1.6: the sprite block lies outside the regions: no sprites */
#define MST_ST_REJ_SPRITE  (1u << 14)   /* 1.6: a sprite is left out (outside the regions, rows too long, palette not loaded) */
#define MST_ST_REJ_LAYER2  (1u << 15)   /* 1.7: layer 2 lies outside the regions */

/* 1.3: what the core clears with zeros when it is loaded, as the official
 * menu core does (it clears them while Main hides its framebuffer) */
#define MST_CLEAR_ADDR     0x24000000u   /* DDR3, to 0x3FFFFFFF */
#define MST_CLEAR_SIZE     0x1C000000u
#define MST_CLEAR_HZ       133333333u    /* the clock of MST_S_CLEAR_CYCLES */
#define MST_SDR_CLEAR_SIZE 0x02000000u   /* SDRAM add-on, from 0 */

/* limits */
#define MST_MAX_OUT_W      2048   /* the HDMI mode's active size */
#define MST_MAX_OUT_H      2048
#define MST_MAX_RGB_W      2040
#define MST_MAX_VIDEO_W    2032

#endif
