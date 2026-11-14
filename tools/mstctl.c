/* SPDX-License-Identifier: GPL-2.0-or-later
 *
 * MiSTerStation menu core: board test tool. Writes test layers and the
 * descriptor through /dev/mem, reads the status block, and checks the
 * composed picture that the scaler stored (its buffer at 0x20000000, what
 * Main's screenshots read) against the reference model.
 *
 *   mstctl status
 *   mstctl clear                       zero the descriptor and the status block
 *   mstctl setup VOP UIOP [above]      test layers: colour bars video (I420
 *                                      320x240, x3 at 200,150), RGB565
 *                                      background (480x270, x4), UI = Main's
 *                                      framebuffer, opaque, opacity UIOP
 *   mstctl opacity VOP UIOP            change the opacities (sequence lock)
 *   mstctl verify                      compare the scaler's frame with the model
 *   mstctl grab FILE.ppm               save the scaler's frame
 *   mstctl wipe                        zero the free regions used by setup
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

#define SCALER_ADDR 0x20000000u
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

static uint32_t rd32(const volatile uint8_t *p) { return p[0] | p[1] << 8 | p[2] << 16 | (uint32_t)p[3] << 24; }

static void dmb(void) { __sync_synchronize(); }

static volatile uint8_t *desc_page(void) { return map(MST_DESC_ADDR, 4096); }

static void status(void)
{
	volatile uint8_t *d = desc_page();
	volatile uint8_t *s = d + 0x100;
	printf("magic %08x version %08x frame %u seq %u state %02x underruns %u out %ux%u lfb %ux%u\n",
	       rd32(s + MST_S_MAGIC), rd32(s + MST_S_VERSION), rd32(s + MST_S_FRAME), rd32(s + MST_S_SEQ),
	       rd32(s + MST_S_STATE), rd32(s + MST_S_UNDERRUNS), rd32(s + MST_S_OUT_SIZE) & 0xFFFF,
	       rd32(s + MST_S_OUT_SIZE) >> 16, rd32(s + MST_S_LFB_SIZE) & 0xFFFF, rd32(s + MST_S_LFB_SIZE) >> 16);
}

/* write a descriptor under the sequence lock */
static void publish(struct mst_desc *d)
{
	volatile uint8_t *p = desc_page();
	uint8_t raw[MST_DESC_SIZE];
	uint32_t seq = rd32(p + MST_OFF_SEQ);
	seq = (seq | 1) + 1;              /* next even */
	d->seq = seq - 1;                 /* odd while writing */
	mst_desc_pack(d, raw);
	for (int i = 8; i < 12; i++) p[i] = raw[i];
	dmb();
	for (int i = 0; i < (int)MST_DESC_SIZE; i++) if (i < 8 || i >= 12) p[i] = raw[i];
	dmb();
	d->seq = seq;
	mst_desc_pack(d, raw);
	for (int i = 8; i < 12; i++) p[i] = raw[i];
	dmb();
}

static void read_desc(struct mst_desc *d)
{
	volatile uint8_t *p = desc_page();
	uint8_t raw[MST_DESC_SIZE];
	for (int i = 0; i < (int)MST_DESC_SIZE; i++) raw[i] = p[i];
	mst_desc_unpack(raw, d);
}

/* test images */
#define VW 320
#define VH 240
#define V_Y  (MST_BUF1_ADDR)
#define V_U  (MST_BUF1_ADDR + 0x20000)
#define V_V  (MST_BUF1_ADDR + 0x30000)
#define BGI  (MST_BUF0_ADDR)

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

/* local copies of the DDR regions the model reads */
struct region { uint32_t addr, size; uint8_t *data; };
static struct region regions[4];

static void snap(int i, uint32_t addr, uint32_t size)
{
	uint8_t *m = map(addr, size);
	regions[i].addr = addr;
	regions[i].size = size;
	regions[i].data = malloc(size);
	memcpy(regions[i].data, m, size);
	munmap(m, size);
}

static uint8_t model_rd(void *ctx, uint32_t a)
{
	(void)ctx;
	for (int i = 0; i < 4; i++)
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

static uint8_t *scaler_frame(uint32_t *w, uint32_t *h)
{
	uint8_t *s = map(SCALER_ADDR, MST_MAX_OUT_W * MST_MAX_OUT_H * 3 + 4096);
	uint32_t hdr = s[2] << 8 | s[3], line = s[10] << 8 | s[11];
	uint8_t *out;
	*w = s[6] << 8 | s[7];
	*h = s[8] << 8 | s[9];
	if (s[0] != 1 || s[1] != 1 || *w > MST_MAX_OUT_W || *h > MST_MAX_OUT_H) {
		printf("scaler header %02x %02x: not a 24 bpp frame\n", s[0], s[1]);
		exit(1);
	}
	out = malloc(*w * *h * 3);
	for (uint32_t y = 0; y < *h; y++) memcpy(out + y * *w * 3, s + hdr + y * line, *w * 3);
	return out;
}

static int verify(void)
{
	volatile uint8_t *st = desc_page() + 0x100;
	struct mst_frame f;
	struct mst_config cfg;
	uint32_t w, h, sw, sh, stride, lw = rd32(st + MST_S_LFB_SIZE) & 0xFFFF, lh = rd32(st + MST_S_LFB_SIZE) >> 16;
	uint8_t *got, *ref;
	long bad = 0, ui_px = 0;

	memset(&f, 0, sizeof(f));
	f.out_w = rd32(st + MST_S_OUT_SIZE) & 0xFFFF;
	f.out_h = rd32(st + MST_S_OUT_SIZE) >> 16;
	f.fb_shown = (rd32(st + MST_S_STATE) & MST_ST_FB_SHOWN) != 0;
	f.lfb.en = (rd32(st + MST_S_STATE) & MST_ST_LFB_EN) != 0;
	f.lfb.fmt = 0x16;
	f.lfb.base = LFB_ADDR;
	f.lfb.width = lw;
	f.lfb.height = lh;
	f.lfb.stride = lw * 4;
	if (sysfs_mode(&sw, &sh, &stride) && sw == lw && sh == lh) f.lfb.stride = stride;
	/* Main's window: the console fills the output; fb_cmd1 sizes are scaled
	 * by the largest integer and centred */
	{
		uint32_t k = 1;
		while (lw && lh && lw * (k + 1) <= f.out_w && lh * (k + 1) <= f.out_h) k++;
		f.lfb.hmin = (f.out_w - lw * k) / 2; f.lfb.hmax = f.lfb.hmin + lw * k - 1;
		f.lfb.vmin = (f.out_h - lh * k) / 2; f.lfb.vmax = f.lfb.vmin + lh * k - 1;
	}
	f.rd = model_rd;

	snap(0, MST_DESC_ADDR, 4096);
	snap(1, MST_BUF0_ADDR & ~0xFFFu, 0x100000);
	snap(2, MST_BUF1_ADDR, 0x40000);
	snap(3, LFB_ADDR, lw * lh * 4 + 4096);
	mst_ref_config(&f, NULL, &cfg);
	ref = malloc(f.out_w * f.out_h * 3);
	mst_ref_compose(&f, &cfg, ref);
	got = scaler_frame(&w, &h);
	if (w != f.out_w || h != f.out_h) printf("scaler frame %ux%u, core output %ux%u\n", w, h, f.out_w, f.out_h);

	for (uint32_t y = 0; y < h && y < f.out_h; y++)
		for (uint32_t x = 0; x < w && x < f.out_w; x++) {
			const uint8_t *g = got + 3 * (y * w + x), *e = ref + 3 * (y * f.out_w + x);
			int in_ui = cfg.layer[0].enable && cfg.layer[0].opacity &&
			            x >= cfg.layer[0].dst_x && x < cfg.layer[0].dst_x + cfg.layer[0].dst_w &&
			            y >= cfg.layer[0].dst_y && y < cfg.layer[0].dst_y + cfg.layer[0].dst_h;
			if (memcmp(g, e, 3)) {
				if (in_ui) { ui_px++; continue; }  /* the UI may have changed since */
				if (bad < 8) printf("pixel %u,%u: scaler %02x%02x%02x model %02x%02x%02x\n", x, y, g[0], g[1], g[2], e[0], e[1], e[2]);
				bad++;
			}
		}
	printf("verify: desc_mode %d state %02x, %ld mismatches outside the UI, %ld differing UI pixels\n",
	       cfg.desc_mode, cfg.state, bad, ui_px);
	return bad ? 1 : 0;
}

static void grab(const char *file)
{
	uint32_t w, h;
	uint8_t *p = scaler_frame(&w, &h);
	FILE *fp = fopen(file, "wb");
	if (!fp) { perror(file); exit(1); }
	fprintf(fp, "P6\n%u %u\n255\n", w, h);
	fwrite(p, 3, (size_t)w * h, fp);
	fclose(fp);
	printf("%s: %ux%u\n", file, w, h);
}

int main(int argc, char **argv)
{
	if (argc < 2) { fprintf(stderr, "usage: see the source\n"); return 2; }
	if (!strcmp(argv[1], "status")) status();
	else if (!strcmp(argv[1], "clear")) { volatile uint8_t *p = desc_page(); for (int i = 0; i < 0x120; i++) p[i] = 0; dmb(); }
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
	else if (!strcmp(argv[1], "grab") && argc >= 3) grab(argv[2]);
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
		uint8_t *a = map(MST_BUF0_ADDR, 0x100000), *b = map(MST_BUF1_ADDR, 0x40000);
		memset(a, 0, 0x100000); memset(b, 0, 0x40000); dmb();
	}
	else { fprintf(stderr, "unknown command\n"); return 2; }
	return 0;
}
