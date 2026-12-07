// SPDX-License-Identifier: MIT
/*
 * Userspace verification tool for the PYNQ-Z1 OpenXC7 M_AXI_GP0 kernel driver.
 * Uses only sysfs, Linux LED class, and /proc/iomem (no /dev/mem access).
 */
#include <fcntl.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#define DEV_DIR  "/sys/bus/platform/devices/40000000.axi-led-ctrl"
#define FPGA_ST  "/sys/class/fpga_manager/fpga0/state"
#define IOMEM    "/proc/iomem"
#define PROC_IRQ "/proc/interrupts"

static void read_text(const char *path, char *buf, size_t cap)
{
    int fd = open(path, O_RDONLY);
    if (fd < 0) {
        perror(path);
        exit(1);
    }
    size_t total = 0;
    while (total + 1 < cap) {
        ssize_t n = read(fd, buf + total, cap - 1 - total);
        if (n < 0) {
            perror(path);
            close(fd);
            exit(1);
        }
        if (n == 0) {
            break;
        }
        total += (size_t)n;
    }
    close(fd);
    buf[total] = '\0';
    while (total > 0 && (buf[total - 1] == '\n' || buf[total - 1] == '\r')) {
        buf[--total] = '\0';
    }
}

static void write_text(const char *path, const char *val)
{
    int fd = open(path, O_WRONLY);
    if (fd < 0) {
        perror(path);
        exit(1);
    }
    size_t len = strlen(val);
    if (write(fd, val, len) != (ssize_t)len) {
        perror(path);
        close(fd);
        exit(1);
    }
    close(fd);
}

static uint32_t read_u32(const char *path)
{
    char buf[64];
    read_text(path, buf, sizeof(buf));
    return (uint32_t)strtoul(buf, NULL, 0);
}

static void set_leds_mask(uint32_t mask)
{
    for (unsigned int i = 0; i < 4; i++) {
        char path[96];
        snprintf(path, sizeof(path), "/sys/class/leds/pynq-z1:green:ld%u/brightness", i);
        write_text(path, ((mask >> i) & 1U) ? "1" : "0");
    }
}

int main(void)
{
    char buf[32768];

    read_text(FPGA_ST, buf, sizeof(buf));
    printf("fpga_manager state : %s\n", buf);
    if (strcmp(buf, "operating") != 0) {
        fprintf(stderr, "Expected fpga0 state 'operating'\n");
        return 1;
    }

    read_text(IOMEM, buf, sizeof(buf));
    if (strstr(buf, "40000000-40000fff : 40000000.axi-led-ctrl") == NULL) {
        fprintf(stderr, "Missing 40000000-40000fff region in /proc/iomem\n");
        return 1;
    }
    printf("/proc/iomem claim  : 40000000-40000fff : 40000000.axi-led-ctrl\n");

    read_text(DEV_DIR "/device_id", buf, sizeof(buf));
    printf("sysfs device_id    : %s\n", buf);
    if (strcmp(buf, "0x50594e31 (PYN1)") != 0) {
        fprintf(stderr, "Unexpected device_id\n");
        return 1;
    }

    uint32_t fclk_hz = read_u32(DEV_DIR "/fclk_hz");
    struct timespec t0, t1;
    clock_gettime(CLOCK_MONOTONIC, &t0);
    uint32_t c0 = read_u32(DEV_DIR "/cycle_count");
    usleep(200000);
    uint32_t c1 = read_u32(DEV_DIR "/cycle_count");
    clock_gettime(CLOCK_MONOTONIC, &t1);
    double dt = (t1.tv_sec - t0.tv_sec) + (t1.tv_nsec - t0.tv_nsec) * 1e-9;
    uint32_t dc = c1 - c0;
    double mhz = (dc / dt) / 1e6;
    printf("CCF fclk_hz / meas : %u Hz / +%u cycles in %.4f s -> %.2f MHz\n",
           fclk_hz, dc, dt, mhz);
    if (fclk_hz != 100000000U || mhz < 95.0 || mhz > 105.0) {
        fprintf(stderr, "Clock verification failed\n");
        return 1;
    }

    write_text(DEV_DIR "/scratch", "0xdeadbeef");
    uint32_t s1 = read_u32(DEV_DIR "/scratch");
    write_text(DEV_DIR "/scratch", "0x12345678");
    uint32_t s2 = read_u32(DEV_DIR "/scratch");
    printf("sysfs scratch      : 0x%08X then 0x%08X\n", s1, s2);
    if (s1 != 0xDEADBEEFU || s2 != 0x12345678U) {
        fprintf(stderr, "Scratch verification failed\n");
        return 1;
    }

    set_leds_mask(0xAU);
    uint32_t l_a = read_u32(DEV_DIR "/led_state");
    set_leds_mask(0x5U);
    uint32_t l_b = read_u32(DEV_DIR "/led_state");
    uint32_t sw  = read_u32(DEV_DIR "/switches");
    uint32_t btn = read_u32(DEV_DIR "/buttons");
    write_text(DEV_DIR "/led_hw_mode", "0xf");
    uint32_t hw_m = read_u32(DEV_DIR "/led_hw_mode");
    printf("Linux LEDs / inputs: mask=0xA->0x%X, mask=0x5->0x%X, hw_mode=0x%X, sw=0x%X, btns=0x%X\n",
           l_a, l_b, hw_m, sw, btn);
    if (l_a != 0xAU || l_b != 0x5U || hw_m != 0xFU) {
        fprintf(stderr, "LED class verification failed\n");
        return 1;
    }

    read_text(PROC_IRQ, buf, sizeof(buf));
    if (strstr(buf, "40000000.axi-led-ctrl") == NULL) {
        fprintf(stderr, "Missing 40000000.axi-led-ctrl registration in /proc/interrupts\n");
        return 1;
    }

    write_text(DEV_DIR "/irq_enable", "0x7f");
    int pfd = open(DEV_DIR "/irq_count", O_RDONLY);
    if (pfd < 0) {
        perror(DEV_DIR "/irq_count");
        return 1;
    }
    char ibuf[64];
    ssize_t rn = read(pfd, ibuf, sizeof(ibuf) - 1);
    if (rn <= 0) {
        close(pfd);
        fprintf(stderr, "Initial irq_count read failed\n");
        return 1;
    }
    ibuf[rn] = '\0';
    uint32_t c_before = (uint32_t)strtoul(ibuf, NULL, 0);

    write_text(DEV_DIR "/irq_trigger", "0x40");

    struct pollfd fds = { .fd = pfd, .events = POLLPRI | POLLERR };
    int pr = poll(&fds, 1, 500);
    lseek(pfd, 0, SEEK_SET);
    rn = read(pfd, ibuf, sizeof(ibuf) - 1);
    close(pfd);
    if (pr <= 0 || !(fds.revents & POLLPRI) || rn <= 0) {
        fprintf(stderr, "PL->PS IRQ_F2P poll/delivery failed (pr=%d revents=0x%x)\n",
                pr, fds.revents);
        return 1;
    }
    ibuf[rn] = '\0';
    uint32_t c_after = (uint32_t)strtoul(ibuf, NULL, 0);
    uint32_t last_ev = read_u32(DEV_DIR "/irq_last_events");
    printf("PL->PS IRQ_F2P     : irq_count %u -> %u, last_events=0x%02X, poll=POLLPRI\n",
           c_before, c_after, last_ev);
    if (c_after < c_before + 1U || (last_ev & 0x40U) == 0U) {
        fprintf(stderr, "PL->PS IRQ_F2P count/event mismatch\n");
        return 1;
    }

    printf("PASS: Kernel driver + DT overlay + IRQ_F2P verified via sysfs/LED class (no /dev/mem)!\n");
    return 0;
}
