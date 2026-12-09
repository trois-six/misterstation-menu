// SPDX-License-Identifier: GPL-2.0-or-later
//
// MiSTerStation menu core: Verilator testbench of mst_compositor, with the
// DDR3 clear and the port arbiter as menu.sv wires them (tb_top.sv).
//
// A DDR model (Avalon slave with random waitrequest, latency and gaps in
// the read data) holds Main's framebuffer, the descriptor table and the
// layers' pixels. Each scenario writes memory and the LFB registers, runs
// frames, and compares every output pixel of the last frame with the
// reference model (model/mst_ref.c), which must match exactly. It also
// checks the status block the core writes back.
//
// The background layer is read through a second port (ABI 1.5, ram2), with
// its own random waits, latency and gaps, which the core shares with ALSA:
// an ALSA model in the audio clock (24.576 MHz) reads 8-byte words from a
// ring all along, as sys/alsa.sv does (an address and a toggle, the data
// with a ready pulse back); every word must be the memory's, and come back
// within 10 us.
//
// The core is 2.0: no sprite layer (1.6 - 1.7's). The tables of the sprite
// scenarios still point to sprite blocks, which it must ignore: the model
// draws them without sprites (mst_ref_set_sprites(0)), and the bench counts
// the read bursts that fall in the sprites' sources, per port: none.
//
// The DDR3 clear is held (the core's reset) until the 1080p scenario with
// a 1:1 ARGB UI and a 720p video, the heaviest, then runs under it and the
// scenarios after it, pulsed once by a hold that makes it start over. The
// model records its write bursts: every 8-byte word of 0x24000000 -
// 0x3FFFFFFF written with zeros (all byte enables) after the last restart,
// nothing else written but the status block, the compositor never waiting
// for more than one of the clear's bursts, and no underrun in any checked
// frame. At the end the status block reports the clears done and the DDR3
// clear's length.
//
// Copyright (C) 2026 MiSTerStation contributors

#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <cstdint>
#include <deque>
#include <vector>
#include <string>
#include <memory>

#include "Vtb_top.h"
#include "verilated.h"

extern "C" {
#include "mst_ref.h"
}

static const uint32_t MEM_BASE = 0x20000000u;
static const uint32_t MEM_SIZE = 0x04000000u;   // 0x20000000 - 0x23FFFFFF
// 1.4: the last 16 MiB of the cores' DDR3, where layers may lie too
static const uint32_t HI_BASE = 0x3F000000u;
static const uint32_t HI_SIZE = 0x01000000u;


// ---------------------------------------------------------------- memory

struct Mem {
	std::vector<uint8_t> b, hi;
	Mem() : b(MEM_SIZE, 0), hi(HI_SIZE, 0) {}
	uint8_t rd(uint32_t a) const {
		if (a >= HI_BASE && a - HI_BASE < HI_SIZE) return hi[a - HI_BASE];
		return (a >= MEM_BASE && a - MEM_BASE < MEM_SIZE) ? b[a - MEM_BASE] : 0;
	}
	void wr(uint32_t a, uint8_t v) {
		if (a >= HI_BASE && a - HI_BASE < HI_SIZE) hi[a - HI_BASE] = v;
		else if (a >= MEM_BASE && a - MEM_BASE < MEM_SIZE) b[a - MEM_BASE] = v;
	}
	void wr32(uint32_t a, uint32_t v) { for (int i = 0; i < 4; i++) wr(a + i, (uint8_t)(v >> (8 * i))); }
	uint32_t rd32(uint32_t a) const { return rd(a) | rd(a + 1) << 8 | rd(a + 2) << 16 | (uint32_t)rd(a + 3) << 24; }
	uint64_t rd64(uint32_t a) const { return rd32(a) | (uint64_t)rd32(a + 4) << 32; }
};

static Mem mem;

static uint32_t rng_state = 12345;
static uint32_t rnd() { rng_state ^= rng_state << 13; rng_state ^= rng_state >> 17; rng_state ^= rng_state << 5; return rng_state; }

static uint8_t model_rd(void *, uint32_t a) { return mem.rd(a); }

// ---------------------------------------------------------------- DUT + DDR

// HDMI modes (CEA timings): the scaler's output that the core composes into
struct Mode { uint32_t hact, hfp, hsw, htot, vact, vfp, vsw, vtot, px_ps; };
static const Mode M1080 = { 1920, 88, 44, 2200, 1080, 4, 5, 1125, 6734 };   // 148.5 MHz
static const Mode M720  = { 1280, 110, 40, 1650, 720, 5, 5, 750, 13468 };   // 74.25 MHz
static const Mode M480  = { 640, 16, 96, 800, 480, 10, 2, 525, 39722 };      // 25.175 MHz
static const uint64_t MEM_PS = 7500;                                         // 133.33 MHz
static const uint64_t AUD_PS = 40690;                                        // 24.576 MHz

// ALSA's ring buffer (in the free region the tools use)
static const uint32_t ALSA_RING = MST_TEST_ADDR + 0x300000u;
static const uint32_t ALSA_RING_SIZE = 0x10000u;

// the state bits a scenario checks: all but the clears' (11, 12), which run
// on their own
static const uint32_t ST_MASK = 0x7FFu | MST_ST_REJ_SPRLIST | MST_ST_REJ_SPRITE | MST_ST_REJ_LAYER2;

// the scaler's picture (the core's noise in the real thing)
static void scaler_px(uint32_t x, uint32_t y, uint8_t rgb[3])
{
	rgb[0] = (uint8_t)(x * 3 + y * 5);
	rgb[1] = (uint8_t)(x ^ y);
	rgb[2] = (uint8_t)(x + 2 * y);
}
static void model_scaler(void *, uint32_t x, uint32_t y, uint8_t rgb[3]) { scaler_px(x, y, rgb); }

struct Read { uint32_t addr; int beats; uint64_t ready_at; };

// a sprite source: its first byte, bytes, row stride
struct SprSrc { uint32_t base, size, stride; };

// the DDR3 clear's range, in 8-byte words
static const uint32_t CLR_WORDS = MST_CLEAR_SIZE / 8;

struct Bench {
	std::unique_ptr<Vtb_top> dut;
	uint64_t mcyc = 0, pcyc = 0, t_mem = 0, t_px = 0;
	std::deque<Read> reads;
	int busy_pct = 25, gap_pct = 15, lat_min = 10, lat_max = 60;
	uint64_t stall_every = 0, stall_len = 0;   // the port refuses commands for stall_len clocks every stall_every
	uint64_t reads_out = 0;               // read commands outside the descriptor's page and the regions
	bool bump_seq = false;                // the writer changes seq between the core's two reads of it
	int inflight = 0, max_inflight = 0;   // read beats in flight (port load)
	uint64_t beats = 0, frame_beats = 0;  // read beats delivered, in the last frame
	// the second port: its reads, beats
	std::deque<Read> reads2;
	int inflight2 = 0, max_inflight2 = 0;
	uint64_t beats2 = 0, frame_beats2 = 0;
	// the sprites' reads: beats per port, in the last frame, bursts across
	// two rows (merged)
	std::vector<SprSrc> spr_src;
	uint64_t spr_beats[2] = { 0, 0 }, frame_spr[2] = { 0, 0 }, spr_bursts[2] = { 0, 0 }, spr_cross = 0;
	// ALSA
	uint64_t acyc = 0, t_aud = 0;
	bool alsa_wait = false;
	uint32_t alsa_a = 0, alsa_next = 0;
	uint64_t alsa_t0 = 0, alsa_due = 2000;
	uint64_t alsa_reads = 0, alsa_bad = 0, alsa_lat_max = 0;
	Mode mode = M1080;
	uint32_t hx = 0, vy = 0;

	// capture
	std::vector<uint8_t> frame, last;
	uint32_t cap_x = 0, cap_y = 0, out_w = 0;
	bool in_frame = false, prev_de = false, prev_vs = false;
	int frames_done = 0;
	uint32_t last_w = 0, last_h = 0;

	// the DDR3 clear
	uint64_t clr_start = ~0ull;           // released (hold low) from this clock
	uint64_t hold_at = ~0ull, hold_len = 0;   // a hold pulse while it runs
	bool restart = false;                 // the next clear write must be at its first word
	int restarts = 0;
	std::vector<uint64_t> clr_seen = std::vector<uint64_t>(CLR_WORDS / 64, 0);
	uint64_t clr_beats = 0, clr_twice = 0, clr_bad = 0, wr_out = 0;
	uint32_t wr_left = 0, wr_addr = 0;    // the write burst under way
	uint64_t cmp_wait = 0, cmp_wait_max = 0, cmp_wait_beats = 0, cmp_wait_beats_max = 0;
	// 2.2: clocks with each port's scanout short of lines, since the last check
	uint64_t tight[2] = { 0, 0 }, tight_from = 0;

	Bench() : dut(new Vtb_top) {
		dut->clk = 0;
		dut->clk_px = 0;
		dut->clk_aud = 0;
		dut->ddr_busy = 1;
		dut->ddr_dout_ready = 0;
		dut->ddr2_busy = 1;
		dut->ddr2_dout_ready = 0;
		dut->alsa_req = 0;
		dut->alsa_addr = 0;
		dut->clr_hold = 1;
		dut->sdram_done = 0;
		dut->eval();
	}

	// one accepted write beat (bursts: the address and length come with the
	// first beat)
	void write_beat() {
		if (!wr_left) {
			if (dut->ddr_burst == 0) { printf("ERROR: write burst 0\n"); exit(2); }
			wr_addr = (uint32_t)dut->ddr_addr << 3;
			wr_left = dut->ddr_burst;
			if (wr_addr >= MST_CLEAR_ADDR && restart) {
				if (wr_addr != MST_CLEAR_ADDR) {
					printf("ERROR: after a hold the clear went on at %08x\n", wr_addr);
					clr_bad++;
				}
				std::fill(clr_seen.begin(), clr_seen.end(), 0);
				restart = false;
				restarts++;
			}
		}
		uint32_t a = wr_addr;
		if (a >= MST_CLEAR_ADDR && a - MST_CLEAR_ADDR < MST_CLEAR_SIZE) {
			uint32_t w = (a - MST_CLEAR_ADDR) / 8;
			if (dut->ddr_din != 0 || dut->ddr_be != 0xFF) {
				if (!clr_bad) printf("ERROR: clear write at %08x: %016llx be %02x\n", a,
				                     (unsigned long long)dut->ddr_din, dut->ddr_be);
				clr_bad++;
			}
			if ((clr_seen[w / 64] >> (w % 64)) & 1) clr_twice++;
			clr_seen[w / 64] |= 1ull << (w % 64);
			clr_beats++;
		}
		else if (a >= MST_STAT_ADDR && a < MST_STAT_ADDR + MST_STAT_SIZE && dut->ddr_burst == 1) {
			for (int i = 0; i < 8; i++)
				if ((dut->ddr_be >> i) & 1) mem.wr(a + i, (uint8_t)(dut->ddr_din >> (8 * i)));
		}
		else {
			if (!wr_out) printf("ERROR: write at %08x (burst %u)\n", a, dut->ddr_burst);
			wr_out++;
		}
		wr_addr += 8;
		wr_left--;
	}

	void spr_read(int port, uint32_t a, uint32_t beats) {
		for (const SprSrc &r : spr_src)
			if (a >= r.base && a - r.base < r.size) {
				spr_beats[port] += beats;
				spr_bursts[port]++;
				if ((a - r.base) % r.stride + 8 * beats > r.stride) spr_cross++;
				return;
			}
	}

	uint64_t clr_covered() const {
		uint64_t n = 0;
		for (uint64_t v : clr_seen) n += __builtin_popcountll(v);
		return n;
	}

	void set_lfb(const mst_lfb &l, int fb_shown) {
		dut->lfb_en = l.en;
		dut->lfb_fmt = l.fmt;
		dut->lfb_base = l.base;
		dut->lfb_w = l.width;
		dut->lfb_h = l.height;
		dut->lfb_stride = l.stride;
		dut->lfb_hmin = l.hmin;
		dut->lfb_hmax = l.hmax;
		dut->lfb_vmin = l.vmin;
		dut->lfb_vmax = l.vmax;
		dut->fb_shown = fb_shown;
	}

	void mem_edge() {
		bool busy = (int)(rnd() % 100) < busy_pct || (stall_every && mcyc % stall_every < stall_len);
		dut->clk = 0;
		dut->eval();
		dut->ddr_busy = busy;
		dut->ddr_dout_ready = 0;
		if (!reads.empty() && reads.front().ready_at <= mcyc && (int)(rnd() % 100) >= gap_pct) {
			Read &r = reads.front();
			dut->ddr_dout = mem.rd64(r.addr);
			dut->ddr_dout_ready = 1;
			r.addr += 8;
			inflight--;
			beats++;
			if (--r.beats == 0) reads.pop_front();
		}
		bool busy2 = (int)(rnd() % 100) < busy_pct;
		dut->ddr2_busy = busy2;
		dut->ddr2_dout_ready = 0;
		if (!reads2.empty() && reads2.front().ready_at <= mcyc && (int)(rnd() % 100) >= gap_pct) {
			Read &r = reads2.front();
			dut->ddr2_dout = mem.rd64(r.addr);
			dut->ddr2_dout_ready = 1;
			r.addr += 8;
			inflight2--;
			beats2++;
			if (--r.beats == 0) reads2.pop_front();
		}
		bool hold = mcyc < clr_start || (mcyc >= hold_at && mcyc < hold_at + hold_len);
		// a hold that ends before the clear is done: it starts over (its
		// burst under way, if any, has ended during the hold)
		if (!hold && dut->clr_hold && mcyc > clr_start && !dut->clr_done) restart = true;
		dut->clr_hold = hold;
		dut->eval();
		if (dut->tight1) tight[0]++;
		if (dut->tight2) tight[1]++;
		// the compositor's wait for the port, and the clear's beats meanwhile
		if (dut->cmp_req && dut->cmp_busy) {
			cmp_wait++;
			if (!busy && dut->ddr_we && dut->ddr_addr >= (MST_CLEAR_ADDR >> 3)) cmp_wait_beats++;
			if (cmp_wait > cmp_wait_max) cmp_wait_max = cmp_wait;
			if (cmp_wait_beats > cmp_wait_beats_max) cmp_wait_beats_max = cmp_wait_beats;
		}
		else cmp_wait = cmp_wait_beats = 0;
		if (!busy && dut->ddr_rd) {
			if (dut->ddr_burst == 0) { printf("ERROR: read burst 0\n"); exit(2); }
			uint64_t lat = lat_min + rnd() % (lat_max - lat_min + 1);
			uint64_t t = mcyc + lat;
			if (!reads.empty() && reads.back().ready_at > t) t = reads.back().ready_at;
			uint32_t a = (uint32_t)dut->ddr_addr << 3;
			if (a < MST_DESC_ADDR || (uint64_t)a + 8u * dut->ddr_burst > MST_LAYER_END) {
				if (!reads_out) printf("ERROR: read of %u words at %08x, outside the regions\n", dut->ddr_burst, a);
				reads_out++;
			}
			if (bump_seq && a == MST_DESC_ADDR + 8 && dut->ddr_burst == 1)
				mem.wr32(MST_DESC_ADDR + MST_OFF_SEQ, mem.rd32(MST_DESC_ADDR + MST_OFF_SEQ) + 2);
			reads.push_back({ a, dut->ddr_burst, t });
			spr_read(0, a, dut->ddr_burst);
			inflight += dut->ddr_burst;
			if (inflight > max_inflight) max_inflight = inflight;
		}
		if (!busy2 && dut->ddr2_rd) {
			if (dut->ddr2_burst == 0) { printf("ERROR: port 2 read burst 0\n"); exit(2); }
			uint64_t lat = lat_min + rnd() % (lat_max - lat_min + 1);
			uint64_t t = mcyc + lat;
			if (!reads2.empty() && reads2.back().ready_at > t) t = reads2.back().ready_at;
			uint32_t a = (uint32_t)dut->ddr2_addr << 3;
			if (a < MST_LAYER_MIN || (uint64_t)a + 8u * dut->ddr2_burst > MST_LAYER_END) {
				if (!reads_out) printf("ERROR: port 2 read of %u words at %08x, outside the regions\n", dut->ddr2_burst, a);
				reads_out++;
			}
			reads2.push_back({ a, dut->ddr2_burst, t });
			spr_read(1, a, dut->ddr2_burst);
			inflight2 += dut->ddr2_burst;
			if (inflight2 > max_inflight2) max_inflight2 = inflight2;
		}
		if (!busy && dut->ddr_rd && wr_left) { printf("ERROR: read inside a write burst\n"); exit(2); }
		if (!busy && dut->ddr_we) write_beat();
		if (dut->ddr_rd && dut->ddr_we) { printf("ERROR: read and write at once\n"); exit(2); }
		dut->clk = 1;
		dut->eval();
		mcyc++;
		t_mem += MEM_PS;
	}

	void px_edge() {
		const Mode &m = mode;
		bool de = hx < m.hact && vy < m.vact;
		uint8_t rgb[3];
		dut->clk_px = 0;
		dut->eval();
		scaler_px(hx, vy, rgb);
		dut->i_rgb = de ? (rgb[0] << 16 | rgb[1] << 8 | rgb[2]) : 0;
		dut->i_de = de;
		dut->i_hs = hx >= m.hact + m.hfp && hx < m.hact + m.hfp + m.hsw;
		dut->i_vs = vy >= m.vact + m.vfp && vy < m.vact + m.vfp + m.vsw;
		dut->i_brd = 0;
		dut->clk_px = 1;
		dut->eval();
		pcyc++;
		t_px += m.px_ps;
		if (++hx == m.htot) { hx = 0; if (++vy == m.vtot) vy = 0; }
		capture();
	}

	// ALSA (sys/alsa.sv's side of the protocol): a request (address, then
	// the toggle) every 200 to 1,100 audio clocks once the previous one is
	// served; the data must be the memory's word, the ready within 10 us
	void aud_edge() {
		dut->clk_aud = 0;
		dut->eval();
		dut->clk_aud = 1;
		dut->eval();
		acyc++;
		t_aud += AUD_PS;
		if (alsa_wait && dut->alsa_ready) {
			uint64_t lat = acyc - alsa_t0;
			if (lat > alsa_lat_max) alsa_lat_max = lat;
			if (dut->alsa_data != mem.rd64(alsa_a)) {
				if (!alsa_bad) printf("ERROR: ALSA read %08x: %016llx, expected %016llx\n", alsa_a,
				                      (unsigned long long)dut->alsa_data, (unsigned long long)mem.rd64(alsa_a));
				alsa_bad++;
			}
			alsa_reads++;
			alsa_wait = false;
			alsa_due = acyc + 200 + rnd() % 900;
		}
		else if (!alsa_wait && acyc >= alsa_due) {
			alsa_a = ALSA_RING + alsa_next;
			alsa_next = (alsa_next + 8) % ALSA_RING_SIZE;
			dut->alsa_addr = alsa_a >> 3;
			dut->alsa_req ^= 1;
			alsa_t0 = acyc;
			alsa_wait = true;
		}
	}

	void step() {
		if (t_aud <= t_mem && t_aud <= t_px) aud_edge();
		else if (t_mem <= t_px) mem_edge();
		else px_edge();
	}

	void capture() {
		bool de = dut->o_de, vs = dut->o_vs;
		if (!prev_vs && vs) {               // vertical sync: a frame ended
			if (in_frame) {
				last_w = out_w;
				last_h = cap_y;
				last.swap(frame);
				frames_done++;
				frame_beats = beats;
				frame_beats2 = beats2;
				frame_spr[0] = spr_beats[0];
				frame_spr[1] = spr_beats[1];
			}
			beats = 0;
			beats2 = 0;
			spr_beats[0] = spr_beats[1] = 0;
			in_frame = true;
			cap_x = cap_y = 0;
			out_w = 0;
			frame.assign(MST_MAX_OUT_W * MST_MAX_OUT_H * 3, 0);
		}
		if (in_frame && de) {
			if (cap_x < MST_MAX_OUT_W && cap_y < MST_MAX_OUT_H) {
				uint8_t *p = &frame[3 * (cap_y * MST_MAX_OUT_W + cap_x)];
				p[0] = (uint8_t)(dut->o_rgb >> 16); p[1] = (uint8_t)(dut->o_rgb >> 8); p[2] = (uint8_t)dut->o_rgb;
			}
			cap_x++;
		}
		if (in_frame && prev_de && !de) {
			if (!out_w) out_w = cap_x;
			else if (cap_x != out_w) { printf("ERROR: line %u has %u pixels, not %u\n", cap_y, cap_x, out_w); exit(2); }
			cap_x = 0;
			cap_y++;
		}
		prev_de = de;
		prev_vs = vs;
	}

	// run until n more frames have been captured
	void frames(int n) {
		int target = frames_done + n;
		while (frames_done < target) step();
	}

	// run into the active part of a frame: memory and registers changed now
	// are read by the core after the next vertical sync, and the frame after
	// that is the first one drawn entirely from them
	void safe_point() {
		while (vy != 200) step();
	}

	void set_mode(const Mode &m) {
		// switch at the end of the current frame, like an HDMI mode change
		while (!(hx == 0 && vy == 0)) step();
		mode = m;
	}
};

// ---------------------------------------------------------------- scenarios

static int total_fail = 0;

// underrun count when the last frame started (see run_frames), or -1
static int64_t g_u0 = -1;

// the core is expected to have seen a torn table (its two reads of seq
// differed): the model sees an odd seq
static bool g_torn = false;

// run n frames; the last one is the one check() compares, and no line of
// it may be late (underrun)
static void run_frames(Bench &b, int n)
{
	if (n > 1) b.frames(n - 1);
	for (int i = 0; i < 20000; i++) b.step();   // the status block of that vertical sync
	g_u0 = mem.rd32(MST_STAT_ADDR + MST_S_UNDERRUNS);
	b.frames(1);
}

static void fill_random(uint32_t a, uint32_t n)
{
	for (uint32_t i = 0; i < n; i++) mem.wr(a + i, (uint8_t)rnd());
}

static void write_desc(const mst_desc &d)
{
	uint8_t raw[MST_DESC_SIZE], l2[MST_L2_SIZE];
	mst_desc_pack(&d, raw);
	for (uint32_t i = 0; i < MST_DESC_SIZE; i++) mem.wr(MST_DESC_ADDR + i, raw[i]);
	// 1.7: layer 2's descriptor, read by the core only with MST_FLAG_LAYER2
	mst_layer2_pack(&d, l2);
	for (uint32_t i = 0; i < MST_L2_SIZE; i++) mem.wr(MST_L2_ADDR + i, l2[i]);
}

static void clear_desc()
{
	for (uint32_t i = 0; i < MST_DESC_SIZE; i++) mem.wr(MST_DESC_ADDR + i, 0);
}

// compare the last captured frame with the model; returns the config used
static mst_config check(Bench &b, const char *name, const mst_lfb &lfb, int fb_shown,
                        uint32_t hdmi_w, uint32_t hdmi_h, const mst_config *prev)
{
	mst_frame f;
	memset(&f, 0, sizeof(f));
	f.out_w = hdmi_w;
	f.out_h = hdmi_h;
	f.lfb = lfb;
	f.fb_shown = fb_shown;
	f.rd = model_rd;
	f.scaler = model_scaler;

	mst_config cfg;
	uint32_t seq = mem.rd32(MST_DESC_ADDR + MST_OFF_SEQ);
	if (g_torn) mem.wr32(MST_DESC_ADDR + MST_OFF_SEQ, seq | 1);
	mst_ref_config(&f, prev, &cfg);
	mem.wr32(MST_DESC_ADDR + MST_OFF_SEQ, seq);
	std::vector<uint8_t> ref(f.out_w * f.out_h * 3);
	mst_ref_compose(&f, &cfg, ref.data());

	// let the core write the status block of the vertical sync that ended
	// the captured frame
	for (int i = 0; i < 60000; i++) b.step();

	int bad = 0;
	if (b.last_w != f.out_w || b.last_h != f.out_h) {
		printf("[%s] FAIL output size %ux%u, expected %ux%u\n", name, b.last_w, b.last_h, f.out_w, f.out_h);
		bad++;
	}
	for (uint32_t y = 0; y < f.out_h && y < b.last_h; y++)
		for (uint32_t x = 0; x < f.out_w && x < b.last_w; x++) {
			const uint8_t *e = &ref[3 * (y * f.out_w + x)];
			const uint8_t *g = &b.last[3 * (y * MST_MAX_OUT_W + x)];
			if (memcmp(e, g, 3)) {
				if (bad < 10)
					printf("[%s] pixel %u,%u: got %02x%02x%02x expected %02x%02x%02x\n",
					       name, x, y, g[0], g[1], g[2], e[0], e[1], e[2]);
				bad++;
			}
		}

	// status block
	uint32_t st = MST_STAT_ADDR;
	if (mem.rd32(st + MST_S_CHECKSUM) != mst_frame_checksum(ref.data(), f.out_w, f.out_h)) {
		std::vector<uint8_t> g(f.out_w * f.out_h * 3);
		for (uint32_t y = 0; y < f.out_h; y++) memcpy(&g[3 * y * f.out_w], &b.last[3 * y * MST_MAX_OUT_W], 3 * f.out_w);
		printf("[%s] FAIL status checksum %08x, expected %08x (captured frame %08x), status frame %u\n", name,
		       mem.rd32(st + MST_S_CHECKSUM), mst_frame_checksum(ref.data(), f.out_w, f.out_h),
		       mst_frame_checksum(g.data(), f.out_w, f.out_h), mem.rd32(st + MST_S_FRAME));
		bad++;
	}
	if (mem.rd32(st + MST_S_CHECKSUM) == 0) {
		printf("[%s] FAIL status checksum 00000000\n", name);
		bad++;
	}
	if (mem.rd32(st + MST_S_MAGIC) != MST_STAT_MAGIC || mem.rd32(st + MST_S_VERSION) != MST_CORE_VERSION) {
		printf("[%s] FAIL status magic/version\n", name);
		bad++;
	}
	if ((mem.rd32(st + MST_S_STATE) & ST_MASK) != cfg.state) {
		printf("[%s] FAIL status state %03x, expected %03x\n", name, mem.rd32(st + MST_S_STATE) & ST_MASK, cfg.state);
		bad++;
	}
	uint32_t clr_bits = mem.rd32(st + MST_S_STATE) & (MST_ST_DDR_CLEARED | MST_ST_SDR_CLEARED);
	if (((clr_bits & MST_ST_DDR_CLEARED) && !b.dut->clr_done) || ((clr_bits & MST_ST_SDR_CLEARED) && !b.dut->sdram_done)) {
		printf("[%s] FAIL status clear bits %04x, the clears' done %d %d\n", name, clr_bits, b.dut->clr_done,
		       b.dut->sdram_done);
		bad++;
	}
	if (mem.rd32(st + MST_S_OUT_SIZE) != (f.out_w | f.out_h << 16)) {
		printf("[%s] FAIL status output size %08x\n", name, mem.rd32(st + MST_S_OUT_SIZE));
		bad++;
	}
	if (g_u0 >= 0 && mem.rd32(st + MST_S_UNDERRUNS) != (uint32_t)g_u0) {
		printf("[%s] FAIL %u underrun lines in the frame\n", name, mem.rd32(st + MST_S_UNDERRUNS) - (uint32_t)g_u0);
		bad++;
	}
	g_u0 = -1;
	// (2.0: a table's sprite block is ignored, its sources never read)
	if (b.spr_bursts[0] || b.spr_bursts[1]) {
		printf("[%s] FAIL the sprites' sources read: %llu + %llu bursts\n", name,
		       (unsigned long long)b.spr_bursts[0], (unsigned long long)b.spr_bursts[1]);
		bad++;
	}
	double span = (double)(b.mcyc - b.tight_from + 1);
	printf("[%s] %s: %ux%u, %d mismatches, checksum %08x, frame %u, underruns %u, state %02x, DDR reads %.0f + %.0f MB/s at 60 Hz, "
	       "short of lines %.2f %% + %.2f %%\n",
	       name, bad ? "FAIL" : "ok", f.out_w, f.out_h, bad, mem.rd32(st + MST_S_CHECKSUM), mem.rd32(st + MST_S_FRAME),
	       mem.rd32(st + MST_S_UNDERRUNS), mem.rd32(st + MST_S_STATE) & 0xFF, b.frame_beats * 8 * 60 / 1e6,
	       b.frame_beats2 * 8 * 60 / 1e6, 100.0 * b.tight[0] / span, 100.0 * b.tight[1] / span);
	b.tight[0] = b.tight[1] = 0;
	b.tight_from = b.mcyc;
	total_fail += bad ? 1 : 0;
	return cfg;
}

// late lines: with lines missing (underruns), each output row of the last
// frame must be the model's row, or the model's row without the layers
// that were late; a row where only the video was late must still show the
// UI and the background (one readiness per layer). Returns the rows
// drawn without their video but with the UI.
static int check_late(Bench &b, const char *name, const mst_lfb &lfb, uint32_t hdmi_w, uint32_t hdmi_h,
                      const mst_config *prev)
{
	mst_frame f;
	memset(&f, 0, sizeof(f));
	f.out_w = hdmi_w;
	f.out_h = hdmi_h;
	f.lfb = lfb;
	f.fb_shown = 1;
	f.rd = model_rd;
	f.scaler = model_scaler;

	mst_config cfg, c;
	mst_ref_config(&f, prev, &cfg);
	std::vector<uint8_t> ref[4];
	for (int k = 0; k < 4; k++) {   // bit 0: no video, bit 1: no UI
		c = cfg;
		if (k & 1) c.video.enable = 0;
		if (k & 2) c.layer[0].enable = 0;
		ref[k].resize(f.out_w * f.out_h * 3);
		mst_ref_compose(&f, &c, ref[k].data());
	}
	int bad = 0, late[4] = { 0, 0, 0, 0 };
	for (uint32_t y = 0; y < f.out_h; y++) {
		int k;
		for (k = 0; k < 4; k++) {
			bool same = true;
			for (uint32_t x = 0; x < f.out_w && same; x++)
				same = !memcmp(&ref[k][3 * (y * f.out_w + x)], &b.last[3 * (y * MST_MAX_OUT_W + x)], 3);
			if (same) break;
		}
		if (k == 4) {
			if (bad < 5) printf("[%s] row %u is none of the model's rows\n", name, y);
			bad++;
		}
		else late[k]++;
	}
	printf("[%s] %s: rows as the model %d, without the video %d, without the UI %d, without both %d\n", name,
	       bad || !late[1] ? "FAIL" : "ok", late[0], late[1], late[2], late[3]);
	total_fail += (bad || !late[1]) ? 1 : 0;
	return late[1];
}

// 2.2: the underrun events since the counts eu0 and ec0, after a port
// refusing commands for 7,000 clocks at a time: the last four (at most)
// are runs of late lines of the layers they show, inside the frame, one
// port's wait as long as a stall, `rast` as the bench drove it; with no
// event overwritten (`exact`), their lines are the counter's and one of
// them is a late video line
static void check_events(Bench &b, const char *name, uint32_t eu0, uint32_t ec0, bool rast, bool exact)
{
	(void)b;
	uint32_t st = MST_STAT_ADDR;
	uint32_t lines = mem.rd32(st + MST_S_UNDERRUNS) - eu0, n = mem.rd32(st + MST_S_EV_COUNT) - ec0;
	int bad = 0;
	bool video = false;
	uint32_t sum = 0, wait_max = 0, first = n > MST_EV_SLOTS ? n - MST_EV_SLOTS : 0;
	if (!n || !lines) { printf("[%s] no event (%u lines)\n", name, lines); bad++; }
	if (exact && n > MST_EV_SLOTS) { printf("[%s] %u events, more than the slots\n", name, n); bad++; }
	for (uint32_t k = first; k < n; k++) {
		uint32_t e = st + MST_S_EVENTS + ((ec0 + k) % MST_EV_SLOTS) * MST_EV_BYTES;
		uint32_t w0 = mem.rd32(e), fr = mem.rd32(e + 4), w2 = mem.rd32(e + 8), w3 = mem.rd32(e + 12);
		printf("[%s] event %u: frame %u line %u, %u lines, late %x of %x, waits %u / %u clocks, fetching %u (state %u)%s%s\n",
		       name, ec0 + k, fr, MST_EV_LINE(w0), MST_EV_LINES(w0), MST_EV_LATE(w0), MST_EV_NEED(w0),
		       MST_EV_WAIT1(w2), MST_EV_WAIT2(w2), MST_EV_FETCH(w3), MST_EV_STATE(w3),
		       w3 & MST_EV_HALF ? ", half" : "", w3 & MST_EV_RAST ? ", rasterizer" : "");
		sum += MST_EV_LINES(w0);
		if (MST_EV_WAIT1(w2) > wait_max) wait_max = MST_EV_WAIT1(w2);
		if (MST_EV_LATE(w0) & MST_EV_VIDEO) video = true;
		if (!MST_EV_LINES(w0) || MST_EV_LINE(w0) + MST_EV_LINES(w0) > 1080 || !MST_EV_LATE(w0) ||
		    (MST_EV_LATE(w0) & ~MST_EV_NEED(w0)) || !(w3 & MST_EV_RAST) != !rast || fr == 0 ||
		    fr > mem.rd32(st + MST_S_FRAME))
			bad++;
	}
	if (wait_max < 3000) { printf("[%s] longest wait %u clocks\n", name, wait_max); bad++; }
	if (exact ? sum != lines || !video : sum > lines) {
		printf("[%s] %u lines in the events, %u counted%s\n", name, sum, lines, video ? "" : ", no late video line");
		bad++;
	}
	printf("[%s] %s: %u events, %u lines in the last %u (counter %u)\n", name, bad ? "FAIL" : "ok", n, sum,
	       n - first, lines);
	total_fail += bad ? 1 : 0;
}

int main(int argc, char **argv)
{
	Verilated::commandArgs(argc, argv);
	setvbuf(stdout, nullptr, _IOLBF, 0);
	// the 2.0 core: no sprite layer, the tables' sprite blocks ignored
	mst_ref_set_sprites(0);
	Bench b;

	const uint32_t LFB = 0x22001000u;
	const uint32_t BUF0 = MST_BUF0_ADDR, BUF1 = MST_BUF1_ADDR;

	uint32_t hw = 1920, hh = 1080;

	// Main's console framebuffer: 640x360, 32 bpp RGB order (0x16), x3
	mst_lfb lfb;
	memset(&lfb, 0, sizeof(lfb));
	lfb.en = 1; lfb.fmt = 0x16; lfb.base = LFB; lfb.width = 640; lfb.height = 360; lfb.stride = 640 * 4;
	lfb.hmin = 0; lfb.hmax = 1919; lfb.vmin = 0; lfb.vmax = 1079;
	fill_random(LFB, 640 * 360 * 4);
	fill_random(ALSA_RING, ALSA_RING_SIZE);
	clear_desc();
	b.set_lfb(lfb, 1);

	// 1. no descriptor: Main's framebuffer, opaque, x3
	run_frames(b, 3);
	mst_config prev = check(b, "default x3", lfb, 1, hw, hh, nullptr);

	// 2. Main's framebuffer off: the noise background
	b.safe_point();
	lfb.en = 0;
	b.set_lfb(lfb, 0);
	run_frames(b, 2);
	prev = check(b, "noise", lfb, 0, hw, hh, nullptr);

	// 3. descriptor: UI over video over background over a colour
	b.safe_point();
	lfb.en = 1;
	b.set_lfb(lfb, 1);
	{
		mst_desc d;
		memset(&d, 0, sizeof(d));
		d.seq = 2;
		d.flags = MST_FLAG_ENABLE;
		d.bg_color = 0x102030;
		d.lfb_guard = 640 | 360u << 16;
		d.ui.enable = 1; d.ui.follow_lfb = 1; d.ui.fmt = MST_FMT_ARGB8888; d.ui.opacity = 200;
		// background: RGB565 480x270, x4, at the end of the cores' DDR3
		// (1.4)
		const uint32_t hi_bg = 0x40000000u - 480 * 270 * 2;
		d.bg.enable = 1; d.bg.fmt = MST_FMT_RGB565; d.bg.opacity = 255;
		d.bg.base = hi_bg; d.bg.stride = 480 * 2; d.bg.src_w = 480; d.bg.src_h = 270;
		d.bg.dst_x = 0; d.bg.dst_y = 0; d.bg.dst_w = 1920; d.bg.dst_h = 1080;
		mst_scale_nearest(480, 1920, &d.bg.step_x, &d.bg.offs_x);
		mst_scale_nearest(270, 1080, &d.bg.step_y, &d.bg.offs_y);
		fill_random(hi_bg, 480 * 270 * 2);
		fill_random(BUF1, 482 * 271 * 2);
		// video: I420 160x120 -> 400x300 at (100, 50), chroma centre-sited
		mst_video_layer &v = d.video;
		v.enable = 1; v.opacity = 255;
		v.src_w = 160; v.src_h = 120; v.stride_y = 160; v.stride_c = 80;
		v.base_y = BUF0; v.base_u = BUF0 + 0x10000; v.base_v = BUF0 + 0x20000;
		v.dst_x = 100; v.dst_y = 50; v.dst_w = 400; v.dst_h = 300;
		mst_scale_centered(160, 400, &v.step_x, &v.offs_x);
		mst_scale_centered(120, 300, &v.step_y, &v.offs_y);
		v.cstep_x = v.step_x / 2; v.coffs_x = v.offs_x / 2 - 16384;
		v.cstep_y = v.step_y / 2; v.coffs_y = v.offs_y / 2 - 16384;
		v.csc = mst_csc_bt601_limited;
		fill_random(BUF0, 160 * 120);
		fill_random(BUF0 + 0x10000, 80 * 60);
		fill_random(BUF0 + 0x20000, 80 * 60);
		write_desc(d);
		run_frames(b, 2);
		prev = check(b, "layers", lfb, 1, hw, hh, nullptr);

		// 4. video above a premultiplied UI, odd strides and offsets,
		//    video downscaled 1.5x, background ARGB1555 with R/B swapped
		b.safe_point();
		d.seq = 4;
		d.flags = MST_FLAG_ENABLE | MST_FLAG_VIDEO_ABOVE_UI;
		d.ui.fmt = MST_FMT_PARGB8888; d.ui.opacity = 255;
		// premultiplied content: colour <= alpha
		for (uint32_t i = 0; i < 640 * 360; i++) {
			uint32_t a = LFB + 4 * i;
			uint8_t al = mem.rd(a + 3);
			for (int c = 0; c < 3; c++) mem.wr(a + c, (uint8_t)(mem.rd(a + c) % (al + 1)));
		}
		d.bg.fmt = MST_FMT_ARGB1555; d.bg.swap_rb = 1; d.bg.opacity = 160;
		d.bg.base = BUF1 + 2; d.bg.stride = 482 * 2;
		d.bg.dst_x = 37; d.bg.dst_y = 11; d.bg.dst_w = 1500; d.bg.dst_h = 1000;
		d.bg.step_x = 20000; d.bg.offs_x = -70000; d.bg.step_y = 17000; d.bg.offs_y = 5000;
		v.src_w = 301; v.src_h = 203; v.stride_y = 307; v.stride_c = 157;
		v.base_y = BUF0 + 3; v.base_u = BUF0 + 0x10000 + 5; v.base_v = BUF0 + 0x20000 + 1;
		v.dst_x = 900; v.dst_y = 400; v.dst_w = 200; v.dst_h = 135; v.opacity = 180;
		mst_scale_centered(301, 200, &v.step_x, &v.offs_x);
		mst_scale_centered(203, 135, &v.step_y, &v.offs_y);
		v.cstep_x = v.step_x / 2; v.coffs_x = v.offs_x / 2;            // left-sited
		v.cstep_y = v.step_y / 2; v.coffs_y = v.offs_y / 2 - 16384;
		v.csc = mst_csc_bt709_limited;
		fill_random(BUF0, 0x30000);
		write_desc(d);
		run_frames(b, 2);
		prev = check(b, "premul, video above, odd strides", lfb, 1, hw, hh, &prev);

		// 5. torn descriptor (odd sequence): the previous configuration stays
		b.safe_point();
		mst_desc t = d;
		t.seq = 5;
		t.bg_color = 0xFF00FF;
		t.video.dst_x = 10;
		write_desc(t);
		run_frames(b, 2);
		// the model sees the torn table too and keeps prev
		prev = check(b, "torn", lfb, 1, hw, hh, &prev);

		// 6. guard mismatch: back to Main's framebuffer alone
		b.safe_point();
		d.seq = 6;
		d.lfb_guard = 1280 | 720u << 16;
		write_desc(d);
		run_frames(b, 2);
		prev = check(b, "guard", lfb, 1, hw, hh, &prev);

		// 7. 720p output, Main's 1280x720 RGB565 framebuffer 1:1, UI follows
		//    Main's window, video 640x360 upscaled 2x full screen under it
		b.set_mode(M720);
		hw = 1280; hh = 720;
		lfb.fmt = 0x14; lfb.width = 1280; lfb.height = 720; lfb.stride = 1280 * 2;
		lfb.hmin = 0; lfb.hmax = 1279; lfb.vmin = 0; lfb.vmax = 719;
		b.set_lfb(lfb, 1);
		d.seq = 8;
		d.flags = MST_FLAG_ENABLE;
		d.lfb_guard = 0;
		d.ui.dst_w = d.ui.dst_h = 0;   // Main's window
		d.ui.fmt = MST_FMT_ARGB8888;   // ignored for a 16 bpp LFB
		d.bg.enable = 0;
		v.src_w = 640; v.src_h = 360; v.stride_y = 640; v.stride_c = 320;
		v.base_y = BUF0; v.base_u = BUF0 + 0x40000; v.base_v = BUF0 + 0x80000;
		v.dst_x = 0; v.dst_y = 0; v.dst_w = 1280; v.dst_h = 720; v.opacity = 255;
		mst_scale_centered(640, 1280, &v.step_x, &v.offs_x);
		mst_scale_centered(360, 720, &v.step_y, &v.offs_y);
		v.cstep_x = v.step_x / 2; v.coffs_x = v.offs_x / 2 - 16384;
		v.cstep_y = v.step_y / 2; v.coffs_y = v.offs_y / 2 - 16384;
		fill_random(BUF0, 0xC0000);
		fill_random(LFB, 1280 * 720 * 2);
		write_desc(d);
		run_frames(b, 3);
		prev = check(b, "720p rgb565 ui", lfb, 1, hw, hh, &prev);

		// 8. full HD, 1:1 ARGB UI and a 1280x720 video: the bandwidth case
		b.set_mode(M1080);
		hw = 1920; hh = 1080;
		lfb.fmt = 0x16; lfb.width = 1920; lfb.height = 1080; lfb.stride = 1920 * 4;
		lfb.hmin = 0; lfb.hmax = 1919; lfb.vmin = 0; lfb.vmax = 1079;
		b.set_lfb(lfb, 1);
		fill_random(LFB, 1920 * 1080 * 4);
		d.seq = 10;
		d.ui.fmt = MST_FMT_ARGB8888; d.ui.opacity = 255;
		v.src_w = 1280; v.src_h = 720; v.stride_y = 1280; v.stride_c = 640;
		v.base_y = BUF0; v.base_u = BUF0 + 0xE1000; v.base_v = BUF0 + 0x119400;
		v.dst_x = 0; v.dst_y = 0; v.dst_w = 1920; v.dst_h = 1080;
		mst_scale_centered(1280, 1920, &v.step_x, &v.offs_x);
		mst_scale_centered(720, 1080, &v.step_y, &v.offs_y);
		v.cstep_x = v.step_x / 2; v.coffs_x = v.offs_x / 2 - 16384;
		v.cstep_y = v.step_y / 2; v.coffs_y = v.offs_y / 2 - 16384;
		fill_random(BUF0, 0x160000);
		write_desc(d);
		// the DDR3 clear starts (the core's reset released) under this
		// scenario, and starts over after a hold of 2,000 clocks 1.5 M
		// clocks later; the SDRAM clear is done
		b.clr_start = b.mcyc;
		b.hold_at = b.mcyc + 1500000;
		b.hold_len = 2000;
		b.dut->sdram_done = 1;
		b.busy_pct = 10; b.gap_pct = 5; b.lat_min = 20; b.lat_max = 80;
		// stress: MST_BUSY / MST_GAP (percent) and MST_LAT (max latency in clocks)
		if (getenv("MST_BUSY")) b.busy_pct = atoi(getenv("MST_BUSY"));
		if (getenv("MST_GAP")) b.gap_pct = atoi(getenv("MST_GAP"));
		if (getenv("MST_LAT")) b.lat_max = atoi(getenv("MST_LAT"));
		b.frames(3);
		uint32_t u0 = mem.rd32(MST_STAT_ADDR + MST_S_UNDERRUNS);
		run_frames(b, 2);
		prev = check(b, "1080p argb ui + 720p video", lfb, 1, hw, hh, &prev);
		uint32_t u1 = mem.rd32(MST_STAT_ADDR + MST_S_UNDERRUNS);
		if (u1 != u0) {
			printf("[1080p] FAIL %u underrun lines\n", u1 - u0);
			total_fail++;
		}

		// 8b - 8e (1.5). A background of the full width under the 1:1 1080p
		//     UI, read through the second port: XRGB8888 1921x1081 in the
		//     cores' DDR3, bilinear, at a sub-pixel camera position (the
		//     page of a slide), under the UI and the 720p video (port 1:
		//     about 10.7 KB a line, port 2: 7.7 KB); one port alone
		//     (12.6 KB a line at most) could not carry both
		{
			const uint32_t pg = HI_BASE;
			fill_random(pg, 1921 * 1081 * 4);
			d.seq += 2;
			d.bg.enable = 1; d.bg.fmt = MST_FMT_XRGB8888; d.bg.swap_rb = 0; d.bg.opacity = 255; d.bg.bilinear = 1;
			d.bg.base = pg; d.bg.stride = 1921 * 4; d.bg.src_w = 1921; d.bg.src_h = 1081;
			d.bg.dst_x = 0; d.bg.dst_y = 0; d.bg.dst_w = 1920; d.bg.dst_h = 1080;
			d.bg.step_x = 0x10000; d.bg.step_y = 0x10000; d.bg.offs_x = 0x5A3C; d.bg.offs_y = 0xC271;
			// the UI partly transparent, so that the background shows
			for (uint32_t i = 0; i < 1920 * 1080; i++) mem.wr(LFB + 4 * i + 3, (uint8_t)(rnd() & 0x7F));
			write_desc(d);
			run_frames(b, 2);
			prev = check(b, "1080p ui + 720p video + 1080p xrgb bilinear background", lfb, 1, hw, hh, &prev);

			// the same background with the video off: the UI's port and the
			// background's at about 498 MB/s each
			d.seq += 2;
			v.enable = 0;
			d.bg.offs_x = -0x2000; d.bg.offs_y = 0x10000 * 3 / 4;
			write_desc(d);
			run_frames(b, 2);
			prev = check(b, "1080p ui + 1080p xrgb bilinear background", lfb, 1, hw, hh, &prev);

			// premultiplied ARGB, R/B swapped, scaled up 1.5x centred, partly
			// off the left and top edges, at opacity 200
			d.seq += 2;
			d.bg.fmt = MST_FMT_PARGB8888; d.bg.swap_rb = 1; d.bg.opacity = 200;
			for (uint32_t i = 0; i < 1281 * 721; i++) {
				uint32_t a = pg + 4 * i;
				uint8_t al = mem.rd(a + 3);
				for (int c = 0; c < 3; c++) mem.wr(a + c, (uint8_t)(mem.rd(a + c) % (al + 1)));
			}
			d.bg.stride = 1281 * 4; d.bg.src_w = 1281; d.bg.src_h = 721;
			d.bg.dst_x = 3; d.bg.dst_y = 5; d.bg.dst_w = 1900; d.bg.dst_h = 1070;
			mst_scale_centered(1281, 1922, &d.bg.step_x, &d.bg.offs_x);
			mst_scale_centered(721, 1082, &d.bg.step_y, &d.bg.offs_y);
			d.bg.offs_x -= 0x24000; d.bg.offs_y -= 0x18000;
			write_desc(d);
			run_frames(b, 2);
			prev = check(b, "premultiplied bilinear background x1.5, swapped, off the edges", lfb, 1, hw, hh, &prev);

			// RGB565 and ARGB1555 bilinear, shrunk 3x vertically and 1.7x
			// horizontally (two source lines per output line, three lines
			// apart), with odd bases and strides
			static const struct { unsigned fmt; const char *name; } sh[] = {
				{ MST_FMT_RGB565, "rgb565 bilinear background shrunk 3x" },
				{ MST_FMT_ARGB1555, "argb1555 bilinear background shrunk 3x" },
			};
			for (const auto &c : sh) {
				d.seq += 2;
				d.bg.fmt = c.fmt; d.bg.swap_rb = 0; d.bg.opacity = 255;
				d.bg.base = pg + 6; d.bg.stride = 1700 * 2 + 10; d.bg.src_w = 1700; d.bg.src_h = 1080;
				d.bg.dst_x = 100; d.bg.dst_y = 300; d.bg.dst_w = 1000; d.bg.dst_h = 360;
				mst_scale_centered(1700, 1000, &d.bg.step_x, &d.bg.offs_x);
				mst_scale_centered(1080, 360, &d.bg.step_y, &d.bg.offs_y);
				write_desc(d);
				run_frames(b, 2);
				prev = check(b, c.name, lfb, 1, hw, hh, &prev);
			}

			// the nearest background of 1.4 and earlier on the same page
			// (BILINEAR clear): pixels as before 1.5
			d.seq += 2;
			d.bg.fmt = MST_FMT_XRGB8888; d.bg.bilinear = 0;
			d.bg.base = pg; d.bg.stride = 1921 * 4; d.bg.src_w = 1921; d.bg.src_h = 1081;
			d.bg.dst_x = 0; d.bg.dst_y = 0; d.bg.dst_w = 1920; d.bg.dst_h = 1080;
			d.bg.step_x = 0x10000; d.bg.step_y = 0x10000; d.bg.offs_x = 0x5A3C; d.bg.offs_y = 0xC271;
			write_desc(d);
			run_frames(b, 2);
			prev = check(b, "1080p ui + 1080p xrgb nearest background", lfb, 1, hw, hh, &prev);

			// 8m - 8p (1.7). Layer 2, the background's twin right over it:
			//     a cross-fade of two 1280x720 XRGB8888 pictures stretched
			//     1.5x (a system carousel's backgrounds), the outgoing one
			//     in the background fading out, the incoming one in layer 2
			//     fading in and 24 pixels into its slide, under the 1:1
			//     UI: port 2 about 6.8 KB a line, 10.2 KB at most
			{
				const uint32_t pa = pg, pb = pg + 0x400000u;
				const mst_rgb_layer keep_bg = d.bg;
				mst_rgb_layer pic;
				memset(&pic, 0, sizeof(pic));
				pic.enable = 1; pic.fmt = MST_FMT_XRGB8888; pic.bilinear = 1;
				pic.stride = 1280 * 4; pic.src_w = 1280; pic.src_h = 720;
				pic.dst_x = 0; pic.dst_y = 0; pic.dst_w = 1920; pic.dst_h = 1080;
				mst_scale_centered(1280, 1920, &pic.step_x, &pic.offs_x);
				mst_scale_centered(720, 1080, &pic.step_y, &pic.offs_y);
				d.seq += 2;
				d.flags |= MST_FLAG_LAYER2;
				d.bg = pic; d.bg.base = pa; d.bg.opacity = 0x77;
				d.layer2 = pic; d.layer2.base = pb; d.layer2.opacity = 0x87;
				d.layer2.dst_x = 24; d.layer2.dst_w = 1896;
				write_desc(d);
				run_frames(b, 2);
				prev = check(b, "1.7 cross-fade: 1280x720 background + layer 2, 1:1 ui", lfb, 1, hw, hh, &prev);

				// the same with the 720p video over both (port 1 about 10.7 KB a line)
				d.seq += 2;
				v.enable = 1;
				d.layer2.dst_x = 7; d.layer2.dst_w = 1913; d.layer2.offs_x += 0x5000;
				write_desc(d);
				run_frames(b, 2);
				prev = check(b, "1.7 cross-fade under the 720p video and the ui", lfb, 1, hw, hh, &prev);

				// the next step: the pictures swap layers, layer 2 swapped
				// R/B, premultiplied, sliding out of the left edge (clipped
				// by its offset), with VIDEO_ABOVE_UI
				d.seq += 2;
				d.flags |= MST_FLAG_VIDEO_ABOVE_UI;
				d.bg.base = pb; d.bg.opacity = 255;
				d.layer2.base = pa; d.layer2.opacity = 0x40; d.layer2.fmt = MST_FMT_PARGB8888; d.layer2.swap_rb = 1;
				d.layer2.dst_x = 0; d.layer2.dst_w = 1900; d.layer2.offs_x = pic.offs_x + 20 * (int32_t)pic.step_x;
				write_desc(d);
				run_frames(b, 2);
				prev = check(b, "1.7 swapped pictures, premultiplied layer 2 off the left edge, video above", lfb, 1,
				             hw, hh, &prev);

				// layer 2 outside the regions: left out, state bit 15
				d.seq += 2;
				d.flags &= ~MST_FLAG_VIDEO_ABOVE_UI;
				d.layer2.fmt = MST_FMT_XRGB8888; d.layer2.swap_rb = 0;
				d.layer2.base = 0x21000000u;
				write_desc(d);
				run_frames(b, 2);
				prev = check(b, "1.7 layer 2 outside the regions", lfb, 1, hw, hh, &prev);
				if (!(prev.state & MST_ST_REJ_LAYER2)) {
					printf("[layer 2] FAIL no state bit 15\n");
					total_fail++;
				}

				// without the flag a valid layer 2 at 0x200 is ignored (a
				// writer of 1.6)
				d.seq += 2;
				d.layer2.base = pb;
				d.flags &= ~MST_FLAG_LAYER2;
				write_desc(d);
				run_frames(b, 2);
				prev = check(b, "1.7 layer 2 without its flag: ignored", lfb, 1, hw, hh, &prev);

				// back to the page of 8b for what follows
				d.seq += 2;
				v.enable = 0;
				d.bg = keep_bg;
				memset(&d.layer2, 0, sizeof(d.layer2));
				write_desc(d);
			}

			// 8f - 8l (1.6). The sprite layer's tables, under the DDR3 clear,
			//     with the page on port 2 and the UI on port 1 as above: the
			//     2.0 core ignores their sprite blocks (no sprite drawn, no
			//     source read, state bits 13 and 14 clear)
			{
				const uint32_t blk = HI_BASE + 0x800000u;     // the sprite block
				const uint32_t src = HI_BASE + 0x810000u;     // sources
				auto spr_put = [&](int i, const mst_sprite &sp) {
					uint8_t raw[MST_SPR_SIZE];
					mst_sprite_pack(&sp, raw);
					for (uint32_t k = 0; k < MST_SPR_SIZE; k++) mem.wr(blk + i * MST_SPR_SIZE + k, raw[k]);
				};
				auto spr_reg = [&](const mst_sprite &sp) {
					b.spr_src.push_back({ sp.base, sp.src_h * sp.stride, sp.stride });
				};
				auto premul = [&](uint32_t a, uint32_t n) {   // n ARGB8888 pixels
					for (uint32_t i = 0; i < n; i++) {
						uint8_t al = mem.rd(a + 4 * i + 3);
						for (int c = 0; c < 3; c++) mem.wr(a + 4 * i + c, (uint8_t)(mem.rd(a + 4 * i + c) % (al + 1)));
					}
				};
				// four palettes, the last premultiplied
				fill_random(blk + MST_SPR_PAL_OFF, MST_SPR_PAL_MAX * MST_SPR_PAL_SIZE);
				premul(blk + MST_SPR_PAL_OFF + 3 * MST_SPR_PAL_SIZE, 256);

				// 8f. A carousel: the bilinear page at a sub-pixel position,
				//     the 720p video and the 1:1 UI, five logos of 480x167
				//     scaled 0.6 to 1.2 at sub-pixel positions, palettized
				//     (straight and premultiplied) and one ARGB4444, their
				//     rows end to end (stride = row: merged bursts)
				static const struct { uint32_t x, w, h; uint32_t step; int32_t ox, oy; unsigned fmt, pal, op; } lg[5] = {
					{ 10, 400, 139, 0x13333, 0, 0x2000, MST_FMT_PAL8, 0, 255 },
					{ 420, 480, 166, 0x10000, 0x4000, 0x8000, MST_FMT_PPAL8, 3, 200 },
					{ 905, 576, 200, 0xD555, -0x2000, 0x3000, MST_FMT_PAL8, 1, 128 },
					{ 1490, 300, 104, 0x1999A, 0x1000, 0, MST_FMT_ARGB4444, 0, 255 },
					{ 1795, 200, 167, 0x10000, 0, 0x7000, MST_FMT_PAL8, 2, 90 },
				};
				b.spr_src.clear();
				for (int i = 0; i < 5; i++) {
					mst_sprite sp;
					memset(&sp, 0, sizeof(sp));
					sp.enable = 1; sp.fmt = lg[i].fmt; sp.pal = lg[i].pal; sp.opacity = lg[i].op; sp.bilinear = 1;
					sp.src_w = 480; sp.src_h = 167; sp.stride = 480 * mst_sprite_bpp(sp.fmt);
					sp.base = src + i * 0x30000u;
					sp.dst_x = lg[i].x; sp.dst_y = 400; sp.dst_w = lg[i].w; sp.dst_h = lg[i].h;
					sp.step_x = sp.step_y = lg[i].step; sp.offs_x = lg[i].ox; sp.offs_y = lg[i].oy;
					fill_random(sp.base, sp.src_h * sp.stride);
					spr_put(i, sp);
					spr_reg(sp);
				}
				d.seq += 2;
				d.bg.bilinear = 1; d.bg.offs_x = 0x3A10; d.bg.offs_y = 0x8E00;
				v.enable = 1;
				d.spr_list = blk; d.spr_count = 5; d.spr_npal = 4;
				write_desc(d);
				run_frames(b, 2);
				prev = check(b, "carousel: page + 720p video + ui + 5 sprites", lfb, 1, hw, hh, &prev);
				if (b.spr_bursts[0] || b.spr_bursts[1]) {
					printf("[carousel] FAIL the 2.0 core read the sprites' sources\n");
					total_fail++;
				}

				// 8g. Bandwidth: 8 ARGB4444 sprites on every line, 500 pixels
				//     shrunk to 238 (1,000 bytes a row each: 8 KB a line on top
				//     of the page's 7.7 KB and the UI's 7.7 KB)
				{
					const uint32_t hsrc = BUF0 + 0x200000u;
					fill_random(hsrc, 500 * 1081 * 2);
					b.spr_src.clear();
					for (int i = 0; i < 8; i++) {
						mst_sprite sp;
						memset(&sp, 0, sizeof(sp));
						sp.enable = 1; sp.fmt = MST_FMT_ARGB4444; sp.opacity = 255; sp.bilinear = 1; sp.swap_rb = i & 1;
						sp.base = hsrc; sp.stride = 1000; sp.src_w = 500; sp.src_h = 1081;
						sp.dst_x = 240 * i; sp.dst_y = 0; sp.dst_w = 238; sp.dst_h = 1080;
						mst_scale_centered(500, 238, &sp.step_x, &sp.offs_x);
						sp.step_y = 0x10000; sp.offs_y = 0x5000;
						spr_put(i, sp);
					}
					b.spr_src.push_back({ hsrc, 1081 * 1000, 1000 });
					d.seq += 2;
					v.enable = 0;
					d.spr_count = 8;
					write_desc(d);
					run_frames(b, 2);
					prev = check(b, "8 sprites a line over the page and the ui", lfb, 1, hw, hh, &prev);
				}

				// 8h. Every format, nearest and bilinear, swapped, odd bases and
				//     strides, scaled up and down, offsets off the source; ten
				//     sprites on one band (the ninth and tenth left out); a
				//     sprite cutting another, two starting together; three
				//     left out (below the regions, a row of 1,200 bytes, its
				//     palette not loaded): state bit 14
				b.spr_src.clear();
				{
					int n = 0;
					for (int i = 0; i < 10; i++) {
						mst_sprite sp;
						memset(&sp, 0, sizeof(sp));
						sp.enable = 1; sp.fmt = (unsigned)(i % 8); sp.pal = (unsigned)(i % 3); sp.swap_rb = i % 3 == 0;
						sp.bilinear = i & 1; sp.opacity = 255 - 17 * i;
						uint32_t bpp = mst_sprite_bpp(sp.fmt);
						sp.src_w = 96; sp.src_h = 64;
						// bases off the 8-byte words, strides not multiples of 8
						sp.base = src + 0x100000u + i * 0x8000u + (bpp == 4 ? 4 : bpp == 2 ? 2 : 3);
						sp.stride = bpp == 4 ? 96 * 4 + 12 : bpp == 2 ? 96 * 2 + 6 : 96 + 5;
						sp.dst_x = 10 + 160 * i; sp.dst_y = 100 + 3 * i; sp.dst_w = 150; sp.dst_h = 200 - 5 * i;
						if (i % 3 == 0) { mst_scale_centered(96, 150, &sp.step_x, &sp.offs_x); mst_scale_centered(64, 200, &sp.step_y, &sp.offs_y); }
						else if (i % 3 == 1) { sp.step_x = 0xB000; sp.step_y = 0x5000; sp.offs_x = -0x18000; sp.offs_y = 0x12345; }
						else { sp.step_x = 0x14000; sp.step_y = 0x9000; sp.offs_x = 0x7FFF; sp.offs_y = -0x4000; }
						fill_random(sp.base, sp.src_h * sp.stride);
						if (sp.fmt == MST_FMT_PARGB8888)
							for (uint32_t r = 0; r < sp.src_h; r++) premul(sp.base + r * sp.stride, sp.src_w);
						spr_put(n++, sp);
						spr_reg(sp);
					}
					// overlapping: A from 100 to 500, B from 300 (cuts A) to 400,
					// C from 300 too (starts a pixel after B, cuts it), to 330
					static const uint32_t ov[3][2] = { { 100, 400 }, { 300, 100 }, { 300, 30 } };
					for (int i = 0; i < 3; i++) {
						mst_sprite sp;
						memset(&sp, 0, sizeof(sp));
						sp.enable = 1; sp.fmt = MST_FMT_ARGB8888; sp.opacity = 230; sp.bilinear = i == 1;
						sp.base = src + 0x200000u + i * 0x10000u; sp.stride = 256 * 4; sp.src_w = 256; sp.src_h = 50;
						sp.dst_x = ov[i][0]; sp.dst_y = 500; sp.dst_w = ov[i][1]; sp.dst_h = 100;
						sp.step_x = 0x8000; sp.step_y = 0x8000; sp.offs_x = 0x4000; sp.offs_y = 0x4000;
						fill_random(sp.base, sp.src_h * sp.stride);
						spr_put(n++, sp);
						spr_reg(sp);
					}
					// left out
					for (int i = 0; i < 3; i++) {
						mst_sprite sp;
						memset(&sp, 0, sizeof(sp));
						sp.enable = 1; sp.opacity = 255; sp.src_w = 100; sp.src_h = 20;
						sp.dst_x = 300 * i; sp.dst_y = 800; sp.dst_w = 100; sp.dst_h = 20; sp.step_x = sp.step_y = 0x10000;
						if (i == 0) { sp.fmt = MST_FMT_RGB565; sp.base = MST_BUF0_ADDR - 0x1000; sp.stride = 200; }
						if (i == 1) { sp.fmt = MST_FMT_ARGB4444; sp.src_w = 600; sp.base = src + 0x300000u; sp.stride = 1200; }
						if (i == 2) { sp.fmt = MST_FMT_PAL8; sp.pal = 3; sp.base = src + 0x300000u; sp.stride = 100; }
						spr_put(n++, sp);
					}
					d.seq += 2;
					d.bg.enable = 0;
					d.spr_count = (unsigned)n; d.spr_npal = 3;
					write_desc(d);
					run_frames(b, 2);
					prev = check(b, "sprite formats, overlaps, ten on a band, three left out", lfb, 1, hw, hh, &prev);

					// 8i. The same under the UI under the video (VIDEO_ABOVE_UI):
					//     background, sprites, UI, video
					d.seq += 2;
					d.flags = MST_FLAG_ENABLE | MST_FLAG_VIDEO_ABOVE_UI;
					d.bg.enable = 1;
					v.enable = 1; v.opacity = 140;
					write_desc(d);
					run_frames(b, 2);
					prev = check(b, "sprites with VIDEO_ABOVE_UI", lfb, 1, hw, hh, &prev);
					v.opacity = 255;
					d.flags = MST_FLAG_ENABLE;
				}

				// 8j. Eight bilinear RGB565 sprites shrunk 3x vertically: each
				//     line needs 16 new rows (the cache holds 32)
				b.spr_src.clear();
				for (int i = 0; i < 8; i++) {
					mst_sprite sp;
					memset(&sp, 0, sizeof(sp));
					sp.enable = 1; sp.fmt = MST_FMT_RGB565; sp.opacity = 255; sp.bilinear = 1;
					sp.base = src + 0x400000u + i * 0x60000u; sp.stride = 400; sp.src_w = 200; sp.src_h = 900;
					sp.dst_x = 240 * i; sp.dst_y = 200; sp.dst_w = 200; sp.dst_h = 300;
					sp.step_x = 0x10000; mst_scale_centered(900, 300, &sp.step_y, &sp.offs_y);
					fill_random(sp.base, sp.src_h * sp.stride);
					spr_put(i, sp);
					spr_reg(sp);
				}
				d.seq += 2;
				d.bg.enable = 0; v.enable = 0;
				d.spr_count = 8; d.spr_npal = 0;
				write_desc(d);
				run_frames(b, 2);
				prev = check(b, "8 sprites shrunk 3x vertically", lfb, 1, hw, hh, &prev);

				// 8k. A block past the regions' end: no sprites, state bit 13
				d.seq += 2;
				d.spr_list = MST_LAYER_END - MST_SPR_PAL_OFF - 2 * MST_SPR_PAL_SIZE; d.spr_npal = 3;
				write_desc(d);
				run_frames(b, 2);
				prev = check(b, "sprite block past the regions", lfb, 1, hw, hh, &prev);

				b.spr_src.clear();
				d.spr_list = 0; d.spr_count = 0; d.spr_npal = 0;
			}

			d.bg.enable = 0;
			v.enable = 1;
		}

		// 9. MiSTerStation's default: a 960x540 ARGB UI x2 over a 640x360
		//    video window, at 1080p
		b.safe_point();
		lfb.width = 960; lfb.height = 540; lfb.stride = 960 * 4;
		b.set_lfb(lfb, 1);
		fill_random(LFB, 960 * 540 * 4);
		d.seq = 12;
		d.lfb_guard = 960 | 540u << 16;
		v.src_w = 640; v.src_h = 360; v.stride_y = 640; v.stride_c = 320;
		v.base_y = BUF0; v.base_u = BUF0 + 0x40000; v.base_v = BUF0 + 0x80000;
		v.dst_x = 640; v.dst_y = 360; v.dst_w = 960; v.dst_h = 540;
		mst_scale_centered(640, 960, &v.step_x, &v.offs_x);
		mst_scale_centered(360, 540, &v.step_y, &v.offs_y);
		v.cstep_x = v.step_x / 2; v.coffs_x = v.offs_x / 2 - 16384;
		v.cstep_y = v.step_y / 2; v.coffs_y = v.offs_y / 2 - 16384;
		write_desc(d);
		run_frames(b, 2);
		prev = check(b, "1080p, 960x540 ui x2 + 640x360 video", lfb, 1, hw, hh, &prev);

		// 10. the same UI alone: every line and column twice, the frame
		//     ABI 1.0's rotate-xor checksum gave as 00000000 on the board
		d.seq = 14;
		v.enable = 0;
		write_desc(d);
		run_frames(b, 2);
		prev = check(b, "1080p, 960x540 ui x2 alone", lfb, 1, hw, hh, &prev);

		// 11 - 16. vertical downscales beyond 2x, where each output line's
		//     source lines are more than 3 lines below the previous one's:
		//     a 640x480 video into 256x192 (2.5x) ... 80x60 (8x), and a
		//     1920x1080 video into 480x135 (4x by 8x), under the UI with
		//     partly transparent pixels
		for (uint32_t i = 0; i < 960 * 540; i++) mem.wr(LFB + 4 * i + 3, (uint8_t)(rnd() & 0x7F));
		static const struct { uint32_t sw, sh, dw, dh; const char *name; } shr[] = {
			{ 640, 480, 256, 192, "video shrunk 2.5x" },
			{ 640, 480, 213, 160, "video shrunk 3x" },
			{ 640, 480, 160, 120, "video shrunk 4x" },
			{ 640, 480, 107, 80, "video shrunk 6x" },
			{ 640, 480, 80, 60, "video shrunk 8x" },
			{ 1920, 1080, 480, 135, "1080p video shrunk 4x by 8x" },
		};
		fill_random(BUF0, 0x300000);
		for (const auto &c : shr) {
			d.seq += 2;
			v.enable = 1; v.opacity = 255;
			v.src_w = c.sw; v.src_h = c.sh; v.stride_y = c.sw; v.stride_c = (c.sw + 1) / 2;
			v.base_y = BUF0; v.base_u = BUF0 + 0x200000; v.base_v = BUF0 + 0x280000;
			v.dst_x = 300; v.dst_y = 200; v.dst_w = c.dw; v.dst_h = c.dh;
			mst_scale_centered(c.sw, c.dw, &v.step_x, &v.offs_x);
			mst_scale_centered(c.sh, c.dh, &v.step_y, &v.offs_y);
			v.cstep_x = v.step_x / 2; v.coffs_x = v.offs_x / 2;
			v.cstep_y = v.step_y / 2; v.coffs_y = v.offs_y / 2 - 16384;
			write_desc(d);
			run_frames(b, 2);
			prev = check(b, c.name, lfb, 1, hw, hh, &prev);
		}

		// 17. a background shrunk 8x vertically (nearest: each output line
		//     is 8 source lines below the previous one) under the video
		d.seq += 2;
		d.bg.enable = 1; d.bg.fmt = MST_FMT_RGB565; d.bg.swap_rb = 0; d.bg.opacity = 255;
		d.bg.base = BUF1; d.bg.stride = 480 * 2; d.bg.src_w = 480; d.bg.src_h = 1080;
		d.bg.dst_x = 0; d.bg.dst_y = 500; d.bg.dst_w = 1920; d.bg.dst_h = 135;
		mst_scale_nearest(480, 1920, &d.bg.step_x, &d.bg.offs_x);
		mst_scale_nearest(1080, 135, &d.bg.step_y, &d.bg.offs_y);
		fill_random(BUF1, 480 * 1080 * 2);
		write_desc(d);
		run_frames(b, 2);
		prev = check(b, "background shrunk 8x", lfb, 1, hw, hh, &prev);

		// 18. late video lines: a 1280x720 video full screen, and the port
		//     refusing every command for 7,000 clocks (three and a half lines)
		//     every 60,000; the UI's lines (fetched first for each line)
		//     are there more often than the video's
		d.seq += 2;
		d.bg.enable = 0;
		v.src_w = 1280; v.src_h = 720; v.stride_y = 1280; v.stride_c = 640;
		v.base_y = BUF0; v.base_u = BUF0 + 0x100000; v.base_v = BUF0 + 0x180000;
		v.dst_x = 0; v.dst_y = 0; v.dst_w = 1920; v.dst_h = 1080;
		mst_scale_centered(1280, 1920, &v.step_x, &v.offs_x);
		mst_scale_centered(720, 1080, &v.step_y, &v.offs_y);
		v.cstep_x = v.step_x / 2; v.coffs_x = v.offs_x / 2;
		v.cstep_y = v.step_y / 2; v.coffs_y = v.offs_y / 2 - 16384;
		write_desc(d);
		b.stall_every = 60000; b.stall_len = 7000;
		b.dut->rast_busy = 1;
		uint32_t eu0 = mem.rd32(MST_STAT_ADDR + MST_S_UNDERRUNS), ec0 = mem.rd32(MST_STAT_ADDR + MST_S_EV_COUNT);
		b.frames(2);
		check_late(b, "late video lines", lfb, hw, hh, &prev);
		b.stall_every = b.stall_len = 0;
		b.dut->rast_busy = 0;
		check_events(b, "late video lines: events", eu0, ec0, true, false);

		// 18b (2.2). One such stall a frame, the rasterizer idle: an
		//     event or two of late lines, the counter's lines
		b.stall_every = 2000000; b.stall_len = 7000;
		b.frames(1);
		eu0 = mem.rd32(MST_STAT_ADDR + MST_S_UNDERRUNS); ec0 = mem.rd32(MST_STAT_ADDR + MST_S_EV_COUNT);
		b.frames(2);
		b.stall_every = b.stall_len = 0;
		b.frames(1);
		check_events(b, "one stall a frame: events", eu0, ec0, false, true);

		// 19. a table with ENABLE cleared (what MiSTerStation writes when a
		//     game starts and when it quits): the official menu's picture,
		//     with Main's window not at the origin (960x540 1:1, centred)
		lfb.hmin = 480; lfb.hmax = 1439; lfb.vmin = 270; lfb.vmax = 809;
		b.set_lfb(lfb, 1);
		fill_random(LFB, 960 * 540 * 4);
		d.seq += 2;
		d.flags = 0;
		write_desc(d);
		run_frames(b, 2);
		prev = check(b, "enable cleared, window centred", lfb, 1, hw, hh, &prev);

		// 20. enabled again: the UI follows Main's window off the origin,
		//     over a video window
		d.seq += 2;
		d.flags = MST_FLAG_ENABLE;
		d.ui.enable = 1; d.ui.follow_lfb = 1; d.ui.dst_w = d.ui.dst_h = 0; d.ui.opacity = 230;
		v.src_w = 640; v.src_h = 360; v.stride_y = 640; v.stride_c = 320;
		v.dst_x = 200; v.dst_y = 100; v.dst_w = 960; v.dst_h = 540;
		mst_scale_centered(640, 960, &v.step_x, &v.offs_x);
		mst_scale_centered(360, 540, &v.step_y, &v.offs_y);
		v.cstep_x = v.step_x / 2; v.coffs_x = v.offs_x / 2 - 16384;
		v.cstep_y = v.step_y / 2; v.coffs_y = v.offs_y / 2 - 16384;
		write_desc(d);
		run_frames(b, 2);
		prev = check(b, "ui in Main's centred window", lfb, 1, hw, hh, &prev);

		// 21. a new table whose seq changes between the core's two reads
		//     (the writer finished another table meanwhile): torn, the
		//     previous configuration stays
		{
			mst_desc t = d;
			t.seq += 2;
			t.bg_color = 0xFF00FF;
			t.video.dst_x = 10;
			write_desc(t);
			b.bump_seq = true;
			run_frames(b, 2);
			g_torn = true;
			prev = check(b, "seq changed between the two reads", lfb, 1, hw, hh, &prev);
			g_torn = false;
			b.bump_seq = false;
			d.seq = mem.rd32(MST_DESC_ADDR + MST_OFF_SEQ);
		}

		// 22. Main turns its framebuffer off under the enabled table: the
		//     menu's noise, as the official menu
		d.seq += 2;
		write_desc(d);
		lfb.en = 0;
		b.set_lfb(lfb, 0);
		run_frames(b, 2);
		prev = check(b, "framebuffer off under a table", lfb, 0, hw, hh, &prev);
		lfb.en = 1;
		b.set_lfb(lfb, 1);

		// 23. corrupt tables: a valid header, random layers. Nothing is read
		//     outside the regions (layers outside are left out, their
		//     state bit set), the frame counter keeps moving
		{
			uint8_t raw[MST_DESC_SIZE];
			int stuck = 0, wrong = 0;
			for (int t = 0; t < 20; t++) {
				for (uint32_t i = 0; i < MST_DESC_SIZE; i++) raw[i] = (uint8_t)rnd();
				uint32_t h[6] = { MST_MAGIC, MST_VERSION, d.seq += 2, MST_FLAG_ENABLE | (rnd() & 2), 0, 0 };
				memcpy(raw, h, sizeof(h));
				if (t & 1) {
					// half of them with bases inside the regions (sizes random)
					for (uint32_t o : { MST_OFF_UI + MST_L_BASE, MST_OFF_BG + MST_L_BASE, MST_OFF_VIDEO + MST_V_BASE_Y,
					                    MST_OFF_VIDEO + MST_V_BASE_U, MST_OFF_VIDEO + MST_V_BASE_V }) {
						uint32_t base = MST_LAYER_MIN + rnd() % (MST_LAYER_END - MST_LAYER_MIN);
						memcpy(raw + o, &base, 4);
					}
				}
				b.safe_point();
				for (uint32_t i = 0; i < MST_DESC_SIZE; i++) mem.wr(MST_DESC_ADDR + i, raw[i]);
				uint32_t f0 = mem.rd32(MST_STAT_ADDR + MST_S_FRAME);
				b.frames(3);
				for (int i = 0; i < 20000; i++) b.step();
				uint32_t f1 = mem.rd32(MST_STAT_ADDR + MST_S_FRAME);
				if (f1 - f0 < 2) stuck++;
				mst_frame f;
				memset(&f, 0, sizeof(f));
				f.out_w = hw; f.out_h = hh; f.lfb = lfb; f.fb_shown = 1; f.rd = model_rd;
				mst_config c;
				mst_ref_config(&f, nullptr, &c);
				if ((mem.rd32(MST_STAT_ADDR + MST_S_STATE) & ST_MASK) != c.state) {
					if (wrong < 5) printf("[corrupt %d] state %03x, expected %03x\n", t,
					                      mem.rd32(MST_STAT_ADDR + MST_S_STATE) & ST_MASK, c.state);
					wrong++;
				}
			}
			bool bad = stuck || wrong || b.reads_out;
			printf("[corrupt tables] %s: 20 tables, %d stopped the frame counter, %d wrong states, %llu reads outside the regions\n",
			       bad ? "FAIL" : "ok", stuck, wrong, (unsigned long long)b.reads_out);
			total_fail += bad ? 1 : 0;
		}

		// 24. a good table again
		d.seq += 2;
		write_desc(d);
		run_frames(b, 3);
		prev = check(b, "recovery after corrupt tables", lfb, 1, hw, hh, &prev);

		// 25. 640x480 at 25.175 MHz: the status block's checksum is the
		//     frame's that just ended, although it arrives after the other
		//     words at this pixel clock
		b.set_mode(M480);
		hw = 640; hh = 480;
		lfb.width = 640; lfb.height = 480; lfb.stride = 640 * 4;
		lfb.hmin = 0; lfb.hmax = 639; lfb.vmin = 0; lfb.vmax = 479;
		b.set_lfb(lfb, 1);
		fill_random(LFB, 640 * 480 * 4);
		d.seq += 2;
		d.lfb_guard = 0;
		v.dst_x = 40; v.dst_y = 30; v.dst_w = 320; v.dst_h = 180;
		mst_scale_centered(640, 320, &v.step_x, &v.offs_x);
		mst_scale_centered(360, 180, &v.step_y, &v.offs_y);
		v.cstep_x = v.step_x / 2; v.coffs_x = v.offs_x / 2 - 16384;
		v.cstep_y = v.step_y / 2; v.coffs_y = v.offs_y / 2 - 16384;
		write_desc(d);
		// a fast port: the other status words are written well before the
		// frame's checksum crosses over (about 82 clocks + latency, against
		// 32 pixel clocks = 170 memory clocks)
		int busy = b.busy_pct, gap = b.gap_pct, lmin = b.lat_min, lmax = b.lat_max;
		b.busy_pct = 0; b.gap_pct = 0; b.lat_min = 2; b.lat_max = 8;
		run_frames(b, 3);
		prev = check(b, "640x480", lfb, 1, hw, hh, &prev);
		// a frame unlike the one before it (another colour under the UI):
		// the status block must carry its checksum, not the previous one's
		b.safe_point();
		d.seq += 2;
		d.bg_color ^= 0x5A3C0F;
		write_desc(d);
		run_frames(b, 2);
		prev = check(b, "640x480, checksum of a new frame", lfb, 1, hw, hh, &prev);
		b.busy_pct = busy; b.gap_pct = gap; b.lat_min = lmin; b.lat_max = lmax;

		// 26. Main's 8 bpp framebuffer (fb_cmd format 8), 320x240 x2, its
		//     palette 4 KiB below it, without a table: shown as the
		//     official menu's scaler shows it
		lfb.fmt = 0x13; lfb.width = 320; lfb.height = 240; lfb.stride = 320;
		b.set_lfb(lfb, 1);
		fill_random(LFB - 4096, 4096 + 320 * 240);
		d.seq += 2;
		d.flags = 0;
		write_desc(d);
		run_frames(b, 2);
		prev = check(b, "8 bpp framebuffer, enable cleared", lfb, 1, hw, hh, &prev);

		// 27. the same framebuffer followed by the UI layer of a table,
		//     over the video, and a new palette
		fill_random(LFB - 4096, 4096);
		d.seq += 2;
		d.flags = MST_FLAG_ENABLE;
		d.ui.opacity = 200;
		write_desc(d);
		run_frames(b, 2);
		prev = check(b, "8 bpp framebuffer followed by the ui", lfb, 1, hw, hh, &prev);
	}

	if (b.reads_out) {
		printf("FAIL: %llu read commands outside the regions\n", (unsigned long long)b.reads_out);
		total_fail++;
	}

	// the DDR3 clear: done (bounded wait), the whole range written with
	// zeros after its restart, nothing else written, the status block
	{
		uint64_t t0 = b.mcyc;
		while (!b.dut->clr_done && b.mcyc - t0 < 400000000ull) b.step();
		b.frames(2);
		for (int i = 0; i < 20000; i++) b.step();
		uint32_t st = mem.rd32(MST_STAT_ADDR + MST_S_STATE), cyc = mem.rd32(MST_STAT_ADDR + MST_S_CLEAR_CYCLES);
		uint64_t cov = b.clr_covered();
		bool bad = !b.dut->clr_done || cov != CLR_WORDS || b.clr_bad || b.wr_out || b.restarts != 1 ||
		           !(st & MST_ST_DDR_CLEARED) || !(st & MST_ST_SDR_CLEARED) || cyc != b.dut->clr_cycles ||
		           cyc < (MST_CLEAR_SIZE / 256) * 40 || b.cmp_wait_beats_max > 32;
		printf("[ddr3 clear] %s: done %d, %llu of %u words covered after %d restart(s), %llu beats in all (%llu twice), "
		       "%llu bad writes, %llu writes elsewhere; status state %04x, %u clocks (%.3f s); "
		       "compositor's longest wait %llu clocks, with %llu of the clear's beats\n",
		       bad ? "FAIL" : "ok", b.dut->clr_done, (unsigned long long)cov, CLR_WORDS, b.restarts,
		       (unsigned long long)b.clr_beats, (unsigned long long)b.clr_twice, (unsigned long long)b.clr_bad,
		       (unsigned long long)b.wr_out, st, cyc, cyc / 133.333333e6, (unsigned long long)b.cmp_wait_max,
		       (unsigned long long)b.cmp_wait_beats_max);
		total_fail += bad ? 1 : 0;
	}

	// ALSA's reads on the second port, all along
	{
		double lat_us = b.alsa_lat_max * AUD_PS / 1e6;
		bool bad = b.alsa_bad || b.alsa_reads < 1000 || lat_us > 10.0;
		printf("[alsa] %s: %llu reads, %llu wrong, longest %.2f us from the request to the ready\n", bad ? "FAIL" : "ok",
		       (unsigned long long)b.alsa_reads, (unsigned long long)b.alsa_bad, lat_us);
		total_fail += bad ? 1 : 0;
	}

	printf("%s: %d failing scenario(s), %llu memory and %llu pixel clocks, at most %d + %d read beats in flight\n",
	       total_fail ? "FAILED" : "PASSED", total_fail, (unsigned long long)b.mcyc, (unsigned long long)b.pcyc,
	       b.max_inflight, b.max_inflight2);
	return total_fail ? 1 : 0;
}
