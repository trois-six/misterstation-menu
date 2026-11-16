/* SPDX-License-Identifier: GPL-2.0-or-later
 *
 * MiSTerStation menu core: copy bandwidth from cached memory into DDR the
 * FPGA reads, through /dev/mem (what MiSTerStation does for the video planes
 * and the descriptor). The region's contents are saved first and restored
 * afterwards.
 *
 *   devmem_bw [--force] [phys_addr] [size]
 *
 * Default: the tools' region (MST_TEST_ADDR, 4 MiB at the end of BUF1),
 * free DDR above Main's three framebuffers that no core of the MiSTer
 * framework uses and MiSTerStation leaves alone (docs/compositor-abi.md).
 * Without --force the range must lie in one of the two free regions (BUF0,
 * BUF1) and stay out of MiSTerStation's video ring (8 x 512 KiB from
 * MST_BUF1_ADDR); with --force, MiSTerStation must not be playing a video
 * (the benchmark overwrites the region while it runs), and a wrong address
 * overwrites live memory (Linux's, Main's) until it is restored.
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
#include <errno.h>
#include <arm_neon.h>
#include "mst_abi.h"

#define RING_END (MST_BUF1_ADDR + 8u * 0x80000u)   /* MiSTerStation's video ring */

static double now(void)
{
	struct timespec ts;
	clock_gettime(CLOCK_MONOTONIC, &ts);
	return ts.tv_sec + ts.tv_nsec * 1e-9;
}

static void neon_copy(void *dst, const void *src, size_t n)
{
	uint8_t *d = dst;
	const uint8_t *s = src;
	for (size_t i = 0; i < n; i += 64) {
		uint8x16x4_t v = vld1q_u8_x4(s + i);
		vst1q_u8_x4(d + i, v);
	}
}

static uint64_t neon_read(const void *src, size_t n)
{
	const uint8_t *s = src;
	uint64x2_t acc = vdupq_n_u64(0);
	for (size_t i = 0; i < n; i += 64) {
		uint8x16x4_t v = vld1q_u8_x4(s + i);
		acc = veorq_u64(acc, vreinterpretq_u64_u8(veorq_u8(veorq_u8(v.val[0], v.val[1]), veorq_u8(v.val[2], v.val[3]))));
	}
	return vgetq_lane_u64(acc, 0) ^ vgetq_lane_u64(acc, 1);
}

static void bench(const char *name, void *map, size_t size, uint8_t *src)
{
	const int reps = 8;
	double t;
	volatile uint64_t sink;

	t = now();
	for (int r = 0; r < reps; r++) memcpy(map, src, size);
	t = now() - t;
	printf("%-28s memcpy  write %7.1f MB/s\n", name, reps * size / t / 1e6);

	t = now();
	for (int r = 0; r < reps; r++) neon_copy(map, src, size);
	t = now() - t;
	printf("%-28s neon    write %7.1f MB/s\n", name, reps * size / t / 1e6);

	if (memcmp(map, src, size)) printf("%-28s readback MISMATCH\n", name);

	t = now();
	sink = neon_read(map, size);
	t = now() - t;
	printf("%-28s neon    read  %7.1f MB/s\n", name, size / t / 1e6);
	(void)sink;
}

static int parse(const char *s, uint64_t *v)
{
	char *end;
	unsigned long long n;
	errno = 0;
	n = strtoull(s, &end, 0);
	if (errno || end == s || *end) return 0;
	*v = n;
	return 1;
}

static int inside(uint64_t a, uint64_t n, uint64_t lo, uint64_t len) { return a >= lo && a + n <= lo + len; }

int main(int argc, char **argv)
{
	int force = argc > 1 && !strcmp(argv[1], "--force");
	uint64_t phys = MST_TEST_ADDR, size = MST_TEST_SIZE;
	uint8_t *src, *saved;
	int fd;

	argv += force;
	argc -= force;
	if ((argc > 1 && !parse(argv[1], &phys)) || (argc > 2 && !parse(argv[2], &size)) || argc > 3) {
		fprintf(stderr, "usage: devmem_bw [--force] [phys_addr] [size]\n");
		return 2;
	}
	size &= ~(uint64_t)63;
	if (!size || size > 64u << 20 || phys & 4095 || phys + size > 0x40000000u) {
		fprintf(stderr, "devmem_bw: the address must be page-aligned, the size 64 bytes to 64 MiB, in the 1 GiB of DDR\n");
		return 2;
	}
	if (!force && (!(inside(phys, size, MST_BUF0_ADDR, MST_BUF0_SIZE) || inside(phys, size, MST_BUF1_ADDR, MST_BUF1_SIZE)) ||
	               (phys < RING_END && phys + size > MST_BUF1_ADDR))) {
		fprintf(stderr, "devmem_bw: %#llx + %#llx is not in a free region (%#x - %#x, %#x - %#x) or overlaps\n"
		        "MiSTerStation's video ring (%#x - %#x); --force to use it anyway\n",
		        (unsigned long long)phys, (unsigned long long)size, MST_BUF0_ADDR, MST_BUF0_ADDR + MST_BUF0_SIZE - 1,
		        MST_BUF1_ADDR, MST_BUF1_ADDR + MST_BUF1_SIZE - 1, MST_BUF1_ADDR, RING_END - 1);
		return 2;
	}

	src = aligned_alloc(64, size);
	saved = malloc(size);
	if (!src || !saved) { fprintf(stderr, "devmem_bw: out of memory\n"); return 1; }
	for (size_t i = 0; i < size; i++) src[i] = (uint8_t)(i * 7 + (i >> 9));

	/* reference: cached RAM */
	{
		uint8_t *dst = aligned_alloc(64, size);
		if (!dst) { fprintf(stderr, "devmem_bw: out of memory\n"); return 1; }
		bench("cached RAM", dst, size, src);
		free(dst);
	}

	for (int sync = 0; sync < 2; sync++) {
		fd = open("/dev/mem", O_RDWR | (sync ? O_SYNC : 0));
		if (fd < 0) { perror("/dev/mem"); return 1; }
		void *map = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, phys);
		if (map == MAP_FAILED) { perror("mmap"); return 1; }
		if (!sync) memcpy(saved, map, size);
		bench(sync ? "/dev/mem O_SYNC" : "/dev/mem", map, size, src);
		/* leave the region as it was found */
		memcpy(map, saved, size);
		__sync_synchronize();
		munmap(map, size);
		close(fd);
	}

	return 0;
}
