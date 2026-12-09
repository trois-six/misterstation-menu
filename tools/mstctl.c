/* SPDX-License-Identifier: GPL-2.0-or-later
 *
 * MiSTerStation menu core: board test tool. Writes test layers and the
 * descriptor through /dev/mem, reads the status block, and checks the
 * composed picture against the reference model through the checksum the
 * core computes for each frame.
 *
 *   mstctl status
 *   mstctl clear                       zero the descriptor and the status block
 *   mstctl setup VOP UIOP [above]      test layers: colour bars video (I420
 *                                      320x240, x3 at 200,150), RGB565
 *                                      background (480x270, x4), UI = Main's
 *                                      framebuffer, opaque, opacity UIOP
 *   mstctl opacity VOP UIOP            change the opacities (sequence lock)
 *   mstctl verify                      compare the core's checksum of the composed
 *                                      frame (status block) with the model's
 *   mstctl check                       are the test layers still intact in DDR
 *   mstctl enable UI BG VIDEO          switch layers (0 / 1 each)
 *   mstctl wipe                        zero the test region used by setup
 *   mstctl cleared                     count the non-zero 32-bit words of the
 *                                      range the core clears in DDR3 (1.3)
 *   mstctl page UIOP                   1.5: a camera page (XRGB8888 2400x1300
 *                                      in the cores' DDR3) as a bilinear
 *                                      background at a sub-pixel position,
 *                                      full width, under Main's framebuffer
 *                                      at opacity UIOP; no video
 *   mstctl pan SECONDS                 1.5: move the page's camera by a
 *                                      fraction of a pixel every frame, back
 *                                      and forth, then print the underruns
 *   mstctl sprites UIOP                1.6: the page (as mstctl page) and a
 *                                      carousel of five logos (480x167, 8-bit
 *                                      palettized, one palette each, bilinear)
 *                                      as sprites, under Main's framebuffer at
 *                                      opacity UIOP
 *   mstctl carousel SECONDS            1.6: slide the carousel as ES does
 *                                      (the camera moves the page; the logos
 *                                      move, the centred one scaled 1.2 and
 *                                      opaque, the others smaller and half
 *                                      transparent), a frame at a time, then
 *                                      print the underruns
 *
 * The test layers live in the tools' region (MST_TEST_ADDR, the end of
 * BUF1), out of MiSTerStation's video ring. Stop MiSTerStation first
 * (misterstation.sh --stop): it rewrites the descriptor at every change.
 *
 * Copyright (C) 2026 MiSTerStation contributors
 */
#define _GNU_SOURCE
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include "mst_ref.h"

#define LFB_ADDR    0x22001000u

static int memfd = -1;

static uint8_t *map(uint32_t addr, uint32_t size)
{
	void *p;
	if (memfd < 0) {
		memfd = open("/dev/mem", O_RDWR | O_SYNC);
		if (memfd < 0) { perror("/dev/mem"); exit(1); }
	}
	p = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, memfd, addr);
	if (p == MAP_FAILED) { perror("mmap"); exit(1); }
	return p;
}

/* one 32-bit access (the core writes the status block meanwhile; the
 * mappings are 4-byte aligned) */
static uint32_t rd32(const volatile uint8_t *p) { return *(const volatile uint32_t *)(const volatile void *)p; }
static void wr32(volatile uint8_t *p, uint32_t v) { *(volatile uint32_t *)(volatile void *)p = v; }

static void dmb(void) { __sync_synchronize(); }

static volatile uint8_t *desc_page(void) { return map(MST_DESC_ADDR, 4096); }


/* whether a core of status version ver has the feature of ABI 1.minor:
 * from that minor in major 1, always in the 2.0 core (MST_CORE_VERSION,
 * which only lost 1.6's sprite layer) */
static int core_has(uint32_t ver, uint32_t minor)
{
	if (ver >> 16 == 1)
		return (ver & 0xFFFF) >= minor;
	return ver >> 16 == MST_CORE_VERSION >> 16 && minor != 6;
}

static void status(void)
{
	volatile uint8_t *d = desc_page();
	volatile uint8_t *s = d + 0x100;
	printf("magic %08x version %08x frame %u seq %u state %02x underruns %u out %ux%u lfb %ux%u checksum %08x\n",
	       rd32(s + MST_S_MAGIC), rd32(s + MST_S_VERSION), rd32(s + MST_S_FRAME), rd32(s + MST_S_SEQ),
	       rd32(s + MST_S_STATE), rd32(s + MST_S_UNDERRUNS), rd32(s + MST_S_OUT_SIZE) & 0xFFFF,
	       rd32(s + MST_S_OUT_SIZE) >> 16, rd32(s + MST_S_LFB_SIZE) & 0xFFFF, rd32(s + MST_S_LFB_SIZE) >> 16,
	       rd32(s + MST_S_CHECKSUM));
	/* 1.3: the memory clears (an older core leaves the bits and the word 0);
	 * the 2.0 core has them */
	if (core_has(rd32(s + MST_S_VERSION), 3)) {
		uint32_t state = rd32(s + MST_S_STATE), cyc = rd32(s + MST_S_CLEAR_CYCLES);
		printf("clear: ddr3 %s, %u clocks (%.3f s), sdram %s\n", state & MST_ST_DDR_CLEARED ? "done" : "running",
		       cyc, (double)cyc / MST_CLEAR_HZ, state & MST_ST_SDR_CLEARED ? "done" : "running");
	}
	/* 1.6 - 1.7: the sprites (not in 2.0) */
	if (rd32(s + MST_S_VERSION) >> 16 == 1 && (rd32(s + MST_S_VERSION) & 0xFFFF) >= 6) {
		uint32_t state = rd32(s + MST_S_STATE);
		printf("sprites: block %s, %s\n", state & MST_ST_REJ_SPRLIST ? "outside the regions" : "ok",
		       state & MST_ST_REJ_SPRITE ? "some left out" : "none left out");
	}
	/* 2.2: the last underrun events */
	uint32_t ver = rd32(s + MST_S_VERSION);
	if (ver >> 16 == 2 && (ver & 0xFFFF) >= 2) {
		uint32_t n = rd32(s + MST_S_EV_COUNT);
		printf("underrun events: %u\n", n);
		for (uint32_t k = n > MST_EV_SLOTS ? n - MST_EV_SLOTS : 0; k < n; k++) {
			volatile uint8_t *e = s + MST_S_EVENTS + (k % MST_EV_SLOTS) * MST_EV_BYTES;
			uint32_t w0 = rd32(e), w2 = rd32(e + 8), w3 = rd32(e + 12);
			printf("  %u: frame %u line %u, %u lines, late %x of %x, waits %u / %u clocks, fetching %u (state %u)%s%s\n",
			       k, rd32(e + 4), MST_EV_LINE(w0), MST_EV_LINES(w0), MST_EV_LATE(w0), MST_EV_NEED(w0),
			       MST_EV_WAIT1(w2), MST_EV_WAIT2(w2), MST_EV_FETCH(w3), MST_EV_STATE(w3),
			       w3 & MST_EV_HALF ? ", half" : "", w3 & MST_EV_RAST ? ", rasterizer" : "");
		}
	}
}

/* raw table word i, little-endian */
static uint32_t raw32(const uint8_t *raw, int i)
{
	return raw[4 * i] | raw[4 * i + 1] << 8 | raw[4 * i + 2] << 16 | (uint32_t)raw[4 * i + 3] << 24;
}

/* write a descriptor under the sequence lock, seq with single 32-bit
 * stores (a byte-wise even seq could be seen half written) */
static void publish(struct mst_desc *d)
{
	volatile uint8_t *p = desc_page();
	uint8_t raw[MST_DESC_SIZE];
	uint32_t seq = rd32(p + MST_OFF_SEQ);
	seq = (seq | 1) + 1;              /* next even */
	wr32(p + MST_OFF_SEQ, seq - 1);   /* odd while writing */
	dmb();
	d->seq = seq - 1;
	mst_desc_pack(d, raw);
	for (int i = 0; i < (int)MST_DESC_SIZE / 4; i++)
		if (4 * i != MST_OFF_SEQ) wr32(p + 4 * i, raw32(raw, i));
	dmb();
	wr32(p + MST_OFF_SEQ, seq);
	dmb();
	d->seq = seq;
}

static void read_desc(struct mst_desc *d)
{
	volatile uint8_t *p = desc_page();
	uint8_t raw[MST_DESC_SIZE];
	for (int i = 0; i < (int)MST_DESC_SIZE; i += 4) {
		uint32_t w = rd32(p + i);
		raw[i] = (uint8_t)w; raw[i + 1] = (uint8_t)(w >> 8); raw[i + 2] = (uint8_t)(w >> 16); raw[i + 3] = (uint8_t)(w >> 24);
	}
	mst_desc_unpack(raw, d);
}

/* test images, in the tools' region */
#define VW 320
#define VH 240
#define V_Y  (MST_TEST_ADDR)
#define V_U  (MST_TEST_ADDR + 0x20000)
#define V_V  (MST_TEST_ADDR + 0x30000)
#define BGI  (MST_TEST_ADDR + 0x40000)
#define TEST_USED 0x80000u              /* setup writes below TEST + 0x80000 */

/* 1.5: the camera page, in the cores' DDR3 (cleared at the core's load) */
#define PAGE_ADDR   0x30000000u
#define PAGE_W      2400u
#define PAGE_H      1300u
#define PAGE_STRIDE (PAGE_W * 4)

/* 1.6: the carousel's sprite blocks (two, written in turn: the core reads
 * the block of the table in use every frame) and the logos, in the cores'
 * DDR3 after the page */
#define SPR_BLK     0x31000000u
#define SPR_BLK_N   2u
#define SPR_BLK_SZ  (MST_SPR_PAL_OFF + 4 * MST_SPR_PAL_SIZE)
#define LOGO_W      480u
#define LOGO_H      167u
#define LOGO_N      5u
#define LOGO_ADDR   (SPR_BLK + 0x10000u)
#define LOGO_SZ     0x14000u

static void bars(uint32_t x, uint32_t y, uint8_t *Y, uint8_t *U, uint8_t *V)
{
	/* 75 % colour bars (BT.601 limited) over a luma ramp at the bottom */
	static const uint8_t b[8][3] = { {180,128,128}, {162,44,142}, {131,156,44}, {112,72,58},
	                                 {84,184,198}, {65,100,212}, {35,212,114}, {16,128,128} };
	if (y >= VH * 3 / 4) { *Y = (uint8_t)(16 + x * 219 / (VW - 1)); *U = *V = 128; return; }
	const uint8_t *c = b[x * 8 / VW];
	*Y = c[0]; *U = c[1]; *V = c[2];
}

static void setup(unsigned vop, unsigned uiop, int above)
{
	uint8_t *y = map(V_Y, 0x40000);
	uint8_t *bg = map(BGI, 480 * 270 * 2);
	struct mst_desc d;

	for (uint32_t j = 0; j < VH; j++)
		for (uint32_t i = 0; i < VW; i++) {
			uint8_t Y, U, V;
			bars(i, j, &Y, &U, &V);
			y[j * VW + i] = Y;
			if (!(i & 1) && !(j & 1)) {
				y[0x20000 + (j / 2) * (VW / 2) + i / 2] = U;
				y[0x30000 + (j / 2) * (VW / 2) + i / 2] = V;
			}
		}
	for (uint32_t j = 0; j < 270; j++)
		for (uint32_t i = 0; i < 480; i++) {
			uint16_t r = (uint16_t)(i * 31 / 479), g = (uint16_t)(j * 63 / 269), b = (uint16_t)(((i ^ j) >> 3) & 31);
			uint16_t px = (uint16_t)(r << 11 | g << 5 | b);
			bg[2 * (j * 480 + i)] = (uint8_t)px;
			bg[2 * (j * 480 + i) + 1] = (uint8_t)(px >> 8);
		}
	dmb();

	memset(&d, 0, sizeof(d));
	d.flags = MST_FLAG_ENABLE | (above ? MST_FLAG_VIDEO_ABOVE_UI : 0);
	d.bg_color = 0x202040;
	d.ui.enable = 1; d.ui.follow_lfb = 1; d.ui.fmt = MST_FMT_XRGB8888; d.ui.opacity = uiop;
	d.bg.enable = 1; d.bg.fmt = MST_FMT_RGB565; d.bg.opacity = 255;
	d.bg.base = BGI; d.bg.stride = 960; d.bg.src_w = 480; d.bg.src_h = 270;
	d.bg.dst_w = 1920; d.bg.dst_h = 1080;
	mst_scale_nearest(480, 1920, &d.bg.step_x, &d.bg.offs_x);
	mst_scale_nearest(270, 1080, &d.bg.step_y, &d.bg.offs_y);
	d.video.enable = 1; d.video.opacity = vop;
	d.video.base_y = V_Y; d.video.base_u = V_U; d.video.base_v = V_V;
	d.video.stride_y = VW; d.video.stride_c = VW / 2; d.video.src_w = VW; d.video.src_h = VH;
	d.video.dst_x = 200; d.video.dst_y = 150; d.video.dst_w = 960; d.video.dst_h = 720;
	mst_scale_centered(VW, 960, &d.video.step_x, &d.video.offs_x);
	mst_scale_centered(VH, 720, &d.video.step_y, &d.video.offs_y);
	d.video.cstep_x = d.video.step_x / 2; d.video.coffs_x = d.video.offs_x / 2;
	d.video.cstep_y = d.video.step_y / 2; d.video.coffs_y = d.video.offs_y / 2 - 16384;
	d.video.csc = mst_csc_bt601_limited;
	publish(&d);
}

/* the page's background layer: the visible 1921x1081 window of the page
 * from (x, y), in 16.16 page pixels; base moves by whole pixels, the
 * offsets carry the fraction */
static void page_window(struct mst_desc *d, uint32_t x, uint32_t y)
{
	d->bg.base = PAGE_ADDR + (y >> 16) * PAGE_STRIDE + (x >> 16) * 4;
	d->bg.offs_x = (int32_t)(x & 0xFFFF);
	d->bg.offs_y = (int32_t)(y & 0xFFFF);
}

/* the core's ABI is at least 1.minor and its DDR3 clear is done */
static void need_core(const char *what, unsigned minor)
{
	volatile uint8_t *s = desc_page() + 0x100;
	uint32_t ver = rd32(s + MST_S_VERSION);
	if (ver >> 16 != 1 || (ver & 0xFFFF) < minor) {
		printf("%s: the core reports ABI %08x, 1.%u needed\n", what, ver, minor);
		exit(2);
	}
	if (!(rd32(s + MST_S_STATE) & MST_ST_DDR_CLEARED)) {
		printf("%s: the core is still clearing the DDR3 (state bit 11): try again\n", what);
		exit(2);
	}
}

static void draw_page(void)
{
	uint8_t *pg;

	/* a smooth gradient with a grid every 64 pixels and thin diagonals:
	 * the bilinear filtering shows on the lines while the camera moves */
	pg = map(PAGE_ADDR, PAGE_STRIDE * PAGE_H);
	for (uint32_t j = 0; j < PAGE_H; j++) {
		uint32_t row[PAGE_W];
		for (uint32_t i = 0; i < PAGE_W; i++) {
			uint32_t r = i * 255 / (PAGE_W - 1), g = j * 255 / (PAGE_H - 1), b = 255 - (r + g) / 2;
			if (!(i % 64) || !(j % 64)) r = g = b = 255;
			else if ((i + j) % 97 == 0) r = g = b = 0;
			row[i] = r << 16 | g << 8 | b;
		}
		memcpy(pg + j * PAGE_STRIDE, row, sizeof(row));
	}
	dmb();
	munmap(pg, PAGE_STRIDE * PAGE_H);
}

/* the table of the page under Main's framebuffer */
static void page_desc(struct mst_desc *d, unsigned uiop)
{
	memset(d, 0, sizeof(*d));
	d->flags = MST_FLAG_ENABLE;
	d->bg_color = 0x202040;
	d->ui.enable = 1; d->ui.follow_lfb = 1; d->ui.fmt = MST_FMT_ARGB8888; d->ui.opacity = uiop;
	d->bg.enable = 1; d->bg.fmt = MST_FMT_XRGB8888; d->bg.opacity = 255; d->bg.bilinear = 1;
	d->bg.stride = PAGE_STRIDE; d->bg.src_w = 1921; d->bg.src_h = 1081;
	d->bg.dst_w = 1920; d->bg.dst_h = 1080; d->bg.step_x = 0x10000; d->bg.step_y = 0x10000;
	page_window(d, 0x5E3C, 0x9C71);
}

static void page(unsigned uiop)
{
	struct mst_desc d;
	need_core("page", 5);
	draw_page();
	page_desc(&d, uiop);
	publish(&d);
}

/* the camera moves 0.3 pixels right and 0.1 down every frame, back at the
 * page's edges; the table follows the frame counter */
static int pan(unsigned seconds)
{
	volatile uint8_t *s = desc_page() + 0x100;
	struct mst_desc d;
	uint32_t x = 0, y = 0, u0 = rd32(s + MST_S_UNDERRUNS), f = rd32(s + MST_S_FRAME), n = 0;
	int32_t dx = 0x4CCC, dy = 0x1999;
	const uint32_t xmax = (PAGE_W - 1921) << 16, ymax = (PAGE_H - 1081) << 16;
	time_t end = time(NULL) + seconds;

	read_desc(&d);
	if (!d.bg.enable || !d.bg.bilinear || d.bg.stride != PAGE_STRIDE) {
		printf("pan: no page (mstctl page first)\n");
		return 2;
	}
	while (time(NULL) < end) {
		while (rd32(s + MST_S_FRAME) == f) usleep(1000);
		f = rd32(s + MST_S_FRAME);
		if ((int64_t)x + dx < 0 || (int64_t)x + dx > xmax) dx = -dx;
		if ((int64_t)y + dy < 0 || (int64_t)y + dy > ymax) dy = -dy;
		x += dx;
		y += dy;
		page_window(&d, x, y);
		publish(&d);
		n++;
	}
	printf("pan: %u tables in %u s, %u underrun lines\n", n, seconds, rd32(s + MST_S_UNDERRUNS) - u0);
	return 0;
}

/* 1.6: the logos: an ellipse with a soft edge, stripes inside. Index 0 -
 * 63: the edge (white, alpha 4 * index), 64 - 255: the logo's colours,
 * opaque; logo i takes palette i % 4 (palette p: a ramp of hue p) */
static void draw_logos(void)
{
	uint8_t *l = map(LOGO_ADDR, LOGO_N * LOGO_SZ);
	for (uint32_t i = 0; i < LOGO_N; i++)
		for (uint32_t y = 0; y < LOGO_H; y++)
			for (uint32_t x = 0; x < LOGO_W; x++) {
				int32_t dx = (int32_t)x - LOGO_W / 2, dy = (int32_t)y - LOGO_H / 2;
				/* ellipse distance in 1/64 of the radius */
				int64_t r = ((int64_t)dx * dx * 64 * 64) / ((LOGO_W / 2) * (LOGO_W / 2)) +
				            ((int64_t)dy * dy * 64 * 64) / ((LOGO_H / 2) * (LOGO_H / 2));
				uint32_t d = 0;
				while ((int64_t)(d + 1) * (d + 1) <= r) d++;
				uint8_t v = d >= 64 ? 0 : d >= 56 ? (uint8_t)((64 - d) * 8) : (uint8_t)(64 + ((x / 24 + y / 24 + i) % 3) * 60 + d);
				l[i * LOGO_SZ + y * LOGO_W + x] = v;
			}
	dmb();
	munmap(l, LOGO_N * LOGO_SZ);
}

static void draw_palettes(uint32_t blk)
{
	uint8_t *p = map(blk + MST_SPR_PAL_OFF, 4 * MST_SPR_PAL_SIZE);
	for (uint32_t k = 0; k < 4; k++)
		for (uint32_t e = 0; e < 256; e++) {
			uint32_t a, r, g, b;
			if (e < 64) {
				a = e * 4; r = g = b = 255;
			} else {
				uint32_t t = (e - 64) * 255 / 191;
				a = 255;
				r = k == 0 ? 255 : k == 1 ? t : k == 2 ? 255 - t : 64;
				g = k == 0 ? t : k == 1 ? 255 : k == 2 ? 64 : t;
				b = k == 0 ? 64 : k == 1 ? 255 - t : k == 2 ? 255 : 255;
			}
			uint32_t v = a << 24 | r << 16 | g << 8 | b;
			memcpy(p + k * MST_SPR_PAL_SIZE + 4 * e, &v, 4);
		}
	dmb();
	munmap(p, 4 * MST_SPR_PAL_SIZE);
}

/* the carousel at position c (16.16 logos, the centred one): logo i at
 * x = 960 + (i - c) * 520, scaled 0.8 * (1 + 0.2 * (1 - |i - c|)) and at
 * opacity 0x80 + 0x7F * (1 - |i - c|) when |i - c| < 1, as ES's carousel;
 * listed by increasing x, clipped at the screen's left edge */
static unsigned carousel_sprites(uint32_t blk, int32_t c)
{
	uint8_t *p = map(blk, MST_SPR_PAL_OFF);
	unsigned n = 0;
	memset(p, 0, MST_SPR_PAL_OFF);
	for (int32_t i = 0; i < (int32_t)LOGO_N; i++) {
		int64_t dist = (int64_t)i * 65536 - c;                     /* 16.16 */
		int64_t near = dist < 0 ? -dist : dist;
		int64_t f = near >= 65536 ? 0 : 65536 - near;              /* 1 - |d| */
		int64_t scale = (65536 + f / 5) * 4 / 5;                   /* 16.16 */
		int64_t w = (int64_t)LOGO_W * scale, h = (int64_t)LOGO_H * scale;   /* 16.16 */
		int64_t x = 960 * 65536 + dist * 520 - w / 2;              /* 16.16 */
		int64_t y = 540 * 65536 - h / 2;
		struct mst_sprite sp;
		memset(&sp, 0, sizeof(sp));
		sp.enable = 1; sp.fmt = MST_FMT_PAL8; sp.pal = (unsigned)i % 4; sp.bilinear = 1;
		sp.opacity = (unsigned)(0x80 + 0x7F * f / 65536);
		sp.base = LOGO_ADDR + (uint32_t)i * LOGO_SZ; sp.stride = LOGO_W; sp.src_w = LOGO_W; sp.src_h = LOGO_H;
		sp.step_x = sp.step_y = (uint32_t)(((int64_t)65536 * 65536) / scale);
		/* the source position of the first output pixel, at its centre */
		sp.offs_x = (int32_t)(((((x + 65535) & ~0xFFFFll) - x) * 65536 / scale) + sp.step_x / 2 - 32768);
		sp.offs_y = (int32_t)(((((y + 65535) & ~0xFFFFll) - y) * 65536 / scale) + sp.step_y / 2 - 32768);
		x = (x + 65535) >> 16;
		y = (y + 65535) >> 16;
		w = w >> 16;
		h = h >> 16;
		if (x + w <= 0 || x >= 1920) continue;
		if (x < 0) {
			sp.offs_x += (int32_t)(-x * (int64_t)sp.step_x);
			w += x;
			x = 0;
		}
		sp.dst_x = (uint32_t)x; sp.dst_y = (uint32_t)y; sp.dst_w = (uint32_t)w; sp.dst_h = (uint32_t)h;
		mst_sprite_pack(&sp, p + n * MST_SPR_SIZE);
		n++;
	}
	dmb();
	munmap(p, MST_SPR_PAL_OFF);
	return n;
}

static void sprites(unsigned uiop)
{
	struct mst_desc d;
	need_core("sprites", 6);
	draw_page();
	draw_logos();
	for (uint32_t k = 0; k < SPR_BLK_N; k++) draw_palettes(SPR_BLK + k * SPR_BLK_SZ);
	page_desc(&d, uiop);
	d.spr_list = SPR_BLK;
	d.spr_count = carousel_sprites(SPR_BLK, 2 * 65536);
	d.spr_npal = 4;
	publish(&d);
}

/* the carousel slides from logo 0 to logo 4 and back in 500 ms steps
 * (one move a second, cubic ease-out as ES's camera), the page's camera
 * with it; each frame's sprites go in the block the core is not reading */
static int carousel(unsigned seconds)
{
	volatile uint8_t *s = desc_page() + 0x100;
	struct mst_desc d;
	uint32_t u0 = rd32(s + MST_S_UNDERRUNS), f = rd32(s + MST_S_FRAME), n = 0, blk = 0;
	time_t end = time(NULL) + seconds;
	int32_t from = 2 * 65536, to = 3 * 65536, dir = 1;
	uint32_t t = 0;

	read_desc(&d);
	if (!d.spr_count || d.spr_list < SPR_BLK || d.spr_list >= SPR_BLK + SPR_BLK_N * SPR_BLK_SZ) {
		printf("carousel: no carousel (mstctl sprites first)\n");
		return 2;
	}
	blk = (d.spr_list - SPR_BLK) / SPR_BLK_SZ;
	while (time(NULL) < end) {
		/* the core uses the last table: the other block is free */
		while (rd32(s + MST_S_FRAME) == f || rd32(s + MST_S_SEQ) != d.seq) usleep(1000);
		f = rd32(s + MST_S_FRAME);
		t++;
		if (t >= 60) {                       /* a move a second */
			t = 0;
			from = to;
			if (to + dir * 65536 > 4 * 65536 || to + dir * 65536 < 0) dir = -dir;
			to += dir * 65536;
		}
		{
			int64_t u = t >= 30 ? 65536 : (int64_t)t * 65536 / 30;   /* 500 ms */
			int64_t e = 65536 - (65536 - u) * (65536 - u) / 65536 * (65536 - u) / 65536;   /* ease-out */
			int32_t c = (int32_t)(from + (to - from) * e / 65536);
			blk ^= 1;
			d.spr_list = SPR_BLK + blk * SPR_BLK_SZ;
			d.spr_count = carousel_sprites(d.spr_list, c);
			page_window(&d, (uint32_t)((int64_t)c * (PAGE_W - 1921) / 4), 0x9C71);   /* 16.16: logo 4 at the page's right end */
		}
		publish(&d);
		n++;
	}
	printf("carousel: %u tables in %u s, %u underrun lines\n", n, seconds, rd32(s + MST_S_UNDERRUNS) - u0);
	return 0;
}

/* local copies of the DDR regions the model reads */
struct region { uint32_t addr, size; uint8_t *data; };
static struct region regions[6];

static void snap(int i, uint32_t addr, uint32_t size)
{
	uint8_t *m = map(addr, size);
	regions[i].addr = addr;
	regions[i].size = size;
	regions[i].data = malloc(size);
	if (!regions[i].data) { fprintf(stderr, "out of memory (%u bytes)\n", size); exit(1); }
	memcpy(regions[i].data, m, size);
	munmap(m, size);
}

static uint8_t model_rd(void *ctx, uint32_t a)
{
	(void)ctx;
	for (int i = 0; i < 6; i++)
		if (regions[i].data && a >= regions[i].addr && a - regions[i].addr < regions[i].size)
			return regions[i].data[a - regions[i].addr];
	return 0;
}

static int sysfs_mode(uint32_t *w, uint32_t *h, uint32_t *stride)
{
	unsigned f, rb;
	FILE *fp = fopen("/sys/module/MiSTer_fb/parameters/mode", "r");
	if (!fp) return 0;
	int n = fscanf(fp, "%u %u %u %u %u", &f, &rb, w, h, stride);
	fclose(fp);
	return n == 5;
}

static int verify(void)
{
	volatile uint8_t *st = desc_page() + 0x100;
	struct mst_frame f;
	struct mst_config cfg;
	uint32_t sw, sh, stride, lw = rd32(st + MST_S_LFB_SIZE) & 0xFFFF, lh = rd32(st + MST_S_LFB_SIZE) >> 16;
	uint32_t ver = rd32(st + MST_S_VERSION);
	uint8_t *ref;
	uint32_t want, got[3];

	if (!core_has(ver, 1)) {
		/* 1.0 cores computed another checksum (rotate-xor) */
		printf("verify: the core reports ABI version %08x, this tool %08x: checksums not comparable\n",
		       ver, MST_VERSION);
		return 2;
	}
	memset(&f, 0, sizeof(f));
	f.out_w = rd32(st + MST_S_OUT_SIZE) & 0xFFFF;
	f.out_h = rd32(st + MST_S_OUT_SIZE) >> 16;
	/* sizes from DDR: the core's 12-bit fields, a status block of the
	 * right version but bogus sizes must not overrun the buffers */
	if (!f.out_w || !f.out_h || f.out_w > MST_MAX_OUT_W || f.out_h > MST_MAX_OUT_H || lw > 4095 || lh > 4095) {
		printf("verify: implausible sizes in the status block (output %ux%u, framebuffer %ux%u)\n", f.out_w, f.out_h,
		       lw, lh);
		return 2;
	}
	f.fb_shown = (rd32(st + MST_S_STATE) & MST_ST_FB_SHOWN) != 0;
	f.lfb.en = (rd32(st + MST_S_STATE) & MST_ST_LFB_EN) != 0;
	f.lfb.fmt = 0x16;
	f.lfb.base = LFB_ADDR;
	f.lfb.width = lw;
	f.lfb.height = lh;
	f.lfb.stride = lw * 4;
	if (sysfs_mode(&sw, &sh, &stride) && sw == lw && sh == lh) f.lfb.stride = stride;
	{
		/* Main's window: the largest integer scale, centred */
		uint32_t k = 1;
		while (lw && lh && lw * (k + 1) <= f.out_w && lh * (k + 1) <= f.out_h) k++;
		f.lfb.hmin = (f.out_w - lw * k) / 2; f.lfb.hmax = f.lfb.hmin + lw * k - 1;
		f.lfb.vmin = (f.out_h - lh * k) / 2; f.lfb.vmax = f.lfb.vmin + lh * k - 1;
	}
	f.rd = model_rd;

	snap(0, MST_DESC_ADDR, 4096);
	snap(1, MST_TEST_ADDR, TEST_USED);
	snap(2, LFB_ADDR, (uint32_t)((size_t)lw * lh * 4 + 4096));
	if (ver >> 16 == 1 && (ver & 0xFFFF) >= 5)
		snap(3, PAGE_ADDR, PAGE_STRIDE * PAGE_H);   /* mstctl page's */
	if (ver >> 16 == 1 && (ver & 0xFFFF) >= 6) {
		snap(4, SPR_BLK, SPR_BLK_N * SPR_BLK_SZ);   /* mstctl sprites' */
		snap(5, LOGO_ADDR, LOGO_N * LOGO_SZ);
	}
	mst_ref_config(&f, NULL, &cfg);
	if (cfg.noise) {
		printf("verify: the base is the scaler's picture (Main's framebuffer off): not checkable\n");
		return 2;
	}
	if (cfg.layer[0].enable && cfg.layer[0].opacity)
		printf("verify: the UI layer is visible; MiSTerStation must not draw meanwhile\n");
	ref = malloc((size_t)f.out_w * f.out_h * 3);
	if (!ref) { fprintf(stderr, "out of memory\n"); return 1; }
	mst_ref_compose(&f, &cfg, ref);
	want = mst_frame_checksum(ref, f.out_w, f.out_h);
	for (int i = 0; i < 3; i++) {
		usleep(50000);
		got[i] = rd32(st + MST_S_CHECKSUM);
	}
	printf("verify: %ux%u, desc_mode %d state %02x: model %08x, core %08x %08x %08x: %s\n", f.out_w, f.out_h,
	       cfg.desc_mode, cfg.state, want, got[0], got[1], got[2],
	       (got[0] == want && got[1] == want && got[2] == want) ? "MATCH" : "DIFFERENT");
	return got[2] == want ? 0 : 1;
}

/* the DDR3 range the core clears at its load: count what is not zero
 * (read only, 16 MiB at a time; about 3 s at /dev/mem's 159 MB/s) */
static int cleared(void)
{
	const uint32_t chunk = 0x01000000u;
	uint64_t nonzero = 0;
	uint32_t shown = 0;
	for (uint32_t a = MST_CLEAR_ADDR; a - MST_CLEAR_ADDR < MST_CLEAR_SIZE; a += chunk) {
		const volatile uint8_t *p = map(a, chunk);
		for (uint32_t i = 0; i < chunk; i += 4) {
			uint32_t v = rd32(p + i);
			if (!v) continue;
			if (shown++ < 8) printf("cleared: %08x at %08x\n", v, a + i);
			nonzero++;
		}
		munmap((void *)(uintptr_t)p, chunk);
	}
	printf("cleared: %llu non-zero words in %08x - %08x\n", (unsigned long long)nonzero, MST_CLEAR_ADDR,
	       MST_CLEAR_ADDR + MST_CLEAR_SIZE - 1);
	return nonzero ? 1 : 0;
}

int main(int argc, char **argv)
{
	if (argc < 2) { fprintf(stderr, "usage: see the source\n"); return 2; }
	if (!strcmp(argv[1], "status")) status();
	else if (!strcmp(argv[1], "clear")) { volatile uint8_t *p = desc_page(); for (int i = 0; i < 0x128; i += 4) wr32(p + i, 0); dmb(); }
	else if (!strcmp(argv[1], "setup") && argc >= 4) setup(atoi(argv[2]), atoi(argv[3]), argc > 4);
	else if (!strcmp(argv[1], "opacity") && argc >= 4) {
		struct mst_desc d;
		read_desc(&d);
		d.video.opacity = atoi(argv[2]);
		d.ui.opacity = atoi(argv[3]);
		publish(&d);
	}
	else if (!strcmp(argv[1], "enable") && argc >= 5) {
		/* mstctl enable UI BG VIDEO (0 / 1 each) */
		struct mst_desc d;
		read_desc(&d);
		d.ui.enable = atoi(argv[2]);
		d.bg.enable = atoi(argv[3]);
		d.video.enable = atoi(argv[4]);
		publish(&d);
	}
	else if (!strcmp(argv[1], "verify")) return verify();
	else if (!strcmp(argv[1], "cleared")) return cleared();
	else if (!strcmp(argv[1], "page") && argc >= 3) page(atoi(argv[2]));
	else if (!strcmp(argv[1], "pan") && argc >= 3) return pan(atoi(argv[2]));
	else if (!strcmp(argv[1], "sprites") && argc >= 3) sprites(atoi(argv[2]));
	else if (!strcmp(argv[1], "carousel") && argc >= 3) return carousel(atoi(argv[2]));
	else if (!strcmp(argv[1], "check")) {
		/* are the test layers still what setup wrote? */
		uint8_t *y = map(V_Y, 0x40000);
		uint8_t *bg = map(BGI, 480 * 270 * 2);
		long bad = 0;
		for (uint32_t j = 0; j < 270; j++)
			for (uint32_t i = 0; i < 480; i++) {
				uint16_t r = (uint16_t)(i * 31 / 479), g = (uint16_t)(j * 63 / 269), b = (uint16_t)(((i ^ j) >> 3) & 31);
				uint16_t px = (uint16_t)(r << 11 | g << 5 | b);
				if ((bg[2 * (j * 480 + i)] | bg[2 * (j * 480 + i) + 1] << 8) != px) bad++;
			}
		printf("background: %ld bad pixels\n", bad);
		bad = 0;
		for (uint32_t j = 0; j < VH; j++)
			for (uint32_t i = 0; i < VW; i++) {
				uint8_t Y, U, V;
				bars(i, j, &Y, &U, &V);
				if (y[j * VW + i] != Y) bad++;
			}
		printf("video luma: %ld bad pixels\n", bad);
	}
	else if (!strcmp(argv[1], "wipe")) {
		uint8_t *a = map(MST_TEST_ADDR, TEST_USED);
		memset(a, 0, TEST_USED); dmb();
	}
	else { fprintf(stderr, "unknown command\n"); return 2; }
	return 0;
}
