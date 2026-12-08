# meta-pynq-z1-mainline

Self-contained Yocto Project Scarthgap BSP and distribution layer (distro **pynq-z1-mainline**, version 1.0, machine **pynq-z1**) for the **Digilent PYNQ-Z1** (AMD Zynq-7000 XC7Z020-1CLG400C).

## Highlights

- **Open PS7 and 16-bit DDR3-1066 initialization (U-Boot SPL 2026.01):** `recipes-bsp/u-boot/files/gen_ps7_init_pynq_z1.py` synthesizes `ps7_init_gpl.c` directly from AMD UG585 register equations, Micron MT41K256M16 / MT41J256M16 RE-125 JEDEC timings, and PYNQ-Z1 PCB trace lengths without Vivado or XSCT.
- **Mainline Linux 7.3.7 PREEMPT_RT and Device Tree Overlays:** real-time kernel (`CONFIG_PREEMPT_RT=y`, `cyclictest` max latency ~69–86 µs), 32 MiB reserved DMA carveout (`0x1c000000..0x1dffffff`), USB 2.0 High-Speed Host (`usb1` EHCI over ULPI USB3320), Cadence watchdog (`/dev/watchdog0`), on-chip XADC with six external Arduino `A0..A5` differential `VAUX` channels (`vaux1`, `vaux9`, `vaux6`, `vaux15`, `vaux5`, `vaux13`) and `iiod` TCP server, 118-line MIO+EMIO GPIO, EMIO `ttyPS1` / `i2c-0` / `i2c-1` / `spidev0.0`, Zynq PCAP DMA FPGA manager, and strict `/dev/mem` protection (`CONFIG_IO_STRICT_DEVMEM=y`).
- **Self-contained OpenXC7 Verilog synthesis in BitBake (general I/O + DIY SDR profiles):**
  - `pynq-z1-axi-led-fpga`: general-purpose 82-pin AXI3 peripheral (`107.00 MHz`) with 10 Linux LEDs (`ld0..3` + RGB PWM `ld4..5`), PWM audio, 2.50 MHz PDM microphone capture, `IRQ_F2P[0]` (GIC SPI 29), and 52 bidirectional IOBUF EMIO lines.
  - `pynq-z1-sdr-fpga` + `pynq-sdr-ring.ko`: DIY FPGA SDR overlay (`dtbo=pynq-z1-sdr.dtbo`, `78.41 MHz` routed vs `65.00 MHz` `FCLK1`) freeing `PMOD JA/JB` for a 12-bit 65 MSPS AD9226 bus, disconnecting digital `CK_A0..5` buffers and enabling Bank 35 `RIOB33` analog pass-gates (`enable_xadc_vaux_frames.py`) for unshunted `A0..A5` `VAUX` analog inputs, streaming hardware-clamped 64-bit `S_AXI_HP0` bursts into the write-combining 32 MiB `/dev/pynq-sdr-ring` `mmap` buffer with `poll(POLLIN)` on `IRQ_F2P[1]` (GIC SPI 30), and exposing a 64-bit Q5.27 hardware IEEE-1588 PHC (`/dev/ptp0`).
- **Pure C real-time & SDR userspace (zero Python in rootfs):** `libiio` + `iiod`, `linuxptp`, `libgpiod-tools`, `i2c-tools`, `spidev-test`, `ethtool`, `rt-tests`, `pynq-axi-sysfs-check`, and `pynq-sdr-check`.
- **RSA-2048 Verified Boot and atomic A/B updates:** locked-down release bootloader, four-partition MBR layout (boot, rootfs_a, rootfs_b, data), `/usr/sbin/pynq-ab-update`, and automatic panic fallback via the upper nibble of the SLCR reset-status register.

## Recipe and artifact composition

```mermaid
erDiagram
    AB_RELEASE_WIC ||--|| BOOT_FAT32 : "p1 128MiB"
    AB_RELEASE_WIC ||--|| ROOTFS_A_EXT4 : "p2 active"
    AB_RELEASE_WIC ||--|| ROOTFS_B_EXT4 : "p3 standby"
    AB_RELEASE_WIC ||--|| DATA_EXT4 : "p4 32MiB"

    BOOT_FAT32 ||--|| UBOOT_SPL_RELEASE : "contains"
    BOOT_FAT32 ||--|{ SIGNED_FIT_IMAGE : "image_a/b.ub"
    SIGNED_FIT_IMAGE ||--|| LINUX_7_3_7 : "zImage"
    SIGNED_FIT_IMAGE ||--|{ LINUX_DTB_OVERLAYS : "dtb + dtbo"
    ROOTFS_A_EXT4 ||--|| OPENXC7_BITSTREAM : "firmware"
    ROOTFS_A_EXT4 ||--|| AXI_LED_MODULES : "ko drivers"

    UBOOT_SPL_RELEASE {
        bin BOOT_BIN "SPL + gen_ps7_init"
        fit u_boot_img "U-Boot + RSA pubkey"
    }
    SIGNED_FIT_IMAGE {
        conf conf_1 "Slot A signed"
        conf conf_b "Slot B signed"
        conf conf_axi "Preloaded PL"
    }
    OPENXC7_BITSTREAM {
        bin pynq_z1_axi_led "4KiB AXI3 + IRQ_F2P0"
        bin pynq_z1_sdr "64b S_AXI_HP0 + PHC"
    }
    AXI_LED_MODULES {
        ko pynq_axi_led "IRQ_ONESHOT + leds"
        ko pynq_fpga_ovl "DT overlay loader"
        ko pynq_sdr_ring "32MiB mmap + ptp0"
    }
```

## Quick start

Initialize a build directory using an **absolute** `TEMPLATECONF` path (with `poky`, `meta-arm`, `meta-xilinx`, and `meta-openembedded` checked out under `sources/`):

```bash
TEMPLATECONF="$HOME/yocto/meta-pynq-z1-mainline/conf/templates/default" \
  source sources/poky/oe-init-build-env build-mainline

# Set PYNQ_RELEASE_SSH_PUBKEY_FILE (and optional PYNQ_FIT_KEY_DIR) in conf/local.conf, then:
bitbake pynq-z1-spl-image pynq-z1-ab-release-image
```

## Licensing

Layer metadata, Python/C utilities, and Verilog RTL are licensed under MIT, GPL-2.0-only, or GPL-2.0-or-later as declared in individual SPDX headers and recipe `LICENSE` fields.
