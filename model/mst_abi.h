/* SPDX-License-Identifier: GPL-2.0-or-later
 *
 * MiSTerStation menu core: the ABI between MiSTerStation and the core,
 * version 1.0: the compositor's descriptor table and status block (this
 * file), the rasterizer's control block, command list and status
 * (mst_raster.h).
 *
 * The descriptor table is 256 bytes at physical address MST_DESC_ADDR,
 * little-endian 32-bit fields. The core reads it once per frame during its
 * vertical blank, with the second picture layer's descriptor at
 * MST_L2_ADDR when MST_FLAG_LAYER2 is set, and writes a status block at
 * MST_STAT_ADDR. See docs/compositor-abi.md for the rules (sequence lock,
 * alignment, limits). Words and bits said to be reserved are written 0 and
 * ignored by the reader.
 *
 * Copyright (C) 2026 MiSTerStation contributors
 */
#ifndef MST_ABI_H
#define MST_ABI_H

#include <stdint.h>

#define MST_DESC_ADDR      0x21800000u
#define MST_DESC_SIZE      256u
#define MST_STAT_ADDR      (MST_DESC_ADDR + 0x100u)
#define MST_STAT_SIZE      112u

/* Free DDR the core never touches, for MiSTerStation's buffers. */
#define MST_BUF0_ADDR      (MST_DESC_ADDR + 0x1000u)   /* to 0x21FFFFFF */
#define MST_BUF0_SIZE      (0x00800000u - 0x1000u)
#define MST_BUF1_ADDR      0x237BB000u                 /* to 0x23FFFFFF */
#define MST_BUF1_SIZE      (0x24000000u - 0x237BB000u)

/* Where a layer read from the table may lie: the two free regions, Main's
 * framebuffers between them and the cores' DDR3 after them
 * (MST_CLEAR_ADDR to 0x3FFFFFFF: the core clears it when it is loaded). A
 * layer outside is left out. */
#define MST_LAYER_MIN      MST_BUF0_ADDR
#define MST_LAYER_END      0x40000000u

/* The board tools' scratch region (mstctl setup, devmem_bw): the end of
 * BUF1, after MiSTerStation's video ring (8 x 512 KiB from MST_BUF1_ADDR,
 * to 0x23BBAFFF). MiSTerStation keeps its buffers out of it. */
#define MST_TEST_ADDR      0x23C00000u
#define MST_TEST_SIZE      0x00400000u

#define MST_MAGIC          0x4354534Du   /* "MSTC" */
#define MST_STAT_MAGIC     0x5354534Du   /* "MSTS" */
#define MST_VERSION        0x00010000u   /* 1.0: the table's, the compositor's status's and the rasterizer's
                                            status's; the core takes a table of any 1.x */

/* header */
#define MST_OFF_MAGIC      0x000
#define MST_OFF_VERSION    0x004
#define MST_OFF_SEQ        0x008   /* sequence lock: odd while being written */
#define MST_OFF_FLAGS      0x00C
#define MST_OFF_BG_COLOR   0x010   /* 0x00RRGGBB */
#define MST_OFF_LFB_GUARD  0x014   /* 0, or LFB width | height << 16 */
/* 0x018 - 0x01F: reserved */

#define MST_FLAG_ENABLE         (1u << 0)
#define MST_FLAG_VIDEO_ABOVE_UI (1u << 1)
/* the descriptor at MST_L2_ADDR is valid (layer 2, right over the
 * background); without it the core does not read it */
#define MST_FLAG_LAYER2         (1u << 2)

/* layer 2, the background's twin, laid out as an RGB layer (MST_L_*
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
/* background and layer 2 only: bilinear sampling (sub-pixel positions, as
 * the video layer), else nearest; reserved on the UI layer */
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
#define MST_S_CLEAR_CYCLES 0x24   /* the DDR3 clear's length in 133.33 MHz clocks (counting until done) */
#define MST_S_EV_COUNT     0x28   /* underrun events since the core started (written after the events) */
#define MST_S_EVENTS       0x30   /* the last MST_EV_SLOTS events, event n at slot n % MST_EV_SLOTS */

/* an underrun event, a run of consecutive late lines of one frame:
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
#define MST_ST_REJ_UI      (1u << 8)    /* the UI layer lies outside the regions */
#define MST_ST_REJ_BG      (1u << 9)    /* the background layer, likewise */
#define MST_ST_REJ_VIDEO   (1u << 10)   /* a video plane, likewise */
#define MST_ST_DDR_CLEARED (1u << 11)   /* the DDR3 from MST_CLEAR_ADDR is cleared since the core's load */
#define MST_ST_SDR_CLEARED (1u << 12)   /* the SDRAM's first 32 MiB, likewise */
/* bits 13 and 14: reserved */
#define MST_ST_REJ_LAYER2  (1u << 15)   /* layer 2 lies outside the regions */

/* what the core clears with zeros when it is loaded, as the official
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
