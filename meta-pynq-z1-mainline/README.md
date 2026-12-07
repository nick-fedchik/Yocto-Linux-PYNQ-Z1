# meta-pynq-z1-mainline

Self-contained Yocto Project Scarthgap BSP and distribution layer (distro **pynq-z1-mainline**, version 1.0, machine **pynq-z1**) for the **Digilent PYNQ-Z1** (AMD Zynq-7000 XC7Z020-1CLG400C).

## Highlights

- **Open PS7 and 16-bit DDR3-1066 initialization (U-Boot SPL 2026.01):** `recipes-bsp/u-boot/files/gen_ps7_init_pynq_z1.py` synthesizes `ps7_init_gpl.c` directly from AMD UG585 register equations, Micron MT41K256M16 / MT41J256M16 RE-125 JEDEC timings, and PYNQ-Z1 PCB trace lengths without Vivado or XSCT.
- **Mainline Linux 7.3.7 and Device Tree Overlays:** clean source Device Trees for lab and A/B slots (`rootdelay=2 panic=5`), USB 2.0 High-Speed Host (`usb1` EHCI over ULPI USB3320), Cadence hardware watchdog (`/dev/watchdog0`), on-chip XADC (`iio:device0`), 118-line MIO+EMIO GPIO, EMIO `ttyPS1` / `i2c-0` / `i2c-1` / `spidev0.0`, Zynq PCAP DMA FPGA manager, OF FPGA regions, and strict `/dev/mem` protection.
- **Self-contained OpenXC7 Verilog synthesis in BitBake:** `pynq-z1-axi-led-fpga` runs Icarus Verilog simulation and path-independent Yosys → `nextpnr-xilinx --seed 1` → Project X-Ray synthesis across 82 pins from SHA-256-pinned archives, building a 4 KiB AXI3 peripheral on M_AXI_GP0 with silent LED reset, six 8-bit RGB PWM channels (LD4/LD5), PWM audio, 2.50 MHz PDM microphone capture, 1 ms contact debouncing, hardware interrupts on IRQ_F2P[0] (GIC SPI 29), and 52 bidirectional IOBUF EMIO lines across PMOD JA/JB and ChipKIT/Arduino headers.
- **Linux platform driver (`pynq-axi-led.ko`):** registers 10 standard Linux LED devices (`ld0..3` + RGB `ld4..5`), audio/PDM sysfs attributes, and a threaded one-shot interrupt handler waking `poll(POLLPRI)` listeners via sysfs notifications.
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
    }
    AXI_LED_MODULES {
        ko pynq_axi_led "IRQ_ONESHOT + leds"
        ko pynq_fpga_ovl "DT overlay loader"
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
