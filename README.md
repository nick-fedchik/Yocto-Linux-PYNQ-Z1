# Yocto-Linux-PYNQ-Z1

Reproducible custom **Yocto Project Scarthgap** Linux distribution (distro **pynq-z1-mainline**, version 1.0) for the **Digilent PYNQ-Z1** (AMD Zynq-7000 XC7Z020-1CLG400C, dual-core ARM Cortex-A9 + Artix-7 FPGA) built from pinned public sources **without AMD Vivado, Vitis, PetaLinux, or prebuilt PYNQ boot binaries**.

## Key capabilities

- **Custom first- and second-stage bootloaders (U-Boot SPL and U-Boot 2026.01):**
  - `gen_ps7_init_pynq_z1.py` synthesizes all 18 Zynq-7000 PS7 initialization tables (684 register operations across Silicon 1.0, 2.0, and 3.0) directly from AMD UG585 equations, Micron MT41K256M16 / MT41J256M16 RE-125 16-bit DDR3-1066 (525 MHz) JEDEC timings, PYNQ-Z1 MIO pin muxing, FCLK0..3 clocks (100 / 142.86 / 200 / 166.67 MHz), and PCB + CLG400 package flight-time calibration seeds.
  - Cold-booted from MicroSD on two physical Digilent PYNQ-Z1 boards (**pynq1** and **pynq2**, individualized solely via `/boot/uEnv.txt` MAC addresses; **pynq1** earlier ran parallel JTAG Zephyr RTOS experiments while **pynq2** served as the primary Yocto bring-up target) and stress-tested with `memtester 128M 1` (all 16 memory patterns passed; ~38.0 MiB total disk footprint and ~448.3 MiB available out of 478.8 MiB Linux `MemTotal` on 512 MiB DDR3).
- **Mainline Linux 7.3.7 PREEMPT_RT with source Device Trees, USB 2.0 Host, XADC VAUX, Watchdog, and Overlays:**
  - Real-time preemption (`CONFIG_PREEMPT_RT=y`, `cyclictest` max latency 69–86 µs across both Cortex-A9 cores), 32 MiB `no-map` DMA ring carveout (`0x1c000000..0x1dffffff` with `fdt_high=0x0f000000`), explicit Ethernet PHY node at MDIO address 0 (cutting MACB registration from 39.54 s to 1.51 s), USB 2.0 High-Speed Host (`usb1` EHCI over ULPI USB3320), Cadence hardware watchdog (`/dev/watchdog0`), on-chip XADC with six external Arduino `A0..A5` differential `VAUX` channels (`vaux1`, `vaux9`, `vaux6`, `vaux15`, `vaux5`, `vaux13`) exported over TCP via `iiod`, 118-line MIO+EMIO GPIO, EMIO `ttyPS1` / `i2c-0` / `i2c-1` / `spidev0.0`, Chrony 4.5 NTP, Zynq PCAP DMA FPGA manager, and strict `/dev/mem` protection (`CONFIG_IO_STRICT_DEVMEM=y`).
- **Dual OpenXC7 Verilog FPGA profiles inside BitBake (general I/O + DIY SDR):**
  - **General I/O (`pynq-z1-axi-led.dtbo` + `pynq-z1-axi-led.bin`, 82 pins, 107.00 MHz):** 4 KiB AXI3 slave on M_AXI_GP0 with silent LED reset (`CTRL_REG = 0xF0`), six 8-bit RGB PWM channels (LD4/LD5), PWM audio, 2.50 MHz PDM microphone capture, 1 ms contact debouncers, `IRQ_F2P[0]` (GIC SPI 29), and 52 bidirectional IOBUF EMIO lines across PMOD JA/JB and ChipKIT/Arduino headers.
  - **DIY FPGA SDR (`pynq-z1-sdr.dtbo` + `pynq-z1-sdr.bin`, 78.41 MHz vs 65.00 MHz `FCLK1`):** frees PMOD JA/JB for a 12-bit 65 MSPS AD9226 bus, omits digital `CK_A0..5` IOBUFs and enables Bank 35 `RIOB33` analog pass-transistors (`enable_xadc_vaux_frames.py`) so Arduino `A0..A5` feed unshunted analog voltages into PS-XADC, drives hardware-clamped 64-bit `S_AXI_HP0` (`AFI0`) bursts into the 32 MiB `/dev/pynq-sdr-ring` write-combining `mmap` buffer with `poll(POLLIN)` on `IRQ_F2P[1]` (GIC SPI 30), and implements a 64-bit Q5.27 IEEE-1588 hardware PHC (`/dev/ptp0`).
- **Pure C SDR & real-time userspace without Python or `/dev/mem`:**
  - `pynq-axi-led.ko`, `pynq-fpga-ovl.ko` (generic `dtbo=` loader with automatic XADC `PROG_B` reprobe), and `pynq-sdr-ring.ko` paired with `libiio` + `iiod`, `linuxptp`, `libgpiod-tools`, `i2c-tools`, `spidev-test`, `ethtool`, `rt-tests`, `pynq-axi-sysfs-check`, and `pynq-sdr-check` (~46.5 MiB total disk footprint including both FPGA bitstreams; zero `python3` packages).
- **RSA-2048 Verified Boot, OS hardening, and atomic A/B updates:**
  - Locked-down release bootloader (negative boot delay, Ctrl+C disabled, external boot scripts and raw kernel boot disabled) verifying RSA-2048 FIT configuration signatures against the public key embedded in `u-boot.img`.
  - Four primary MBR partitions (boot, rootfs_a, rootfs_b, data), `/usr/sbin/pynq-ab-update` state-machine utility, and two-cycle automatic panic fallback proven on hardware via the upper nibble of the SLCR reset-status register (`0xF8000258`).
  - Bit-for-bit identical `.wic` images verified across an isolated 5,297-task cold offline rebuild without shared sstate cache.

> **Safety and reversibility policy:** No step in this repository writes QSPI flash or programs Zynq eFUSE bits. All boot and update flows run from MicroSD or RAM.

## Architecture and boot/update flows

### Cold boot, Verified Boot, and dynamic PL configuration

```mermaid
sequenceDiagram
    autonumber
    participant SD as MicroSD (FAT32 + ext4)
    participant ROM as BootROM (Mask ROM)
    participant SPL as U-Boot SPL (192 KiB OCM)
    participant UB as U-Boot 2026.01 (512 MiB DDR3)
    participant KRN as Linux 7.3.7 + Driver
    participant PL as Artix-7 PL Fabric

    ROM->>SD: Read BOOT.BIN header from FAT32
    SD-->>ROM: Load SPL (92 KiB) into on-chip SRAM
    ROM->>SPL: Jump to SPL before external DRAM exists
    Note over SPL: gen_ps7_init_pynq_z1.py tables<br/>PLLs, MIO, 16-bit DDR3-1066 (525 MHz)
    SPL->>SD: Read u-boot.img into initialized DDR3
    SPL->>UB: Hand off execution in DRAM
    UB->>SD: Import uEnv.txt and load image_a.ub / image_b.ub
    Note over UB: Verify RSA-2048 signature (required = "conf")<br/>Check SLCR.REBOOT_STATUS[31:28] trial flag
    UB->>KRN: Boot verified zImage + slot DTB
    KRN->>SD: Mount active ext4 slot (rootfs_a or rootfs_b)
    KRN->>PL: Stream pynq-z1-axi-led.bin via PCAP DMA (~266 ms)
    PL-->>KRN: AXI3 registers at 0x40000000 + IRQ_F2P[0] (SPI 29)
```

### Atomic A/B slot update and hardware panic fallback

```mermaid
stateDiagram-v2
    [*] --> SlotA
    state "Active Slot A (active_slot=a, try_slot=none)" as SlotA
    state "Trial Staged (try_slot=b, SLCR[31:28]=0x0)" as StagedB
    state "Trial Boot B (try_slot=b, SLCR[31:28]=0xa)" as TrialB
    state "Active Slot B (active_slot=b, try_slot=none)" as SlotB
    state "Automatic Fallback to Slot A" as FallbackA

    SlotA --> StagedB : pynq-ab-update install + reboot
    StagedB --> TrialB : U-Boot sets 0xa0000000 in SLCR and boots conf-b
    TrialB --> SlotB : Healthy OS start + pynq-ab-update commit
    TrialB --> FallbackA : Mount failure or panic=5 warm reset preserves 0xa
    FallbackA --> SlotA : U-Boot clears 0xa, boots Slot A + rollback cleans uEnv.txt
```

## Repository layout

- [`meta-pynq-z1-mainline/`](meta-pynq-z1-mainline/) — standalone Yocto Scarthgap BSP and distro layer (`TEMPLATECONF`, U-Boot SPL + PS7 generator, Linux 7.3.7 `PREEMPT_RT`, OpenXC7 FPGA synthesis, kernel modules, RSA-2048 FIT signing, `pynq-ab-update`, and WIC layouts)
- [`linux-kernel/`](linux-kernel/) — complete browseable tree of all modified Linux 7.3.7 kernel sources (`drivers/iio/adc/xilinx-xadc-core.c` and patch), loadable kernel modules (`pynq-axi-led`, `pynq-fpga-ovl`, `pynq-sdr-ring`), Device Trees/Overlays, and kernel config fragments under **GPL-2.0-only**
- [`fpga/`](fpga/) — standalone OpenXC7 / Apio Verilog projects (`fpga/pynq-z1-led/` pure-PL 125 MHz blinky, `fpga/pynq-z1-axi-led/` 82-pin general I/O peripheral, and `fpga/pynq-z1-sdr/` 64-bit `S_AXI_HP0` DMA + IEEE-1588 PHC + Bank 35 `VAUX` SDR design)
- [`articles/`](articles/) — publication-ready articles: [Yocto from scratch tutorial for DOU (UA)](articles/Yocto-From-Scratch-DOU-Article-UA.md), plus full Zynq-7000 hardware deep dives ([Ukrainian](articles/PYNQ-Z1-Yocto-Linux-Mainline-Article-UA.md) and [English](articles/PYNQ-Z1-Yocto-Linux-Mainline-Article-EN.md))
- [`docs/`](docs/) — complete reference guides (including self-contained single-script Appendix A), engineering roadmap, and baseline bring-up notes (UA/EN)
- [`meta-pynq-z1/`](meta-pynq-z1/) — minimal historical stage-1 layer used during initial rootfs bring-up
- [`experiments/pynq-z1-dts/`](experiments/pynq-z1-dts/) — reference scripts and source DTS from early DTB/MDIO/MAC bring-up

## Quick start

1. Clone the pinned Yocto Scarthgap layers and this repository:

   ```bash
   mkdir -p "$HOME/yocto/sources" && cd "$HOME/yocto" &&
   git clone --branch scarthgap --single-branch https://git.yoctoproject.org/poky sources/poky &&
   git clone --branch scarthgap --single-branch https://git.yoctoproject.org/meta-arm sources/meta-arm &&
   git clone --branch scarthgap --single-branch https://github.com/Xilinx/meta-xilinx.git sources/meta-xilinx &&
   git clone --branch scarthgap --single-branch https://github.com/openembedded/meta-openembedded.git sources/meta-openembedded &&
   git -C sources/poky checkout --detach 0096c7084e2bcfb9f136e827a7fe94920744ac6a &&
   git -C sources/meta-arm checkout --detach 0a4b911d9fd63ab29c4532a907fae3282dbdcfe4 &&
   git -C sources/meta-xilinx checkout --detach 79fd6ec8b1d373c9b8aa988d51558c250fc81ad3 &&
   git -C sources/meta-openembedded checkout --detach 96c2c78e13ff1b954715ff3c6d26bddd50a02509 &&
   git clone https://github.com/nick-fedchik/Yocto-Linux-PYNQ-Z1.git repo &&
   ln -s "$HOME/yocto/repo/meta-pynq-z1-mainline" "$HOME/yocto/meta-pynq-z1-mainline"
   ```

2. Generate an operator SSH keypair, initialize the build directory with an **absolute** `TEMPLATECONF` path, and build:

   ```bash
   mkdir -p -m 0700 "$HOME/yocto/keys" &&
   ssh-keygen -t ed25519 -N "" -C "pynq-operator" -f "$HOME/yocto/keys/pynq_operator_ed25519"

   cd "$HOME/yocto" &&
   TEMPLATECONF="$HOME/yocto/meta-pynq-z1-mainline/conf/templates/default" \
     source sources/poky/oe-init-build-env build-mainline
   ```

   Set `PYNQ_RELEASE_SSH_PUBKEY_FILE = "/home/<user>/yocto/keys/pynq_operator_ed25519.pub"` in `conf/local.conf`, then run:

   ```bash
   bitbake pynq-z1-spl-image pynq-z1-ab-release-image
   ```

See [`articles/PYNQ-Z1-Yocto-Linux-Mainline-Article-UA.md`](articles/PYNQ-Z1-Yocto-Linux-Mainline-Article-UA.md) (or [`-EN.md`](articles/PYNQ-Z1-Yocto-Linux-Mainline-Article-EN.md)) for the full architectural walkthrough, hardware verification logs, and MicroSD flashing and A/B update procedures.

## License

All custom and modified source code is published under the license of its respective subsystem (full license texts in [`LICENSES/`](LICENSES/) and [`LICENSE`](LICENSE)):

- **Linux kernel modifications, loadable kernel modules, and Device Trees** ([`linux-kernel/`](linux-kernel/), [`meta-pynq-z1-mainline/recipes-kernel/`](meta-pynq-z1-mainline/recipes-kernel/), [`meta-pynq-z1-mainline/recipes-bsp/devicetree/`](meta-pynq-z1-mainline/recipes-bsp/devicetree/)): **GPL-2.0-only** (userspace ioctl header [`pynq_sdr_ring_uapi.h`](linux-kernel/modules/pynq-sdr-ring/pynq_sdr_ring_uapi.h) under **GPL-2.0-only WITH Linux-syscall-note**; see [`linux-kernel/COPYING`](linux-kernel/COPYING)).
- **U-Boot SPL and PS7 initialization generator** ([`meta-pynq-z1-mainline/recipes-bsp/u-boot/`](meta-pynq-z1-mainline/recipes-bsp/u-boot/)): **GPL-2.0-or-later** (U-Boot board DTS under **GPL-2.0-only**).
- **OpenXC7 Verilog RTL, BitBake recipes, and userspace C utilities** ([`fpga/`](fpga/), `recipes-bsp/fpga/`, `recipes-core/`): **MIT**.
- **Documentation, articles, and general repository files** ([`articles/`](articles/), [`docs/`](docs/)): **Apache-2.0** (see [`LICENSE`](LICENSE)).
