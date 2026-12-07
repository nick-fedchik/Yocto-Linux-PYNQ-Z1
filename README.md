# Yocto-Linux-PYNQ-Z1

Reproducible custom **Yocto Project (`scarthgap`)** Linux distribution (`DISTRO = "pynq-z1-mainline"`, `v1.0`) for the **Digilent PYNQ-Z1** (`Xilinx Zynq-7000 XC7Z020-1CLG400C`, dual-core Cortex-A9 + Artix-7 FPGA) built from public sources **without AMD Vivado, Vitis, PetaLinux, or prebuilt PYNQ boot binaries**.

## Key capabilities

- **Custom first- and second-stage bootloaders (`U-Boot SPL / U-Boot 2026.01`):**
  - `gen_ps7_init_pynq_z1.py` synthesizes all 18 Zynq-7000 `ps7_init_gpl.c` tables (`684` operations across Silicon `1.0`, `2.0`, and `3.0`) directly from **AMD UG585** equations, **Micron `MT41K256M16` / `MT41J256M16 RE-125`** 16-bit DDR3-1066 (`525 MHz`) JEDEC timings, PYNQ-Z1 MIO muxing, `FCLK0..3` (`100 / 142.86 / 200 / 166.67 MHz`), and PCB + `CLG400` flight-time calibration seeds.
  - Cold-booted from MicroSD on physical `pynq2` silicon (`BootROM → SPL → u-boot.img → FIT → Linux 7.3.7`) and stress-tested with `memtester 128M 1` (`16/16` patterns passed).
- **Mainline Linux `7.3.7` + custom source Device Trees & Overlays:**
  - Clean `zynq-pynq-z1-ps-{draft,slota,slotb}.dts` (`rootdelay=2 panic=5` on A/B slots), explicit `ethernet-phy@0` (`macb` probe cut from `39.54 s` to `1.51 s`), per-board MAC provisioning via `/boot/uEnv.txt`, `Chrony 4.5` NTP sync, `zynq-fpga` PCAP DMA manager, `of-fpga-region`, and `CONFIG_IO_STRICT_DEVMEM=y`.
- **Self-contained OpenXC7 Verilog RTL synthesis inside BitBake (`pynq-z1-axi-led-fpga`):**
  - Runs `iverilog`/`vvp` simulation and `yosys` → `nextpnr-xilinx` → `fasm2frames` → `xc7frames2bit` (`Fmax = 123.55 MHz` vs `100 MHz`) from SHA-256-pinned archives in `DL_DIR`, producing deterministic `/lib/firmware/pynq-z1-axi-led.bin`.
  - Instantiates `PS7` (`325/325` inputs explicitly driven, preventing unisolated `nFIQ` halts in `__fiq_svc`), implements a 4 KiB `M_AXI_GP0` AXI3 slave (`0x40000000..0x40000FFF`, `FIXED`/`INCR`/`WRAP`, `WSTRB`, `DECERR`), 1 ms contact debouncers on `SW[1:0]` and `BTN[3:0]`, and `W1C` interrupt generation on `IRQF2P[0]` (`GIC ID 61` / `GIC_SPI 29`).
- **Linux platform driver without `/dev/mem` (`pynq-axi-led.ko` + `pynq-fpga-ovl.ko`):**
  - Claims `40000000-40000fff` in `/proc/iomem`, enables `FCLK0` via CCF, registers `pynq-z1:green:ld0..3` in Linux `leds` (`heartbeat`), and handles `IRQ_F2P[0]` via `IRQF_ONESHOT` threaded IRQ + `sysfs_notify` (`poll(POLLPRI)`), verified by `pynq-axi-sysfs-check`.
- **RSA-2048 Verified Boot, OS hardening, and atomic A/B updates (`pynq-z1-ab-release-image`):**
  - Locked-down `pynq-u-boot-spl-release` (`CONFIG_BOOTDELAY=-2`, no `Ctrl-C`, no `boot.scr`, no `CMD_BOOTZ`, embedded RSA-2048 public key with `required = "conf"`).
  - Four primary MBR partitions (`boot`, `rootfs_a`, `rootfs_b`, `data`), C state-machine tool `/usr/sbin/pynq-ab-update` (`status`, `install`, `commit`, `rollback`), and two-cycle automatic panic fallback proven on `pynq2` silicon via upper nibble `0xa0000000` of `SLCR.REBOOT_STATUS` (`0xF8000258`).
  - Bit-for-bit identical `.wic` images verified across an isolated 5,297-task cold offline build (`SSTATE_DIR` empty, `BB_NO_NETWORK = "1"`).

> **Safety & reversibility policy:** No step in this repository writes QSPI flash or programs Zynq eFUSEs. All boot and update flows run from MicroSD or RAM.

## Repository layout

- `meta-pynq-z1-mainline/` — standalone Yocto Scarthgap BSP & distro layer (`DISTRO = "pynq-z1-mainline"`, `MACHINE = "pynq-z1"`, `TEMPLATECONF`, U-Boot SPL + PS7 generator, Linux 7.3.7, OpenXC7 FPGA synthesis, kernel modules, RSA-2048 FIT signing, `pynq-ab-update`, and lab/release WIC recipes)
- `fpga/` — standalone OpenXC7 / Apio Verilog projects (`fpga/pynq-z1-led/` pure-PL 125 MHz blinky and `fpga/pynq-z1-axi-led/` `PS7` + `M_AXI_GP0` + `IRQ_F2P` peripheral with `iverilog` testbench)
- `articles/` — publication-ready engineering articles ([Ukrainian](articles/PYNQ-Z1-Yocto-Linux-Mainline-Article-UA.md) and [English](articles/PYNQ-Z1-Yocto-Linux-Mainline-Article-EN.md))
- `docs/` — complete reference guides (including self-contained single-script Appendix A), engineering roadmap, and baseline bring-up notes (UA/EN)
- `meta-pynq-z1/` — minimal historical stage-1 layer used during initial baseline bring-up
- `experiments/pynq-z1-dts/` — small reference scripts and source DTS from early DTB/MDIO/MAC bring-up

## Quick start

1. Clone the pinned Yocto **Scarthgap** layers and this repository:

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

2. Generate your operator SSH key and optional persistent FIT signing keypair, initialize the build directory with an **absolute** `TEMPLATECONF` path, and build:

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

See [`articles/PYNQ-Z1-Yocto-Linux-Mainline-Article-UA.md`](articles/PYNQ-Z1-Yocto-Linux-Mainline-Article-UA.md) (or [`-EN.md`](articles/PYNQ-Z1-Yocto-Linux-Mainline-Article-EN.md)) for the full architectural walkthrough, hardware verification logs, and MicroSD flashing/A-B update procedures.

## License

Repository default license is **Apache-2.0** (see [`LICENSE`](LICENSE)); individual BitBake recipes, Verilog RTL, Linux kernel modules/DTS, and U-Boot SPL files carry explicit `SPDX-License-Identifier` headers (`MIT`, `GPL-2.0-only`, and `GPL-2.0-or-later` — full texts in [`LICENSES/`](LICENSES/)).
