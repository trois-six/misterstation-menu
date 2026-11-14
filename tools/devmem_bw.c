/* SPDX-License-Identifier: GPL-2.0-or-later
 *
 * MiSTerStation menu core: copy bandwidth from cached memory into DDR the
 * FPGA reads, through /dev/mem (what MiSTerStation does for the video planes
 * and the descriptor). The region is zeroed afterwards.
 *
 *   devmem_bw [phys_addr] [size]      default 0x237BB000, 4 MiB
 *
 * The default region is free DDR above Main's three framebuffers, which no
 * core of the MiSTer framework uses (doc/compositor-abi.md).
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
#include <arm_neon.h>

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

int main(int argc, char **argv)
{
	uint32_t phys = argc > 1 ? strtoul(argv[1], NULL, 0) : 0x237BB000u;
	size_t size = argc > 2 ? strtoul(argv[2], NULL, 0) : 4u << 20;
	uint8_t *src = aligned_alloc(64, size);
	int fd;

	size &= ~(size_t)63;
	for (size_t i = 0; i < size; i++) src[i] = (uint8_t)(i * 7 + (i >> 9));

	/* reference: cached RAM */
	{
		uint8_t *dst = aligned_alloc(64, size);
		bench("cached RAM", dst, size, src);
		free(dst);
	}

	for (int sync = 0; sync < 2; sync++) {
		fd = open("/dev/mem", O_RDWR | (sync ? O_SYNC : 0));
		if (fd < 0) { perror("/dev/mem"); return 1; }
		void *map = mmap(NULL, size, PROT_READ | PROT_WRITE, MAP_SHARED, fd, phys);
		if (map == MAP_FAILED) { perror("mmap"); return 1; }
		bench(sync ? "/dev/mem O_SYNC" : "/dev/mem", map, size, src);
		/* leave the region as it was found: zero */
		memset(map, 0, size);
		munmap(map, size);
		close(fd);
	}

	return 0;
}
