// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: Verilator testbench of the rasterizer (ABI
// 1.7-draft, P0: rtl/mst/mst_raster.sv) behind its two port arbiters
// (tb_raster_top.sv).
//
// A DDR model per port (Avalon slave with random waitrequest, latency and
// gaps in the read data) holds the control block, the command lists, the
// textures and the page. On each port a primary master stands for the
// compositor's chain: random read bursts (at most 3 in flight, their data
// checked) and, on ram1, write bursts into a scratch area as the DDR3
// clear makes them. Each scenario builds one of the model's synthetic
// scenes (model/mst_raster.c), writes the control block with a new seq,
// runs until the status block reports it, and compares every pixel of the
// area with the model, the status block's words (seq, state, quads, CRC,
// layer-pixels) with the model's, and checks that the rasterizer wrote
// nothing but the area's rows and its status block.
//
// Paced frames (the control block's rate cap, MST_RC_PACE) must draw the
// same pixels and keep the rasterizer's beats on each port (the port's
// beats less the primary master's) within mst_raster_pace_max_beats.
//
// Environment: MST_BUSY, MST_GAP (percent), MST_LAT (max latency in
// clocks) change the DDR model; MST_FAST=1 runs the throughput scenes with
// a DDR without waits (20 clocks of latency) and prints their rates.
//
// Copyright (C) 2026 MiSTerStation contributors

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <deque>
#include <vector>
#include <memory>
#include <unordered_map>

#include "Vtb_raster_top.h"
#include "verilated.h"

extern "C" {
#include "mst_raster.h"
}

// ---------------------------------------------------------------- memory

struct Mem {
	std::unordered_map<uint32_t, std::unique_ptr<uint8_t[]>> pages;   // 1 MiB pages
	uint8_t *page(uint32_t a) {
		auto &p = pages[a >> 20];
		if (!p) { p.reset(new uint8_t[1 << 20]); memset(p.get(), 0, 1 << 20); }
		return p.get();
	}
	uint8_t rd(uint32_t a) { return page(a)[a & 0xFFFFF]; }
	void wr(uint32_t a, uint8_t v) { page(a)[a & 0xFFFFF] = v; }
	uint32_t rd32(uint32_t a) { return rd(a) | rd(a + 1) << 8 | rd(a + 2) << 16 | (uint32_t)rd(a + 3) << 24; }
	void wr32(uint32_t a, uint32_t v) { for (int i = 0; i < 4; i++) wr(a + i, (uint8_t)(v >> (8 * i))); }
	uint64_t rd64(uint32_t a) { return rd32(a) | (uint64_t)rd32(a + 4) << 32; }
	void wr64(uint32_t a, uint64_t v) { wr32(a, (uint32_t)v); wr32(a + 4, (uint32_t)(v >> 32)); }
};

static Mem mem;
static uint32_t rng_state = 98765;
static uint32_t rnd() { rng_state ^= rng_state << 13; rng_state ^= rng_state >> 17; rng_state ^= rng_state << 5; return rng_state; }

static uint32_t m_rd(void *, uint32_t a) { return mem.rd32(a); }
static void m_wr(void *, uint32_t a, uint32_t v) { mem.wr32(a, v); }

static std::unordered_map<uint32_t, uint32_t> expect_px;
static void e_wr(void *, uint32_t a, uint32_t v) { expect_px[a] = v; }

// ---------------------------------------------------------------- DDR

struct Read { uint32_t addr; int beats; uint64_t ready_at; };

struct Port {
	int busy_pct = 25, gap_pct = 15, lat_min = 10, lat_max = 60;
	std::deque<Read> q;
	bool busy = false;
	bool dv = false;
	uint64_t dout = 0;
	// write burst in progress
	uint32_t waddr = 0;
	int wleft = 0, wbeat = 0;
	uint64_t rbeats = 0, wbeats = 0;
};

// the primary master A of a port: random read bursts, their data checked;
// on ram1, write bursts too
struct Prim {
	bool rd = false, we = false;
	uint32_t addr = 0;     // words
	int burst = 0;
	int wbeat = 0;         // beats of the write burst sent
	uint64_t din = 0;
	int idle = 0;
	std::deque<std::pair<uint32_t, int>> out;   // reads in flight: word address, beats
	int got = 0;           // beats of the head read received
	uint64_t errors = 0, beats = 0;
	int rate = 400;        // a burst every rate clocks on average
	bool writes = false;
	uint32_t wbase = 0x21F00000u;
};

static std::unique_ptr<Vtb_raster_top> dut;
// 2.2's hold (mst_rast_arb's b_stop): set on a port for runs of clocks
// (MST_STOP: the percent of clocks, MST_STOP_LEN: the mean run)
static int stop_pct = 0, stop_len = 200, a_inflight = 3;
static int stop_left[2];
static bool stop_on[2];
static Port p1, p2;
static Prim a1, a2;
static uint64_t cyc = 0;
static uint64_t port_beats[2], prim_beats[2];   // accepted at the port (reads' bursts, write beats); the primary master's
static uint64_t bad_writes = 0;
static uint32_t area_lo = 0, area_hi = 0, area_stride = 0, area_x0 = 0, area_x1 = 0;   // the allowed write ranges

static void set_ddr(int busy, int gap, int lat)
{
	for (Port *p : { &p1, &p2 }) {
		p->busy_pct = busy; p->gap_pct = gap; p->lat_min = lat < 10 ? lat : 10; p->lat_max = lat;
	}
}

static void prim_inputs(Prim &a)
{
	if (!a.rd && !a.we) {
		if (a.idle > 0) a.idle--;
		else if ((int)a.out.size() < a_inflight && a.rate > 0) {
			a.burst = 1 + rnd() % 64;
			if (a.writes && rnd() % 4 == 0) {
				a.we = true;
				a.wbeat = 0;
				a.addr = (a.wbase >> 3) + (rnd() % 4096);
				a.din = 0;
			}
			else {
				a.rd = true;
				a.addr = (0x22000000u >> 3) + rnd() % 0x100000;
			}
			a.idle = rnd() % (2 * a.rate);
		}
	}
}

static void step()
{
	auto *d = dut.get();
	// the ports' inputs
	for (int k = 0; k < 2; k++) {
		Port &p = k ? p2 : p1;
		p.busy = (int)(rnd() % 100) < p.busy_pct;
		p.dv = false;
		if (!p.q.empty() && p.q.front().ready_at <= cyc && (int)(rnd() % 100) >= p.gap_pct) {
			p.dv = true;
			p.dout = mem.rd64(p.q.front().addr);
		}
	}
	for (int k = 0; k < 2; k++) {
		if (stop_left[k] > 0) stop_left[k]--;
		else if (stop_pct) {
			// a run on, then a run off, their mean lengths in the ratio asked
			stop_on[k] = !stop_on[k];
			int mean = stop_on[k] ? stop_len : stop_len * (100 - stop_pct) / (stop_pct ? stop_pct : 1);
			stop_left[k] = 1 + rnd() % (2 * mean + 1);
		}
	}
	d->stop1 = stop_pct && stop_on[0];
	d->stop2 = stop_pct && stop_on[1];
	d->ddr_busy = p1.busy; d->ddr_dout = p1.dout; d->ddr_dout_ready = p1.dv;
	d->ddr2_busy = p2.busy; d->ddr2_dout = p2.dout; d->ddr2_dout_ready = p2.dv;
	prim_inputs(a1);
	prim_inputs(a2);
	d->a1_addr = a1.addr; d->a1_burst = a1.burst; d->a1_rd = a1.rd; d->a1_we = a1.we; d->a1_din = a1.din;
	d->a2_addr = a2.addr; d->a2_burst = a2.burst; d->a2_rd = a2.rd;
	d->clk = 0;
	d->eval();

	// the ports' commands
	for (int k = 0; k < 2; k++) {
		Port &p = k ? p2 : p1;
		bool rd = k ? d->ddr2_rd : d->ddr_rd;
		bool we = k ? false : d->ddr_we;
		uint32_t addr = k ? d->ddr2_addr : d->ddr_addr;
		int burst = k ? d->ddr2_burst : d->ddr_burst;
		if (p.dv) {
			p.rbeats++;
			Read &r = p.q.front();
			r.addr += 8;
			if (--r.beats == 0) p.q.pop_front();
		}
		if (p.busy) continue;
		if (rd) port_beats[k] += burst ? burst : 256;
		if (we) port_beats[k]++;
		if (rd) {
			uint64_t lat = p.lat_min + rnd() % (p.lat_max - p.lat_min + 1);
			p.q.push_back({ addr << 3, burst ? burst : 256, cyc + lat });
		}
		if (we) {
			if (p.wleft == 0) { p.waddr = addr << 3; p.wleft = burst ? burst : 256; p.wbeat = 0; }
			uint32_t a = p.waddr + 8 * p.wbeat;
			// the rasterizer's writes: the area's rows or the status block;
			// the primary master's: its scratch area
			bool ok = (a >= MST_RS_ADDR && a < MST_RS_ADDR + MST_RS_SIZE) || (a >= a1.wbase && a < a1.wbase + 0x10000);
			if (!ok && a >= area_lo && a < area_hi && area_stride) {
				uint32_t x = (a - area_lo) % area_stride;
				ok = x >= area_x0 && x < area_x1;
			}
			if (!ok) {
				if (bad_writes < 10) printf("  write outside the area: %08x\n", a);
				bad_writes++;
			}
			for (int i = 0; i < 8; i++) if (d->ddr_be >> i & 1) mem.wr(a + i, (uint8_t)(d->ddr_din >> (8 * i)));
			p.wbeat++;
			p.wbeats++;
			p.wleft--;
		}
	}
	// the primary masters' handshakes and data
	for (int k = 0; k < 2; k++) {
		Prim &a = k ? a2 : a1;
		bool busy = k ? d->a2_busy : d->a1_busy;
		bool dr = k ? d->a2_dout_ready : d->a1_dout_ready;
		if (dr) {
			uint64_t got = k ? d->a2_dout : d->a1_dout;
			if (a.out.empty()) a.errors++;
			else {
				uint64_t want = mem.rd64((a.out.front().first + a.got) << 3);
				if (got != want) a.errors++;
				a.beats++;
				if (++a.got == a.out.front().second) { a.out.pop_front(); a.got = 0; }
			}
		}
		if (a.rd && !busy) { a.out.push_back({ a.addr, a.burst }); a.rd = false; prim_beats[k] += a.burst; }
		if (a.we && !busy) {
			prim_beats[k]++;
			if (++a.wbeat == a.burst) a.we = false;
			a.din = rnd();
		}
	}
	d->clk = 1;
	d->eval();
	cyc++;
}

// ---------------------------------------------------------------- scenarios

static int failures = 0;
static uint32_t seqno = 0;

struct Result { uint64_t clocks; uint32_t busy, pixels, wait, starve, bandw, rd, wr; };

static void write_ctl(const mst_rctl &c)
{
	uint8_t b[MST_RC_SIZE];
	mst_rctl_pack(&c, b);
	for (uint32_t i = 0; i < MST_RC_SIZE; i += 4)
		mem.wr32(MST_RC_ADDR + i, b[i] | b[i + 1] << 8 | b[i + 2] << 16 | (uint32_t)b[i + 3] << 24);
}

static bool wait_status(uint32_t seq, uint64_t limit)
{
	uint64_t end = cyc + limit;
	while (cyc < end) {
		step();
		if ((cyc & 255) == 0 && mem.rd32(MST_RS_ADDR + MST_RS_SEQ) == seq && mem.rd32(MST_RS_ADDR) == MST_RS_MAGIC && !dut->active) {
			for (int i = 0; i < 64; i++) step();
			return true;
		}
	}
	return false;
}

static Result run_frame(const char *label, mst_rctl c, bool expect_refused = false)
{
	Result r = {};
	mst_rstat st;
	// MST_ONLY: the frames whose label starts with it
	if (getenv("MST_ONLY") && strncmp(label, getenv("MST_ONLY"), strlen(getenv("MST_ONLY"))) != 0) return r;
	c.seq = ++seqno;
	expect_px.clear();
	mst_raster_draw(&c, m_rd, e_wr, nullptr, &st);
	area_lo = c.target + c.area_y * c.stride;
	area_hi = c.target + (c.area_y + c.area_h) * c.stride;
	area_stride = c.stride;
	area_x0 = c.area_x * 4;
	area_x1 = (c.area_x + c.area_w) * 4;
	// the page's area to garbage, so that every pixel is checked
	if (!expect_refused)
		for (auto &e : expect_px) mem.wr32(e.first, rnd());
	uint64_t t0 = cyc, bw0 = bad_writes;
	uint64_t rb0[2] = { port_beats[0] - prim_beats[0], port_beats[1] - prim_beats[1] };
	write_ctl(c);
	// MST_LIMIT: the clocks a frame may take (60 M by default)
	if (!wait_status(c.seq, getenv("MST_LIMIT") ? strtoull(getenv("MST_LIMIT"), nullptr, 10) : 60000000)) {
		printf("FAILED %s: no status for seq %u\n", label, c.seq);
		failures++;
		return r;
	}
	r.clocks = cyc - t0;
	uint32_t s = MST_RS_ADDR;
	r.busy = mem.rd32(s + MST_RS_BUSY);
	r.pixels = mem.rd32(s + MST_RS_PIXELS);
	r.wait = mem.rd32(s + MST_RS_WAIT);
	r.starve = mem.rd32(s + MST_RS_STARVE);
	r.bandw = mem.rd32(s + MST_RS_BANDWAIT);
	r.rd = mem.rd32(s + MST_RS_RD_BEATS);
	r.wr = mem.rd32(s + MST_RS_WR_BEATS);
	uint32_t state = mem.rd32(s + MST_RS_STATE), quads = mem.rd32(s + MST_RS_QUADS), crc = mem.rd32(s + MST_RS_CRC);
	uint64_t bad = 0;
	for (auto &e : expect_px) {
		uint32_t got = mem.rd32(e.first);
		if (got != e.second) {
			if (bad < 5) printf("  pixel %08x: %08x, model %08x\n", e.first, got, e.second);
			bad++;
		}
	}
	bool ok = bad == 0 && state == st.state && bad_writes == bw0;
	// the rate cap: the rasterizer's beats on each port (two bursts of
	// slack: the port stages' FIFO, the window's ends)
	uint32_t pace = MST_RC_PACE_OF(c.flags);
	uint64_t rb[2];
	for (int k = 0; k < 2; k++) rb[k] = port_beats[k] - prim_beats[k] - rb0[k];
	if (pace) {
		for (int k = 0; k < 2; k++)
			if (rb[k] > mst_raster_pace_max_beats(r.clocks, pace) + 128) {
				printf("  port %d: %lu beats of the rasterizer in %lu clocks, over the cap %u\n", k + 1,
					(unsigned long)rb[k], (unsigned long)r.clocks, pace);
				ok = false;
			}
		printf("  pace %3u: the rasterizer %6.1f + %6.1f MB/s (cap %6.1f a port)\n", pace,
			rb[0] * 8 * 133.333 / r.clocks, rb[1] * 8 * 133.333 / r.clocks, 4 * 8 * 133.333 / pace);
	}
	if (!expect_refused) ok = ok && quads == st.quads && crc == st.crc && r.pixels == st.pixels
		&& r.wr == c.area_w * c.area_h / 2;
	else ok = ok && (state & MST_RS_ST_REFUSED);
	printf("%s %-28s %3u quads %2u refused %8u px, %8u clocks busy (%6.1f Mpx/s, %5.2f ms), wait %u starve %u band %u, "
		"rd %u wr %u words, crc %08x/%08x, %lu bad pixels\n",
		ok ? "ok    " : "FAILED", label, quads, state >> 16, r.pixels, r.busy,
		r.busy ? r.pixels * 133.333 / r.busy : 0.0, r.busy / 133333.3, r.wait, r.starve, r.bandw, r.rd, r.wr,
		crc, st.crc, (unsigned long)bad);
	if (!ok) failures++;
	return r;
}

static mst_rctl build(int scene, uint32_t seed)
{
	mst_rctl c;
	mst_rscene_build(scene, seed, m_wr, nullptr, &c);
	return c;
}

int main(int argc, char **argv)
{
	Verilated::commandArgs(argc, argv);
	dut.reset(new Vtb_raster_top);
	if (getenv("MST_BUSY")) set_ddr(atoi(getenv("MST_BUSY")), getenv("MST_GAP") ? atoi(getenv("MST_GAP")) : 15,
		getenv("MST_LAT") ? atoi(getenv("MST_LAT")) : 60);
	bool fast = getenv("MST_FAST") && atoi(getenv("MST_FAST"));
	if (getenv("MST_STOP")) stop_pct = atoi(getenv("MST_STOP"));
	if (getenv("MST_STOP_LEN")) stop_len = atoi(getenv("MST_STOP_LEN"));
	if (getenv("MST_AIN")) a_inflight = atoi(getenv("MST_AIN"));
	if (getenv("MST_SEED")) rng_state = (uint32_t)atoi(getenv("MST_SEED"));
	a1.writes = true;

	// a stale control block in DDR at the core's load: taken as done
	{
		mst_rctl c = build(MST_SC_SOLID, 0);
		c.seq = 77;
		write_ctl(c);
		seqno = 77;
	}
	dut->reset = 1;
	dut->clr_done = 0;
	for (int i = 0; i < 20; i++) step();
	dut->reset = 0;
	for (int i = 0; i < 200; i++) step();
	dut->clr_done = 1;
	if (!wait_status(77, 200000) || mem.rd32(MST_RS_ADDR + MST_RS_FRAMES) != 0 || mem.rd32(MST_RS_ADDR + MST_RS_VERSION) != MST_R_VERSION) {
		printf("FAILED arm: status %08x seq %u frames %u\n", mem.rd32(MST_RS_ADDR), mem.rd32(MST_RS_ADDR + MST_RS_SEQ),
			mem.rd32(MST_RS_ADDR + MST_RS_FRAMES));
		failures++;
	}
	else printf("ok     arm: the stale block's seq taken as done, nothing drawn\n");

	if (fast) {
		set_ddr(0, 0, 20);
		a1.rate = 2000; a2.rate = 0;   // the compositor's 960x540 page shown 2x: about 124 MB/s on ram1
		for (int sc : { MST_SC_BATOCERA, MST_SC_BATOCERA_LV, MST_SC_BILIN_1X, MST_SC_BILIN_DOWN, MST_SC_BILIN_UP,
			MST_SC_NEAREST_1X, MST_SC_SOLID, MST_SC_GLYPHS, MST_SC_TURNED, MST_SC_TURNED_BIG })
			run_frame(mst_rscene_name(sc), build(sc, 0));
		for (uint32_t pace : { 8u, 12u, 16u }) {
			char l[64];
			mst_rctl c = build(MST_SC_BATOCERA, 0);
			c.flags = MST_RC_PACE(pace);
			snprintf(l, sizeof l, "batocera, pace %u", pace);
			run_frame(l, c);
		}
	}
	else {
		for (int sc = 0; sc < MST_SC_COUNT; sc++) {
			char l[64];
			snprintf(l, sizeof l, "%s", mst_rscene_name(sc));
			run_frame(l, build(sc, 0));
		}
		for (uint32_t seed = 1; seed <= 40; seed++) {
			char l[64];
			snprintf(l, sizeof l, "random %u", seed);
			run_frame(l, build(MST_SC_RANDOM, seed));
		}
		// P3: turned triangles (AFFINE), the texel cache's misses, refills
		// and evictions, odd tables
		for (uint32_t seed = 1; seed <= 12; seed++) {
			char l[64];
			snprintf(l, sizeof l, "turned-random %u", seed);
			run_frame(l, build(MST_SC_TURNED_RANDOM, seed));
		}
		// refused frames: nothing written
		{
			mst_rctl c = build(MST_SC_SOLID, 0);
			c.target += 4;
			run_frame("refused: target alignment", c, true);
			c = build(MST_SC_SOLID, 0);
			c.target = 0x3FFFF000u;
			run_frame("refused: target past the end", c, true);
			c = build(MST_SC_SOLID, 0);
			c.area_w = 1026;
			run_frame("refused: area too wide", c, true);
		}
		// bands without a quad after bands the pipeline is slower to draw
		// than the write-out to write (NeoGeo's frames on the board): two
		// band ends in a row, the second while the first still waits for
		// the write-out (the hang of 2026-12-10)
		for (int fast_ddr = 0; fast_ddr < 2; fast_ddr++) {
			if (fast_ddr) set_ddr(0, 0, 20);
			for (uint32_t rows : { 100u, 112u, 463u }) {
				mst_rctl c = build(MST_SC_SOLID, 0);
				for (uint32_t i = 0; i < c.count; i++) {
					uint32_t a = c.list + 64 * i + 8;
					uint32_t w = mem.rd32(a);
					if ((w >> 16) > rows) mem.wr32(a, (w & 0xFFFFu) | rows << 16);
				}
				char l[64];
				snprintf(l, sizeof l, "empty bands after row %u%s", rows, fast_ddr ? ", fast DDR" : "");
				run_frame(l, c);
			}
			if (fast_ddr && getenv("MST_BUSY")) set_ddr(atoi(getenv("MST_BUSY")), getenv("MST_GAP") ? atoi(getenv("MST_GAP")) : 15,
				getenv("MST_LAT") ? atoi(getenv("MST_LAT")) : 60);
			else if (fast_ddr) set_ddr(25, 15, 60);
		}
		// an empty list: the area cleared
		{
			mst_rctl c = build(MST_SC_SOLID, 0);
			c.count = 0;
			c.clear = 0x12345678u;
			run_frame("empty list", c);
		}
		// the widest area, at an offset page
		{
			mst_rctl c = build(MST_SC_RANDOM, 99);
			c.area_x = 0; c.area_y = 0; c.area_w = 1024; c.area_h = 37;
			c.stride = 4096; c.target = MST_SC_PAGE;
			run_frame("1024-wide area", c);
		}
		// the rate cap: the same pixels, the rasterizer's rate within it
		for (uint32_t pace : { 6u, 16u, 40u }) {
			char l[64];
			for (int sc : { MST_SC_BATOCERA, MST_SC_BILIN_DOWN }) {
				mst_rctl c = build(sc, 0);
				c.flags = MST_RC_PACE(pace);
				snprintf(l, sizeof l, "%s, pace %u", mst_rscene_name(sc), pace);
				run_frame(l, c);
			}
			mst_rctl c = build(MST_SC_RANDOM, 50 + pace);
			c.flags = MST_RC_PACE(pace);
			snprintf(l, sizeof l, "random %u, pace %u", 50 + pace, pace);
			run_frame(l, c);
		}
	}
	printf("primary masters: %lu + %lu beats checked, %lu + %lu errors\n", (unsigned long)a1.beats, (unsigned long)a2.beats,
		(unsigned long)a1.errors, (unsigned long)a2.errors);
	if (a1.errors || a2.errors) failures++;
	printf(failures ? "FAILED (%d)\n" : "PASSED\n", failures);
	dut->final();
	dut.reset();
	return failures ? 1 : 0;
}
