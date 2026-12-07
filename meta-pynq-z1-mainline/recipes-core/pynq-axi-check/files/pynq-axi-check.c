// SPDX-License-Identifier: MIT
#include <fcntl.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <time.h>
#include <unistd.h>

#define SLCR_FPGA_RST_CTRL 0xF8000240UL
#define SLCR_LVL_SHFTR_EN  0xF8000900UL
#define AXI_LED_BASE       0x40000000UL
#define AXI_ID_EXPECTED    0x50594E31UL

static uint32_t mmio_read(int fd, off_t phys)
{
    off_t page = phys & ~0xFFFL;
    off_t off  = phys &  0xFFFL;
    volatile uint8_t *map = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, page);
    if (map == MAP_FAILED) {
        perror("mmap");
        exit(2);
    }
    uint32_t v = *(volatile uint32_t *)(map + off);
    munmap((void *)map, 4096);
    return v;
}

static void mmio_write(int fd, off_t phys, uint32_t val)
{
    off_t page = phys & ~0xFFFL;
    off_t off  = phys &  0xFFFL;
    volatile uint8_t *map = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, page);
    if (map == MAP_FAILED) {
        perror("mmap");
        exit(2);
    }
    *(volatile uint32_t *)(map + off) = val;
    munmap((void *)map, 4096);
}

int main(int argc, char **argv)
{
    int fd = open("/dev/mem", O_RDWR | O_SYNC);
    if (fd < 0) {
        perror("open /dev/mem");
        return 1;
    }

    if (argc == 3 && strcmp(argv[1], "--leds") == 0) {
        uint32_t mask = (uint32_t)strtoul(argv[2], NULL, 0) & 0xFU;
        mmio_write(fd, AXI_LED_BASE + 0x04, 0xF0U | mask);
        printf("CTRL_REG=0x%02X STATUS_REG=0x%03X\n",
               mmio_read(fd, AXI_LED_BASE + 0x04),
               mmio_read(fd, AXI_LED_BASE + 0x08));
        close(fd);
        return 0;
    }

    uint32_t lvl = mmio_read(fd, SLCR_LVL_SHFTR_EN);
    uint32_t rst = mmio_read(fd, SLCR_FPGA_RST_CTRL);
    printf("SLCR.LVL_SHFTR_EN  (0xF8000900) = 0x%08X\n", lvl);
    printf("SLCR.FPGA_RST_CTRL (0xF8000240) = 0x%08X\n", rst);
    if (lvl != 0xFU || rst != 0x0U) {
        fprintf(stderr, "PL->PS AXI bridge is isolated (set pl_enable_axi=1 with PS7 bitstream)\n");
        close(fd);
        return 1;
    }

    uint32_t id = mmio_read(fd, AXI_LED_BASE + 0x00);
    printf("AXI ID_REG         (0x40000000) = 0x%08X ('%c%c%c%c')\n",
           id, (id >> 24) & 0xFF, (id >> 16) & 0xFF, (id >> 8) & 0xFF, id & 0xFF);
    if (id != AXI_ID_EXPECTED) {
        fprintf(stderr, "ID_REG mismatch!\n");
        close(fd);
        return 1;
    }

    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    uint32_t c0 = mmio_read(fd, AXI_LED_BASE + 0x0C);
    usleep(200000);
    uint32_t c1 = mmio_read(fd, AXI_LED_BASE + 0x0C);
    clock_gettime(CLOCK_MONOTONIC, &t1);
    double dt = (t1.tv_sec - t0.tv_sec) + (t1.tv_nsec - t0.tv_nsec) * 1e-9;
    uint32_t dc = c1 - c0;
    double mhz = (dc / dt) / 1e6;
    printf("AXI COUNT_REG      (0x4000000C) : +%u cycles in %.4f s -> %.2f MHz\n", dc, dt, mhz);
    if (mhz < 95.0 || mhz > 105.0) {
        fprintf(stderr, "Unexpected FCLK0 frequency!\n");
        close(fd);
        return 1;
    }

    mmio_write(fd, AXI_LED_BASE + 0x10, 0xDEADBEEFU);
    uint32_t s1 = mmio_read(fd, AXI_LED_BASE + 0x10);
    mmio_write(fd, AXI_LED_BASE + 0x10, 0x12345678U);
    uint32_t s2 = mmio_read(fd, AXI_LED_BASE + 0x10);
    volatile uint8_t *axi_map = mmap(NULL, 4096, PROT_READ | PROT_WRITE, MAP_SHARED, fd, AXI_LED_BASE);
    if (axi_map == MAP_FAILED) {
        perror("mmap AXI_LED_BASE");
        close(fd);
        return 2;
    }
    *(volatile uint8_t *)(axi_map + 0x11) = 0xAAU;
    uint32_t s3 = *(volatile uint32_t *)(axi_map + 0x10);
    *(volatile uint16_t *)(axi_map + 0x12) = 0xCAFEU;
    uint32_t s4 = *(volatile uint32_t *)(axi_map + 0x10);
    printf("AXI SCRATCH_REG    (0x40000010) : 0x%08X -> 0x%08X -> byte WSTRB 0x%08X -> half WSTRB 0x%08X\n",
           s1, s2, s3, s4);
    if (s1 != 0xDEADBEEFU || s2 != 0x12345678U || s3 != 0x1234AA78U || s4 != 0xCAFEAA78U) {
        munmap((void *)axi_map, 4096);
        close(fd);
        return 1;
    }

    mmio_write(fd, AXI_LED_BASE + 0x04, 0x000000FAU);
    uint32_t st_a = mmio_read(fd, AXI_LED_BASE + 0x08);
    uint32_t b0 = 0, b1 = 0;
#ifdef __arm__
    {
        const volatile uint32_t *burst_ptr = (const volatile uint32_t *)axi_map;
        register uint32_t r_b0 __asm__("r2");
        register uint32_t r_b1 __asm__("r3");
        __asm__ volatile ("ldmia %2, {%0, %1}" : "=r"(r_b0), "=r"(r_b1) : "r"(burst_ptr) : "memory");
        b0 = r_b0;
        b1 = r_b1;
    }
#else
    b0 = *(volatile uint32_t *)(axi_map + 0x00);
    b1 = *(volatile uint32_t *)(axi_map + 0x04);
#endif
    munmap((void *)axi_map, 4096);
    printf("AXI BURST LDMIA    (0x40000000) : [0]=0x%08X [1]=0x%08X\n", b0, b1);
    if (b0 != AXI_ID_EXPECTED || b1 != 0x000000FAU) {
        close(fd);
        return 1;
    }

    mmio_write(fd, AXI_LED_BASE + 0x04, 0x000000F5U);
    uint32_t st_b = mmio_read(fd, AXI_LED_BASE + 0x08);
    mmio_write(fd, AXI_LED_BASE + 0x04, 0x00000000U);
    printf("AXI STATUS_REG     (0x40000008) : CTRL=0xFA -> 0x%03X (leds=%X, sw=%X, btns=%X); CTRL=0xF5 -> 0x%03X (leds=%X)\n",
           st_a, st_a & 0xF, (st_a >> 4) & 0x3, (st_a >> 6) & 0xF, st_b, st_b & 0xF);
    if ((st_a & 0xF) != 0xA || (st_b & 0xF) != 0x5) {
        close(fd);
        return 1;
    }

    printf("PASS: Real-silicon PS<->PL M_AXI_GP0 AXI3 peripheral verified!\n");
    close(fd);
    return 0;
}
