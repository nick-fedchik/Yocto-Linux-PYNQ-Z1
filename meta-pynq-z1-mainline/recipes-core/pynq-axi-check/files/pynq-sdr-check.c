// SPDX-License-Identifier: MIT
/*
 * Userspace end-to-end verification tool for the PYNQ-Z1 OpenXC7 DIY SDR stack:
 *   - Verifies /dev/pynq-sdr-ring, FCLK1 == 65.000 MHz, AFI0 64-bit width,
 *     and /dev/ptp0 hardware PHC monotonic advancement
 *   - Maps sdr_dma_ring (0x1c000000, 32 MiB) via uncached mmap (no /dev/mem!)
 *   - Streams 64-bit S_AXI_HP0 bursts with ring wraparound, waits via poll(POLLIN)
 *     on IRQ_F2P[1] (GIC SPI 30), and verifies every 64-bit IQ test word in DRAM
 *   - Verifies external XADC channels vaux1 (A0) and vaux9 (A1) in sysfs
 */

#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mman.h>
#include <sys/timex.h>
#include <time.h>
#include <unistd.h>

#ifndef CLOCKFD
#define CLOCKFD 3
#endif
#define FD_TO_CLOCKID(fd) ((clockid_t)((((unsigned int)~(fd)) << 3) | CLOCKFD))

#include "pynq_sdr_ring_uapi.h"

static int read_str(const char *path, char *buf, size_t cap)
{
	int fd = open(path, O_RDONLY);
	if (fd < 0)
		return -1;
	ssize_t n = read(fd, buf, cap - 1);
	close(fd);
	if (n <= 0)
		return -1;
	buf[n] = '\0';
	while (n > 0 && (buf[n - 1] == '\n' || buf[n - 1] == '\r'))
		buf[--n] = '\0';
	return 0;
}

int main(void)
{
	int fd = open("/dev/pynq-sdr-ring", O_RDWR);
	if (fd < 0) {
		perror("open /dev/pynq-sdr-ring");
		return 1;
	}

	struct pynq_sdr_ring_info info;
	if (ioctl(fd, PYNQ_SDR_IOC_GET_INFO, &info) < 0) {
		perror("PYNQ_SDR_IOC_GET_INFO");
		close(fd);
		return 1;
	}

	printf("SDR hw_id / FCLK1  : 0x%08X ('SDR1'), FCLK1=%u Hz\n",
	       info.hw_id, info.fclk1_hz);
	printf("SDR ring / AFI0    : phys=0x%08X size=%u MiB, AFI0_RD=0x%X AFI0_WR=0x%X (64-bit=%s), ptp%d\n",
	       info.ring_phys_base, info.ring_size_bytes >> 20,
	       info.afi0_rdchan_ctrl, info.afi0_wrchan_ctrl,
	       ((info.afi0_rdchan_ctrl & 1U) == 0U && (info.afi0_wrchan_ctrl & 1U) == 0U) ? "yes" : "NO",
	       info.phc_index);

	if (info.hw_id != PYNQ_SDR_RING_MAGIC_ID ||
	    info.fclk1_hz != 65000000U ||
	    info.ring_phys_base != 0x1C000000U ||
	    info.ring_size_bytes != 0x02000000U ||
	    (info.afi0_rdchan_ctrl & 1U) != 0U ||
	    (info.afi0_wrchan_ctrl & 1U) != 0U ||
	    info.phc_index < 0) {
		fprintf(stderr, "SDR hardware info mismatch!\n");
		close(fd);
		return 1;
	}

	char ptp_dev[32];
	snprintf(ptp_dev, sizeof(ptp_dev), "/dev/ptp%d", info.phc_index);
	if (access(ptp_dev, R_OK) != 0) {
		perror(ptp_dev);
		close(fd);
		return 1;
	}

	/* Measure live FCLK1 cycle counter & hardware PHC over 100 ms */
	struct pynq_sdr_ring_status st0, st1;
	struct timespec ts0, ts1;
	clock_gettime(CLOCK_MONOTONIC, &ts0);
	if (ioctl(fd, PYNQ_SDR_IOC_GET_STATUS, &st0) < 0) {
		perror("PYNQ_SDR_IOC_GET_STATUS(0)");
		close(fd);
		return 1;
	}
	usleep(100000);
	if (ioctl(fd, PYNQ_SDR_IOC_GET_STATUS, &st1) < 0) {
		perror("PYNQ_SDR_IOC_GET_STATUS(1)");
		close(fd);
		return 1;
	}
	clock_gettime(CLOCK_MONOTONIC, &ts1);
	double dt = (ts1.tv_sec - ts0.tv_sec) + (ts1.tv_nsec - ts0.tv_nsec) * 1e-9;
	uint32_t dclk = st1.clk_counter - st0.clk_counter;
	double meas_mhz = (dclk / dt) / 1e6;
	uint64_t dptp_ns = st1.ptp_ns - st0.ptp_ns;
	printf("Measured FCLK1/PHC : +%u clks in %.4f s -> %.2f MHz, PHC +%llu ns (%s ok)\n",
	       dclk, dt, meas_mhz, (unsigned long long)dptp_ns, ptp_dev);
	if (meas_mhz < 62.0 || meas_mhz > 68.0 || dptp_ns < 90000000ULL || dptp_ns > 120000000ULL) {
		fprintf(stderr, "FCLK1 or PHC frequency check out of bounds!\n");
		close(fd);
		return 1;
	}

	/* Verify 64-bit IEEE-1588 PHC adjfine (+100 ppm -> +205970 addend LSBs) */
	int ptp_fd = open(ptp_dev, O_RDWR);
	if (ptp_fd >= 0) {
		struct timex tx;
		struct pynq_sdr_reg_io reg_addend = { .offset = 0x3CU };

		memset(&tx, 0, sizeof(tx));
		tx.modes = ADJ_FREQUENCY;
		tx.freq = 100L * 65536L; /* +100.0 ppm in scaled_ppm (2^-16 ppm) */
		if (clock_adjtime(FD_TO_CLOCKID(ptp_fd), &tx) < 0 ||
		    ioctl(fd, PYNQ_SDR_IOC_REG_READ, &reg_addend) < 0) {
			perror("clock_adjtime(+100 ppm)");
			close(ptp_fd);
			close(fd);
			return 1;
		}
		/* Nominal Q5.27 addend at 65 MHz: round(200/13 * 2^27) = 0x7B13B13B */
		int32_t delta_add = (int32_t)(reg_addend.value - 0x7B13B13BU);
		memset(&tx, 0, sizeof(tx));
		tx.modes = ADJ_FREQUENCY;
		tx.freq = 0;
		(void)clock_adjtime(FD_TO_CLOCKID(ptp_fd), &tx);
		close(ptp_fd);

		printf("PHC adjfine +100ppm: addend=0x%08X (delta=%+d, expected +206488)\n",
		       reg_addend.value, delta_add);
		if (delta_add < 206486 || delta_add > 206490) {
			fprintf(stderr, "PHC adjfine scaling error: delta=%d!\n", delta_add);
			close(fd);
			return 1;
		}
	} else if (geteuid() == 0) {
		perror("open /dev/ptpN O_RDWR");
		close(fd);
		return 1;
	}

	/* Map 64 KiB window (and verify full 32 MiB mmap succeeds!) */
	void *full_map = mmap(NULL, info.ring_size_bytes, PROT_READ | PROT_WRITE,
			      MAP_SHARED, fd, 0);
	if (full_map == MAP_FAILED) {
		perror("mmap 32 MiB /dev/pynq-sdr-ring");
		close(fd);
		return 1;
	}

	const uint32_t test_ring_bytes = 4096U; /* 32 bursts, test 48 bursts = 1.5x wraparound */
	const uint32_t test_bursts = 48U;
	volatile uint64_t *ring = (volatile uint64_t *)full_map;
	for (uint32_t i = 0; i < (test_ring_bytes / 8U); i++)
		ring[i] = 0xDEADDEADDEADDEADULL;

	struct pynq_sdr_ring_start cfg = {
		.ring_size_bytes = test_ring_bytes,
		.target_bursts   = test_bursts,
		.rate_div        = 4U,
		.oneshot         = 1U,
	};
	if (ioctl(fd, PYNQ_SDR_IOC_START, &cfg) < 0) {
		perror("PYNQ_SDR_IOC_START");
		munmap(full_map, info.ring_size_bytes);
		close(fd);
		return 1;
	}

	struct pollfd pfd = { .fd = fd, .events = POLLIN };
	int pr = poll(&pfd, 1, 1000);
	if (pr <= 0 || !(pfd.revents & POLLIN)) {
		fprintf(stderr, "poll(POLLIN) on IRQ_F2P[1] failed: pr=%d revents=0x%x\n",
			pr, pfd.revents);
		munmap(full_map, info.ring_size_bytes);
		close(fd);
		return 1;
	}

	struct pynq_sdr_ring_status st_done;
	if (ioctl(fd, PYNQ_SDR_IOC_GET_STATUS, &st_done) < 0) {
		perror("PYNQ_SDR_IOC_GET_STATUS(done)");
		munmap(full_map, info.ring_size_bytes);
		close(fd);
		return 1;
	}

	printf("S_AXI_HP0 DMA IRQ  : bursts=%u, wr_offset=%u B, status=0x%X, irq_count=%llu, poll=POLLIN\n",
	       st_done.burst_count, st_done.wr_offset, st_done.status_reg,
	       (unsigned long long)st_done.irq_count);

	if (st_done.burst_count != test_bursts ||
	    st_done.wr_offset != 2048U ||
	    (st_done.status_reg & 0x1CU) != 0U) {
		fprintf(stderr, "Unexpected DMA completion state!\n");
		munmap(full_map, info.ring_size_bytes);
		close(fd);
		return 1;
	}

	/*
	 * 48 bursts * 16 beats = 768 64-bit words written across a 512-word (4096 B) ring:
	 *   - ring[0 .. 255]   must hold wrapped words 512 .. 767
	 *   - ring[256 .. 511] must hold words 256 .. 511
	 */
	for (uint32_t idx = 0; idx < 512U; idx++) {
		uint32_t exp_seq = (idx < 256U) ? (512U + idx) : idx;
		uint64_t exp_i = (0x5A00ULL + (exp_seq & 0xFFFFULL)) & 0xFFFFULL;
		uint64_t exp_q = (0xA500ULL ^ (exp_seq & 0xFFFFULL)) & 0xFFFFULL;
		uint64_t exp_w = (exp_i << 48) | (exp_q << 32) | exp_seq;
		uint64_t got_w = ring[idx];
		if (got_w != exp_w) {
			fprintf(stderr, "S_AXI_HP0 mmap word[%u] mismatch: got 0x%016llX != expected 0x%016llX\n",
				idx, (unsigned long long)got_w, (unsigned long long)exp_w);
			munmap(full_map, info.ring_size_bytes);
			close(fd);
			return 1;
		}
	}
	printf("S_AXI_HP0 mmap data: 512/512 64-bit IQ words (incl. wraparound) bit-exact!\n");

	munmap(full_map, info.ring_size_bytes);
	close(fd);

	/* Verify XADC external analog channels vaux1 (A0) and vaux9 (A1) */
	char v1_raw[32], v9_raw[32], v1_scale[32];
	if (read_str("/sys/bus/iio/devices/iio:device0/in_voltage10_vaux1_raw", v1_raw, sizeof(v1_raw)) < 0 ||
	    read_str("/sys/bus/iio/devices/iio:device0/in_voltage18_vaux9_raw", v9_raw, sizeof(v9_raw)) < 0 ||
	    read_str("/sys/bus/iio/devices/iio:device0/in_voltage10_vaux1_scale", v1_scale, sizeof(v1_scale)) < 0) {
		fprintf(stderr, "Missing vaux1 or vaux9 IIO sysfs attributes!\n");
		return 1;
	}
	double scl = strtod(v1_scale, NULL); /* mV/LSB at XADC input; * 3.32 divider = header V */
	double a0_mv = strtod(v1_raw, NULL) * scl * 3.32;
	double a1_mv = strtod(v9_raw, NULL) * scl * 3.32;
	printf("XADC VAUX A0/A1    : vaux1_raw=%s (A0~%.1f mV), vaux9_raw=%s (A1~%.1f mV)\n",
	       v1_raw, a0_mv, v9_raw, a1_mv);

	printf("PASS: DIY FPGA SDR stack (65 MHz FCLK1 + 64-bit S_AXI_HP0 mmap + IRQ_F2P[1] + PHC + VAUX1/9) verified!\n");
	return 0;
}
