/* SPDX-License-Identifier: GPL-2.0-or-later
 *
 * MiSTerStation menu core: board tool of the rasterizer's prototype (ABI
 * 1.7-draft, P0; docs/rasterizer.md). Writes one of the model's synthetic
 * scenes (textures, command list) through /dev/mem, has the core draw it
 * into the 960x540 test page, times it, and checks the CRC the core
 * computes against the model's (model/mst_raster.c, run on the ARM over a
 * copy of the scene in RAM).
 *
 *   mstraster scenes                    the scenes' names
 *   mstraster status                    the rasterizer's status block, the
 *                                       compositor's underruns
 *   mstraster show                      the compositor shows the test page
 *                                       (the UI layer, scaled to the output)
 *   mstraster hide                      the descriptor's ENABLE cleared
 *   mstraster save FILE, restore FILE   the descriptor table to a file and
 *                                       back (a later sequence)
 *   mstraster run SCENE [FRAMES [SEED]] draw the scene FRAMES times (1),
 *                                       each frame's CRC against the model's,
 *                                       the times
 *   mstraster load SCENE SECONDS        memcpy on the ARM alone, then while
 *                                       the core draws the scene frame after
 *                                       frame: both rates, the underruns
 *   mstraster memcpy SECONDS            the ARM's memcpy rate alone
 *   mstraster flipload SCENE SECONDS [DELAY_US]
 *                                       MiSTerStation's overlapped frames: the
 *                                       scene drawn into one of two half-size
 *                                       pages (in MiSTerStation's UI pages:
 *                                       paused, its pages overwritten) while
 *                                       the other is shown, the shown page
 *                                       switched at each frame and the next
 *                                       frame kicked once the core applied the
 *                                       table (DELAY_US after it): the frames,
 *                                       the underruns (MST_LOAD=upload: the
 *                                       uploads beside, as for `load`;
 *                                       MST_VIDEO=1: a 1920x1080 video plane
 *                                       shown under the page)
 *   mstraster upload SECONDS CHUNK GAP  uncached writes through /dev/mem as
 *                                       MiSTerStation uploads its textures
 *                                       (64-byte NEON copies), CHUNK bytes at
 *                                       a time, GAP microseconds between two
 *                                       chunks: the rate, the underruns
 *
 * MST_PACE=n (environment) sets the frames' rate cap (the control block's
 * flags[15:8], MST_RC_PACE: 4,267 / n MB/s a port). MST_LOAD=upload: `load`
 * runs uploads through /dev/mem beside the core (MST_UP_CHUNK bytes, then
 * MST_UP_GAP microseconds; past the scene's textures) instead of memcpy.
 *
 * The page lies in the tools' region (MST_TEST_ADDR), the list at the
 * start of BUF0, the textures in the cores' DDR3 (0x38000000): stop
 * MiSTerStation first (misterstation.sh --stop), it writes the descriptor.
 *
 * Copyright (C) 2026 MiSTerStation contributors
 */
#define _GNU_SOURCE
#include <fcntl.h>
#include <pthread.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>
#include "mst_ref.h"
#include "mst_raster.h"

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

static uint32_t rd32(const volatile uint8_t *p) { return *(const volatile uint32_t *)(const volatile void *)p; }
static void wr32(volatile uint8_t *p, uint32_t v) { *(volatile uint32_t *)(volatile void *)p = v; }
static void dmb(void) { __sync_synchronize(); }

static double now(void)
{
	struct timespec t;
	clock_gettime(CLOCK_MONOTONIC, &t);
	return t.tv_sec + t.tv_nsec * 1e-9;
}

static void nap_us(long us)
{
	struct timespec t = { 0, us * 1000 };
	nanosleep(&t, NULL);
}

static volatile uint8_t *page4k;   /* the descriptor's page */

static volatile uint8_t *dpage(void)
{
	if (!page4k) page4k = map(MST_DESC_ADDR, 4096);
	return page4k;
}

/* ---- the scene's copy in RAM -------------------------------------------- */

#define LIST_N   0x4000u
#define PAGE_N   (960u * 540u * 4u)

static uint8_t *m_list, *m_tex, *m_page, *m_exp;
static uint32_t tex_used;

static uint8_t *mirror(uint32_t a)
{
	if (a - MST_SC_LIST < LIST_N) return m_list + (a - MST_SC_LIST);
	if (a - MST_SC_TEX < MST_SC_TEX_SIZE) return m_tex + (a - MST_SC_TEX);
	if (a - MST_SC_PAGE < MST_TEST_SIZE) return m_page + (a - MST_SC_PAGE);
	fprintf(stderr, "address %08x outside the scene's regions\n", a);
	exit(1);
}

static uint32_t m_rd(void *ctx, uint32_t a) { uint32_t v; (void)ctx; memcpy(&v, mirror(a), 4); return v; }
static void m_wr(void *ctx, uint32_t a, uint32_t v)
{
	(void)ctx;
	memcpy(mirror(a), &v, 4);
	if (a - MST_SC_TEX < MST_SC_TEX_SIZE && a - MST_SC_TEX + 4 > tex_used) tex_used = a - MST_SC_TEX + 4;
}
/* the model's page goes to m_exp */
static void e_wr(void *ctx, uint32_t a, uint32_t v) { (void)ctx; memcpy(m_exp + (a - MST_SC_PAGE), &v, 4); }

static int scene_of(const char *s)
{
	for (int i = 0; i < MST_SC_COUNT; i++)
		if (!strcmp(s, mst_rscene_name(i))) return i;
	fprintf(stderr, "no scene %s (mstraster scenes)\n", s);
	exit(2);
}

/* builds the scene in RAM, the model's page, and copies the textures and
 * the list to DDR */
static void prepare(int scene, uint32_t seed, struct mst_rctl *c, struct mst_rstat *st)
{
	double t0, t1, t2;
	m_list = calloc(1, LIST_N);
	m_tex = calloc(1, MST_SC_TEX_SIZE);
	m_page = calloc(1, MST_TEST_SIZE);
	m_exp = calloc(1, MST_TEST_SIZE);
	if (!m_list || !m_tex || !m_page || !m_exp) { fprintf(stderr, "out of memory\n"); exit(1); }
	tex_used = 0;
	t0 = now();
	mst_rscene_build(scene, seed, m_wr, NULL, c);
	if (getenv("MST_PACE"))
		c->flags = MST_RC_PACE(atoi(getenv("MST_PACE")));
	t1 = now();
	mst_raster_draw(c, m_rd, e_wr, NULL, st);
	t2 = now();
	printf("scene %s (pace %u): %u quads, %u layer-pixels, textures %.1f MB; built in %.0f ms, the model drew it on the ARM in %.0f ms, crc %08x\n",
	       mst_rscene_name(scene), MST_RC_PACE_OF(c->flags), st->quads, st->pixels, tex_used / 1e6, (t1 - t0) * 1e3, (t2 - t1) * 1e3, st->crc);
	{
		/* (a scene without textures, solid: no texture mapping) */
		uint32_t tn = (tex_used + 4095) & ~4095u;
		uint8_t *l = map(MST_SC_LIST, LIST_N);
		uint8_t *t = tn ? map(MST_SC_TEX, tn) : NULL;
		double u0 = now();
		memcpy(l, m_list, c->count * MST_RQ_SIZE);
		if (t) memcpy(t, m_tex, tex_used);
		dmb();
		printf("uploaded %.1f MB in %.0f ms\n", (c->count * MST_RQ_SIZE + tex_used) / 1e6, (now() - u0) * 1e3);
		munmap(l, LIST_N);
		if (t) munmap(t, tn);
	}
}

/* ---- the control block and the status ------------------------------------ */

static uint32_t rs(uint32_t off) { return rd32(dpage() + 0x180 + off); }

static void kick(struct mst_rctl *c)
{
	volatile uint8_t *p = dpage() + 0x400;
	uint8_t raw[MST_RC_SIZE];
	mst_rctl_pack(c, raw);
	for (uint32_t i = 4; i < MST_RC_SIZE; i += 4)
		wr32(p + i, raw[i] | raw[i + 1] << 8 | raw[i + 2] << 16 | (uint32_t)raw[i + 3] << 24);
	dmb();
	wr32(p + MST_RC_SEQ, c->seq);
	dmb();
}

/* waits for the core to report seq; returns the wall time, or -1 */
static double wait_seq(uint32_t seq, double t0)
{
	while (rs(MST_RS_SEQ) != seq) {
		if (now() - t0 > 3.0) return -1;
		nap_us(20);
	}
	return now() - t0;
}

static uint32_t underruns(void) { return rd32(dpage() + 0x100 + MST_S_UNDERRUNS); }

static void status(void)
{
	printf("raster: magic %08x version %08x seq %u state %08x quads %u busy %u (%.2f ms) wait %u starve %u bandwait %u "
	       "crc %08x pixels %u rd %u wr %u frames %u\n",
	       rs(0), rs(MST_RS_VERSION), rs(MST_RS_SEQ), rs(MST_RS_STATE), rs(MST_RS_QUADS), rs(MST_RS_BUSY),
	       rs(MST_RS_BUSY) / 133333.3, rs(MST_RS_WAIT), rs(MST_RS_STARVE), rs(MST_RS_BANDWAIT), rs(MST_RS_CRC),
	       rs(MST_RS_PIXELS), rs(MST_RS_RD_BEATS), rs(MST_RS_WR_BEATS), rs(MST_RS_FRAMES));
	printf("compositor: version %08x frame %u state %04x underruns %u out %ux%u\n", rd32(dpage() + 0x104),
	       rd32(dpage() + 0x108), rd32(dpage() + 0x110), underruns(), rd32(dpage() + 0x118) & 0xFFFF,
	       rd32(dpage() + 0x118) >> 16);
}

/* ---- the compositor shows the page ------------------------------------- */

static void publish(struct mst_desc *d);

/* the half-size test page at `base` shown (scaled to the output); returns
 * the table's sequence */
static uint32_t show_base(uint32_t base)
{
	struct mst_desc d;
	uint32_t ow = rd32(dpage() + 0x118) & 0xFFFF, oh = rd32(dpage() + 0x118) >> 16;
	memset(&d, 0, sizeof d);
	d.flags = MST_FLAG_ENABLE;
	d.ui.enable = 1;
	d.ui.fmt = MST_FMT_XRGB8888;
	d.ui.opacity = 255;
	d.ui.base = base;
	d.ui.stride = 960 * 4;
	d.ui.src_w = 960; d.ui.src_h = 540;
	d.ui.dst_w = ow; d.ui.dst_h = oh;
	mst_scale_nearest(960, ow, &d.ui.step_x, &d.ui.offs_x);
	mst_scale_nearest(540, oh, &d.ui.step_y, &d.ui.offs_y);
	if (getenv("MST_VIDEO")) {
		/* a 1920x1080 I420 video plane under the UI, full screen, as
		 * MiSTerStation's video layer reads it (contents: whatever lies
		 * past the scene's textures) */
		const uint32_t y = MST_SC_TEX + 0x3000000u, vw = 1920, vh = 1080;
		d.video.enable = 1; d.video.opacity = 255;
		d.video.base_y = y; d.video.base_u = y + vw * vh; d.video.base_v = y + vw * vh + vw * vh / 4;
		d.video.stride_y = vw; d.video.stride_c = vw / 2; d.video.src_w = vw; d.video.src_h = vh;
		d.video.dst_x = 0; d.video.dst_y = 0; d.video.dst_w = ow; d.video.dst_h = oh;
		mst_scale_centered(vw, ow, &d.video.step_x, &d.video.offs_x);
		mst_scale_centered(vh, oh, &d.video.step_y, &d.video.offs_y);
		d.video.cstep_x = d.video.step_x / 2; d.video.coffs_x = d.video.offs_x / 2;
		d.video.cstep_y = d.video.step_y / 2; d.video.coffs_y = d.video.offs_y / 2 - 16384;
		d.video.csc = mst_csc_bt601_limited;
		d.ui.opacity = 128;
	}
	publish(&d);
	return d.seq + 1;
}

static void publish(struct mst_desc *d)
{
	volatile uint8_t *p = dpage();
	uint8_t raw[MST_DESC_SIZE];
	uint32_t seq = rd32(p + MST_OFF_SEQ);
	seq = (seq | 1) + 1;
	wr32(p + MST_OFF_SEQ, seq - 1);
	dmb();
	d->seq = seq - 1;
	mst_desc_pack(d, raw);
	for (int i = 0; i < (int)MST_DESC_SIZE / 4; i++)
		if (4 * i != MST_OFF_SEQ)
			wr32(p + 4 * i, raw[4 * i] | raw[4 * i + 1] << 8 | raw[4 * i + 2] << 16 | (uint32_t)raw[4 * i + 3] << 24);
	dmb();
	wr32(p + MST_OFF_SEQ, seq);
	dmb();
}

static void show(int on)
{
	struct mst_desc d;
	uint32_t ow = rd32(dpage() + 0x118) & 0xFFFF, oh = rd32(dpage() + 0x118) >> 16;
	memset(&d, 0, sizeof d);
	if (on) {
		d.flags = MST_FLAG_ENABLE;
		d.ui.enable = 1;
		d.ui.fmt = MST_FMT_XRGB8888;
		d.ui.opacity = 255;
		d.ui.base = MST_SC_PAGE;
		d.ui.stride = 960 * 4;
		d.ui.src_w = 960; d.ui.src_h = 540;
		d.ui.dst_w = ow; d.ui.dst_h = oh;
		mst_scale_nearest(960, ow, &d.ui.step_x, &d.ui.offs_x);
		mst_scale_nearest(540, oh, &d.ui.step_y, &d.ui.offs_y);
	}
	publish(&d);
	printf("%s (output %ux%u)\n", on ? "the compositor shows the test page" : "descriptor disabled", ow, oh);
}

/* ---- memcpy on the ARM ---------------------------------------------------- */

#define MC_N (8u << 20)
static volatile int mc_stop;
static double mc_bytes;

static void *memcpy_thread(void *arg)
{
	uint8_t *a = malloc(MC_N), *b = malloc(MC_N);
	(void)arg;
	memset(a, 1, MC_N);
	memset(b, 2, MC_N);
	mc_bytes = 0;
	while (!mc_stop) {
		/* (the barriers keep the compiler from dropping copies nobody reads) */
		memcpy(b, a, MC_N);
		__asm__ volatile("" : : "r"(a), "r"(b) : "memory");
		memcpy(a, b, MC_N);
		__asm__ volatile("" : : "r"(a), "r"(b) : "memory");
		mc_bytes += 2.0 * MC_N;
	}
	free(a);
	free(b);
	return NULL;
}

static double memcpy_for(double seconds)
{
	pthread_t t;
	double t0;
	mc_stop = 0;
	pthread_create(&t, NULL, memcpy_thread, NULL);
	t0 = now();
	while (now() - t0 < seconds) nap_us(10000);
	mc_stop = 1;
	pthread_join(t, NULL);
	return mc_bytes / (now() - t0) / 1e6;
}

/* ---- uploads through /dev/mem -------------------------------------------- */

#define UP_N (16u << 20)

/* n bytes (a multiple of 64) as MiSTerStation's copy_to_device writes them:
 * two 32-byte NEON loads, two 32-byte NEON stores */
static void copy64(volatile uint8_t *d, const uint8_t *s, uint32_t n)
{
#if defined(__ARM_NEON) || defined(__ARM_NEON__)
	__asm__ volatile(
		"1:\n\t"
		"vld1.32 {d0-d3}, [%1]!\n\t"
		"vld1.32 {d4-d7}, [%1]!\n\t"
		"vst1.32 {d0-d3}, [%0]!\n\t"
		"vst1.32 {d4-d7}, [%0]!\n\t"
		"subs %2, %2, #64\n\t"
		"bne 1b\n\t"
		: "+r"(d), "+r"(s), "+r"(n)
		:
		: "d0", "d1", "d2", "d3", "d4", "d5", "d6", "d7", "memory", "cc");
#else
	memcpy((void *)d, s, n);
#endif
}

static int upload(double seconds, uint32_t chunk, long gap_us)
{
	uint8_t *dst = map(MST_SC_TEX, UP_N), *src = malloc(UP_N);
	uint32_t u0, off = 0;
	double t0, bytes = 0, busy = 0;
	chunk &= ~63u;
	if (!src || chunk == 0 || UP_N % chunk) { fprintf(stderr, "chunk: a multiple of 64 dividing 16 MiB\n"); return 2; }
	for (uint32_t i = 0; i < UP_N; i++) src[i] = (uint8_t)(i * 7);
	u0 = underruns();
	t0 = now();
	while (now() - t0 < seconds) {
		double c0 = now();
		copy64(dst + off, src + off, chunk);
		busy += now() - c0;
		bytes += chunk;
		off = (off + chunk) % UP_N;
		if (gap_us) nap_us(gap_us);
	}
	t0 = now() - t0;
	printf("RESULT upload chunk %u gap %ld us: %.1f MB/s (%.0f MB/s while writing), underruns %u in %.1f s\n", chunk, gap_us,
	       bytes / t0 / 1e6, bytes / busy / 1e6, underruns() - u0, t0);
	munmap(dst, UP_N);
	free(src);
	return 0;
}

/* `load`'s other traffic: uploads past the scene's textures (32 MiB on) */
static void *upload_thread(void *arg)
{
	uint32_t chunk = getenv("MST_UP_CHUNK") ? (uint32_t)strtoul(getenv("MST_UP_CHUNK"), NULL, 0) : 65536u;
	long gap = getenv("MST_UP_GAP") ? atol(getenv("MST_UP_GAP")) : 0;
	uint8_t *dst = map(MST_SC_TEX + 0x2000000u, UP_N), *src = malloc(UP_N);
	uint32_t off = 0;
	(void)arg;
	chunk &= ~63u;
	if (chunk == 0 || UP_N % chunk) chunk = 65536u;
	memset(src, 0x5A, UP_N);
	mc_bytes = 0;
	while (!mc_stop) {
		copy64(dst + off, src + off, chunk);
		mc_bytes += chunk;
		off = (off + chunk) % UP_N;
		if (gap) nap_us(gap);
	}
	munmap(dst, UP_N);
	free(src);
	return NULL;
}

/* MiSTerStation's overlapped frames (see the usage) */
static int flipload(int scene, double seconds, long delay_us)
{
	static const uint32_t pages[2] = { 0x22000000u, 0x22800000u };
	struct mst_rctl c;
	struct mst_rstat st;
	pthread_t t;
	int up = getenv("MST_LOAD") && !strcmp(getenv("MST_LOAD"), "upload");
	unsigned frames = 0, bad = 0, cur = 0;
	uint32_t u0, seq;
	double t0, waits = 0;
	prepare(scene, 0, &c, &st);
	seq = show_base(pages[0]);
	while (rd32(dpage() + 0x100 + MST_S_SEQ) != seq) nap_us(100);
	c.seq = rs(MST_RS_SEQ);
	if (up) { mc_stop = 0; pthread_create(&t, NULL, upload_thread, NULL); }
	u0 = underruns();
	t0 = now();
	while (now() - t0 < seconds) {
		double w0;
		c.target = pages[1 - cur];
		c.seq++;
		kick(&c);
		if (wait_seq(c.seq, now()) < 0) { printf("no status\n"); break; }
		frames++;
		if (rs(MST_RS_CRC) != st.crc) bad++;
		seq = show_base(pages[1 - cur]);
		cur = 1 - cur;
		w0 = now();
		while (rd32(dpage() + 0x100 + MST_S_SEQ) != seq && now() - w0 < 0.1) nap_us(100);
		waits += now() - w0;
		if (delay_us) nap_us(delay_us);
	}
	if (up) { mc_stop = 1; pthread_join(t, NULL); }
	t0 = now() - t0;
	printf("RESULT flipload %s delay %ld us%s: %u frames (%.1f a second), %u bad crc, flip wait %.1f ms a frame, "
	       "underruns %u\n", mst_rscene_name(scene), delay_us, up ? " with uploads" : "", frames, frames / t0, bad,
	       waits / frames * 1e3, underruns() - u0);
	return 0;
}

/* ---- commands ----------------------------------------------------------- */

static int check_page(void)
{
	uint8_t *p = map(MST_SC_PAGE, PAGE_N);
	uint32_t bad = 0;
	for (uint32_t i = 0; i < PAGE_N; i += 4) {
		uint32_t g = rd32(p + i), w;
		memcpy(&w, m_exp + i, 4);
		if (g != w) {
			if (bad < 5) printf("  pixel %u,%u: %08x, model %08x\n", (i / 4) % 960, i / 4 / 960, g, w);
			bad++;
		}
	}
	munmap(p, PAGE_N);
	printf("  %u pixels differ from the model\n", bad);
	return bad != 0;
}

static int cmp_d(const void *a, const void *b)
{
	double x = *(const double *)a, y = *(const double *)b;
	return x < y ? -1 : x > y;
}

static int run(int scene, unsigned frames, uint32_t seed)
{
	struct mst_rctl c;
	struct mst_rstat st;
	double *wall = calloc(frames, sizeof(double)), *busy = calloc(frames, sizeof(double));
	uint32_t u0, bad = 0;
	prepare(scene, seed, &c, &st);
	u0 = underruns();
	c.seq = rs(MST_RS_SEQ);
	for (unsigned f = 0; f < frames; f++) {
		double w;
		c.seq++;
		kick(&c);
		w = wait_seq(c.seq, now());
		if (w < 0) {
			printf("frame %u: no status after 3 s (seq %u, status seq %u)\n", f, c.seq, rs(MST_RS_SEQ));
			return 1;
		}
		wall[f] = w * 1e3;
		busy[f] = rs(MST_RS_BUSY) / 133333.3;
		if (rs(MST_RS_CRC) != st.crc || rs(MST_RS_STATE) != st.state || rs(MST_RS_PIXELS) != st.pixels) {
			if (bad < 3) printf("frame %u: crc %08x state %08x pixels %u, model crc %08x state %08x pixels %u\n", f,
			                    rs(MST_RS_CRC), rs(MST_RS_STATE), rs(MST_RS_PIXELS), st.crc, st.state, st.pixels);
			bad++;
		}
	}
	status();
	qsort(wall, frames, sizeof(double), cmp_d);
	qsort(busy, frames, sizeof(double), cmp_d);
	printf("RESULT %s: %u frames, crc %s (%u bad), busy median %.3f ms (min %.3f max %.3f), %.1f Mpx/s, "
	       "wall median %.3f ms, underruns %u\n",
	       mst_rscene_name(scene), frames, bad ? "MISMATCH" : "MATCH", bad, busy[frames / 2], busy[0], busy[frames - 1],
	       st.pixels / busy[frames / 2] / 1e3, wall[frames / 2], underruns() - u0);
	if (bad) check_page();
	return bad != 0;
}

static void *upload_thread(void *arg);

static int load(int scene, double seconds)
{
	int up = getenv("MST_LOAD") && !strcmp(getenv("MST_LOAD"), "upload");
	struct mst_rctl c;
	struct mst_rstat st;
	pthread_t t;
	double alone, t0, sum_busy = 0;
	unsigned frames = 0, bad = 0;
	uint32_t u0;
	prepare(scene, 0, &c, &st);
	u0 = underruns();
	alone = memcpy_for(seconds);
	printf("memcpy alone: %.0f MB/s, underruns %u\n", alone, underruns() - u0);
	/* the core alone */
	c.seq = rs(MST_RS_SEQ);
	u0 = underruns();
	t0 = now();
	while (now() - t0 < seconds) {
		c.seq++;
		kick(&c);
		if (wait_seq(c.seq, now()) < 0) { printf("no status\n"); return 1; }
		frames++;
		sum_busy += rs(MST_RS_BUSY);
		if (rs(MST_RS_CRC) != st.crc) bad++;
	}
	printf("raster alone: %u frames in %.1f s (%.1f a second), busy %.3f ms a frame, %u bad crc, underruns %u\n",
	       frames, now() - t0, frames / (now() - t0), sum_busy / frames / 133333.3, bad, underruns() - u0);
	/* both */
	frames = 0; bad = 0; sum_busy = 0;
	mc_stop = 0;
	u0 = underruns();
	pthread_create(&t, NULL, up ? upload_thread : memcpy_thread, NULL);
	t0 = now();
	while (now() - t0 < seconds) {
		c.seq++;
		kick(&c);
		if (wait_seq(c.seq, now()) < 0) { printf("no status\n"); break; }
		frames++;
		sum_busy += rs(MST_RS_BUSY);
		if (rs(MST_RS_CRC) != st.crc) bad++;
	}
	mc_stop = 1;
	pthread_join(t, NULL);
	{
		double el = now() - t0, mb = mc_bytes / el / 1e6;
		printf("RESULT load %s: memcpy %.0f MB/s alone, %.0f MB/s while the core draws (%.1f %%); raster %u frames "
		       "(%.1f a second), busy %.3f ms a frame, %u bad crc, underruns %u\n",
		       mst_rscene_name(scene), alone, mb, 100.0 * (mb - alone) / alone, frames, frames / el,
		       sum_busy / frames / 133333.3, bad, underruns() - u0);
	}
	return bad != 0;
}

/* the descriptor table (256 bytes) to a file and back: a test that shows
 * the page while MiSTerStation is paused puts its table back after */
static int save_table(const char *path, int restore)
{
	volatile uint8_t *p = dpage();
	uint32_t w[MST_DESC_SIZE / 4];
	FILE *f = fopen(path, restore ? "rb" : "wb");
	if (!f) { perror(path); return 1; }
	if (!restore) {
		for (unsigned i = 0; i < MST_DESC_SIZE / 4; i++) w[i] = rd32(p + 4 * i);
		fwrite(w, 4, MST_DESC_SIZE / 4, f);
	}
	else {
		uint32_t seq = rd32(p + MST_OFF_SEQ);
		if (fread(w, 4, MST_DESC_SIZE / 4, f) != MST_DESC_SIZE / 4) { fclose(f); return 1; }
		/* a later even sequence than the one in DDR, under the lock */
		seq = (seq | 1) + 1;
		if ((int32_t)(w[MST_OFF_SEQ / 4] - seq) > 0) seq = w[MST_OFF_SEQ / 4];
		wr32(p + MST_OFF_SEQ, seq - 1);
		dmb();
		for (unsigned i = 0; i < MST_DESC_SIZE / 4; i++)
			if (4 * i != MST_OFF_SEQ) wr32(p + 4 * i, w[i]);
		dmb();
		wr32(p + MST_OFF_SEQ, seq);
		dmb();
	}
	fclose(f);
	return 0;
}

int main(int argc, char **argv)
{
	if (argc < 2) { fprintf(stderr, "usage: see the source\n"); return 2; }
	if (!strcmp(argv[1], "scenes")) {
		for (int i = 0; i < MST_SC_COUNT; i++) printf("%s\n", mst_rscene_name(i));
		return 0;
	}
	if (!strcmp(argv[1], "status")) { status(); return 0; }
	if (!strcmp(argv[1], "show")) { show(1); return 0; }
	if (!strcmp(argv[1], "hide")) { show(0); return 0; }
	if (!strcmp(argv[1], "save") && argc > 2) return save_table(argv[2], 0);
	if (!strcmp(argv[1], "restore") && argc > 2) return save_table(argv[2], 1);
	if (!strcmp(argv[1], "memcpy") && argc > 2) {
		uint32_t u0 = underruns();
		double mb = memcpy_for(atof(argv[2]));
		printf("memcpy: %.0f MB/s, underruns %u\n", mb, underruns() - u0);
		return 0;
	}
	if (!strcmp(argv[1], "flipload") && argc > 3)
		return flipload(scene_of(argv[2]), atof(argv[3]), argc > 4 ? atol(argv[4]) : 0);
	if (!strcmp(argv[1], "upload") && argc > 4)
		return upload(atof(argv[2]), (uint32_t)strtoul(argv[3], NULL, 0), atol(argv[4]));
	if (!strcmp(argv[1], "run") && argc > 2)
		return run(scene_of(argv[2]), argc > 3 ? (unsigned)atoi(argv[3]) : 1, argc > 4 ? (uint32_t)atoi(argv[4]) : 0);
	if (!strcmp(argv[1], "load") && argc > 3) return load(scene_of(argv[2]), atof(argv[3]));
	fprintf(stderr, "usage: see the source\n");
	return 2;
}
