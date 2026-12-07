# Yocto-Linux-PYNQ-Z1

Reproducible custom **Yocto Project Scarthgap** Linux distribution (distro **pynq-z1-mainline**, version 1.0) for the **Digilent PYNQ-Z1** (AMD Zynq-7000 XC7Z020-1CLG400C, dual-core ARM Cortex-A9 + Artix-7 FPGA) built from pinned public sources **without AMD Vivado, Vitis, PetaLinux, or prebuilt PYNQ boot binaries**.

## Key capabilities

- **Custom first- and second-stage bootloaders (U-Boot SPL and U-Boot 2026.01):**
  - `gen_ps7_init_pynq_z1.py` synthesizes all 18 Zynq-7000 PS7 initialization tables (684 register operations across Silicon 1.0, 2.0, and 3.0) directly from AMD UG585 equations, Micron MT41K256M16 / MT41J256M16 RE-125 16-bit DDR3-1066 (525 MHz) JEDEC timings, PYNQ-Z1 MIO pin muxing, FCLK0..3 clocks (100 / 142.86 / 200 / 166.67 MHz), and PCB + CLG400 package flight-time calibration seeds.
  - Cold-booted from MicroSD on two physical Digilent PYNQ-Z1 boards (**pynq1** and **pynq2**, individualized solely via `/boot/uEnv.txt` MAC addresses; **pynq1** earlier ran parallel JTAG Zephyr RTOS experiments while **pynq2** served as the primary Yocto bring-up target) and stress-tested with `memtester 128M 1` (all 16 memory patterns passed; ~38.0 MiB total disk footprint and ~448.3 MiB available out of 478.8 MiB Linux `MemTotal` on 512 MiB DDR3).
- **Mainline Linux 7.3.7 with source Device Trees, USB 2.0 Host, XADC, Watchdog, and Overlays:**
  - Clean source Device Trees for lab and A/B slots (`rootdelay=2 panic=5`), explicit Ethernet PHY node at MDIO address 0 (cutting MACB Ethernet registration from 39.54 s to 1.51 s), USB 2.0 High-Speed Host (`usb1` EHCI over ULPI USB3320 with MIO 46 reset hog), Cadence hardware watchdog (`/dev/watchdog0`), on-chip XADC telemetry (`iio:device0`), 118-line MIO+EMIO GPIO controller, EMIO `ttyPS1` / `i2c-0` / `i2c-1` / `spidev0.0` buses, Chrony 4.5 NTP synchronization, Zynq PCAP DMA FPGA manager, and strict `/dev/mem` protection (`CONFIG_IO_STRICT_DEVMEM=y`).
- **Self-contained OpenXC7 Verilog synthesis inside BitBake:**
  - Runs Icarus Verilog simulation and path-independent Yosys → `nextpnr-xilinx --seed 1` → Project X-Ray synthesis across 82 package pins (achieving 107.00 MHz against the 100 MHz constraint with zero host-path leakage in `hardware.json`) from SHA-256-pinned archives in `DL_DIR`, producing a deterministic `/lib/firmware/pynq-z1-axi-led.bin` bitstream.
  - Instantiates the hard PS7 macro with all 325 inputs explicitly bound (preventing unisolated FIQ halts), implements a 4 KiB AXI3 slave on M_AXI_GP0 (`0x40000000..0x40000FFF`) with silent LED reset (`CTRL_REG = 0xF0`), six 8-bit RGB PWM channels (LD4/LD5), PWM audio (`AUD_PWM`/`AUD_SD`), a 2.50 MHz PDM microphone decimator (`M_CLK`/`M_DATA`), 1 ms contact debouncers, Write-1-to-Clear interrupts on IRQ_F2P[0] (GIC SPI 29 / ID 61), and 52 bidirectional IOBUF EMIO lines across PMOD JA/JB and the ChipKIT/Arduino header.
- **Linux platform driver without raw memory access:**
  - `pynq-axi-led.ko` and `pynq-fpga-ovl.ko` claim the MMIO region in `/proc/iomem`, enable FCLK0 via the Common Clock Framework, expose 10 standard Linux LED class devices (`ld0..3` + `red/green/blue` `ld4..5`) plus audio and PDM microphone sysfs attributes, and handle hardware interrupts via a threaded `IRQF_ONESHOT` handler waking `poll(POLLPRI)` listeners through sysfs notifications.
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

- [`meta-pynq-z1-mainline/`](meta-pynq-z1-mainline/) — standalone Yocto Scarthgap BSP and distro layer (`TEMPLATECONF`, U-Boot SPL + PS7 generator, Linux 7.3.7, OpenXC7 FPGA synthesis, kernel modules, RSA-2048 FIT signing, `pynq-ab-update`, and WIC layouts)
- [`fpga/`](fpga/) — standalone OpenXC7 / Apio Verilog projects (`fpga/pynq-z1-led/` pure-PL 125 MHz blinky and `fpga/pynq-z1-axi-led/` PS7 + AXI3 + IRQ peripheral with Icarus Verilog testbench)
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

Repository default license is **Apache-2.0** (see [`LICENSE`](LICENSE)); individual BitBake recipes, Verilog RTL, Linux kernel modules/DTS, and U-Boot SPL files carry explicit SPDX license headers (MIT, GPL-2.0-only, and GPL-2.0-or-later — full texts in [`LICENSES/`](LICENSES/)).
