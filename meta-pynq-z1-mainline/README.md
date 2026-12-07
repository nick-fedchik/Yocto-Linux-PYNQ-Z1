# meta-pynq-z1-mainline

Self-contained Yocto Project (**Scarthgap**) BSP and distribution layer (`DISTRO = "pynq-z1-mainline"`, v1.0) for the **Digilent PYNQ-Z1** (`Xilinx Zynq-7000 XC7Z020-1CLG400C`).

## Highlights

- **Open PS7 + 16-bit DDR3-1066 initialization (`U-Boot SPL 2026.01`):** `recipes-bsp/u-boot/files/gen_ps7_init_pynq_z1.py` synthesizes `ps7_init_gpl.c` directly from AMD UG585 register equations, Micron `MT41K256M16` / `MT41J256M16 RE-125` JEDEC timings, and PYNQ-Z1 PCB trace lengths without Vivado or XSCT.
- **Mainline Linux 7.3.7 + Device Tree Overlays:** clean source Device Trees (`slota`/`slotb` with `rootdelay=2 panic=5`), `zynq-fpga` PCAP DMA manager, `of-fpga-region`, and `CONFIG_IO_STRICT_DEVMEM=y`.
- **Self-contained OpenXC7 Verilog synthesis in BitBake:** `pynq-z1-axi-led-fpga` runs `iverilog`/`vvp` simulation and `yosys` → `nextpnr-xilinx` → `prjxray` synthesis from SHA-256-pinned archives, building a 4 KiB `M_AXI_GP0` AXI3 peripheral with 1 ms switch/button debouncing and `IRQ_F2P[0]` (`GIC_SPI 29`).
- **Linux platform driver (`pynq-axi-led.ko`):** registers `leds` class devices (`pynq-z1:green:ld0..3`), sysfs attributes, and a threaded `IRQF_ONESHOT` interrupt handler waking `poll(POLLPRI)` listeners via `sysfs_notify`.
- **RSA-2048 Verified Boot & Atomic A/B Updates:** locked-down `pynq-u-boot-spl-release` (`BOOTDELAY=-2`), 4-partition MBR layout (`boot`, `rootfs_a`, `rootfs_b`, `data`), `/usr/sbin/pynq-ab-update`, and automatic panic fallback using `SLCR.REBOOT_STATUS[31:28]`.

## Quick Start

Initialize a build directory using an **absolute** `TEMPLATECONF` path (with `poky`, `meta-arm`, `meta-xilinx`, and `meta-openembedded` checked out under `sources/`):

```bash
TEMPLATECONF="$HOME/yocto/meta-pynq-z1-mainline/conf/templates/default" \
  source sources/poky/oe-init-build-env build-mainline

# Set PYNQ_RELEASE_SSH_PUBKEY_FILE (and optional PYNQ_FIT_KEY_DIR) in conf/local.conf, then:
bitbake pynq-z1-spl-image pynq-z1-ab-release-image
```

## Licensing

Layer metadata, Python/C utilities, and Verilog RTL are licensed under `MIT` or `GPL-2.0-only` / `GPL-2.0-or-later` as declared in individual `SPDX-License-Identifier` headers and recipe `LICENSE` fields.
