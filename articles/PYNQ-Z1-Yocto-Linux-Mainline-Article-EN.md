# PYNQ-Z1: reproducible custom Yocto distribution with Linux 7.3.7, U-Boot SPL, and OpenXC7

An engineering guide to building, hardware-testing, and hardening an embedded Zynq-7000 system

**Status as of December 7, 2026.** The `meta-pynq-z1-mainline` layer defines
distribution **pynq-z1-mainline** (version 1.0) for the Digilent PYNQ-Z1
(XC7Z020-1CLG400C) with no prebuilt PYNQ binaries or proprietary EDA tools. It
builds first- and second-stage U-Boot SPL and U-Boot 2026.01 with a Python
generator synthesizing PS7 and 16-bit DDR3-1066 initialization tables from AMD
UG585 equations, an RSA-2048 signed FIT container, Linux 7.3.7, and dual-slot
atomic A/B updates with automatic panic fallback. Programmable-logic bitstreams
are synthesized from Verilog RTL by the open OpenXC7 toolchain directly inside
BitBake, loaded through Device Tree Overlays, and driven by a Linux platform
driver supporting hardware interrupts.

---

## 1. Problem statement, architecture, and scope boundaries

Typical Zynq-7000 board distributions rely on prebuilt vendor handoff artifacts:
a proprietary first-stage bootloader (`zynq_fsbl.elf`), Vivado-exported memory
initialization tables, vendor kernel branches, and precompiled FPGA bitstreams.
That coupling complicates long-term maintenance: kernel upgrades, security
audits, and clean rebuilds stall whenever early boot or programmable-logic
configuration cannot be reproduced from auditable sources.

This guide constructs a compact Yocto Scarthgap distribution for the **Digilent
PYNQ-Z1** in which **every replaceable component** compiles from pinned public
sources and is validated step by step in emulation and on physical hardware.

### 1.1. Key Zynq-7000 blocks and domain interaction

Zynq-7000 combines two domains connected through on-chip buses and control
registers:
- **PS (Processing System) and PL (Programmable Logic)** — dual-core ARM
  Cortex-A9 subsystem with hard peripherals and DDR controller alongside
  7-series Artix-7 programmable fabric on the same die;
- **OCM (On-Chip Memory)** — internal SRAM (up to 192 KiB available at boot)
  into which BootROM loads the first-stage program before external DDR3 is
  initialized;
- **SLCR (System Level Control Registers, base `0xF8000000`)** — control block
  configuring PLLs, clocks, MIO pin muxing, PS–PL level shifters, and reset
  status registers;
- **PCAP (Processor Configuration Access Port)** — hardware DMA engine through
  which the ARM cores stream configuration bitstreams into the PL fabric;
- **PS7, M_AXI_GP0, and IRQ_F2P / GIC** — the hard processor macro in the FPGA
  netlist, the 32-bit AXI3 master port from PS to PL registers, and fabric
  interrupt lines feeding the ARM Generic Interrupt Controller (GIC);
- **FIT (`image.ub`) and Device Tree Overlay (`.dtbo`)** — U-Boot's Flattened
  Image Tree carrying kernel, FDT, overlays, and cryptographic signatures, and
  a compiled overlay describing dynamic PL peripherals;
- **W1C (Write-1-to-Clear) and eFUSE** — status bits cleared by writing 1, and
  irreversible one-time-programmable silicon security fuses.

```mermaid
flowchart TB
    subgraph SD["External MicroSD Card (MBR Layout)"]
        P1["Partition 1: FAT32 boot<br/>BOOT.BIN, u-boot.img, uEnv.txt<br/>image_a.ub, image_b.ub"]
        P23["Partitions 2 and 3: ext4 rootfs_a / rootfs_b<br/>Linux OS, kernel modules, PL firmware"]
        P4["Partition 4: ext4 data<br/>Persistent state (32 MiB)"]
    end

    subgraph PS["Zynq-7000 Processing System (PS)"]
        ROM["Mask BootROM"] --> OCM["On-Chip Memory 192 KiB<br/>U-Boot SPL + PS7 init tables"]
        OCM --> DDR["DDR3-1066 Controller (16-bit, 512 MiB)<br/>U-Boot 2026.01 and Linux 7.3.7"]
        CPU["Dual Cortex-A9 + GIC Controller"] <--> DDR
        SLCR["SLCR Registers and PCAP DMA"] <--> CPU
    end

    subgraph PL["Artix-7 Programmable Logic (PL, OpenXC7)"]
        PS7M["Hard PS7 Macro (all 325 inputs bound)"]
        AXI["axi_led_ctrl (4 KiB AXI3 Slave)<br/>1 ms Debouncer + W1C IRQ Registers"]
        IO["Board I/O: LED0..3, SW0..1, BTN0..3"]
        PS7M -->|"M_AXI_GP0 bus + FCLK0 100 MHz"| AXI
        AXI -->|"IRQ_F2P[0] interrupt (GIC SPI 29)"| PS7M
        AXI <--> IO
    end

    P1 -->|"Early boot read"| ROM
    P1 -->|"RSA-2048 signed FIT"| DDR
    P23 <-->|"Root filesystem mount"| DDR
    SLCR -->|"Bitstream DMA (~266 ms)"| PL
    CPU <-->|"MMIO and interrupts"| PS7M
```

### 1.2. Image profiles provided by the layer

The layer retains both incremental bring-up targets and hardened release
profiles:

| Image recipe | Purpose | Bootloader and FIT | Userspace access and PL |
|---|---|---|---|
| `pynq-z1-mainline-image` | Initial check of Linux 7.3.7 atop stock PYNQ boot files | Prebuilt PYNQ v3.1.1 `BOOT.BIN` and `boot.scr` + repackaged DTB | Bench passwordless login, no custom PL |
| `pynq-z1-integrated-image` | Intermediate check of Yocto boot script and FIT with stock first stage | Prebuilt PYNQ `BOOT.BIN` + Yocto-built `boot.scr` and lab FIT | Bench passwordless login, no custom PL |
| `pynq-z1-spl-image` | Full-stack laboratory image with zero prebuilt binaries | Custom SPL, `u-boot.img`, `boot.scr`, unsigned lab FIT | Isolated bench only: OpenXC7 firmware, DT overlays, kernel driver, diagnostic tools |
| `pynq-z1-release-image` | Single-slot hardened release profile | Locked release U-Boot without boot scripts + RSA-2048 signed FIT | Locked passwords, SSH key-only operator, scoped `sudo`, `memtester` |
| `pynq-z1-ab-release-image` | Primary dual-slot hardened profile with atomic updates | RSA-2048 signed FIT + A/B slot switching and warm-reset fallback | Four partitions (`boot`, `rootfs_a`, `rootfs_b`, `data`), `pynq-ab-update`, PL driver with interrupts |

Unlike the vendor stock image (designed around interactive Jupyter notebooks,
Python libraries, and HDMI multimedia demos), the custom distribution is
tailored for real-time laboratory work with radio-electronic peripherals:

| Metric | Stock PYNQ v3.1.1 (Ubuntu 22.04) | Custom pynq-z1-mainline 1.0 |
|---|---|---|
| Target purpose | General-purpose educational showcase (Jupyter, Python, HDMI video) | Real-time laboratory platform for radio-electronic peripherals (pure C stack) |
| Kernel and bootloaders | Vendor Linux 6.6.10, U-Boot 2024.01, closed FSBL | Mainline Linux 7.3.7 PREEMPT_RT, open U-Boot SPL and U-Boot 2026.01 |
| Disk image and actual used space | ~7.8 GiB image (>5 GiB used) | 270 MiB image (~46 MiB used including both PL bitstreams and C tools; 20 MiB rootfs archive) |
| Available RAM at idle (512 MiB DDR3) | ~150–220 MiB (Jupyter, systemd, background services) | ~414.6 MiB available plus 32 MiB dedicated `sdr_dma_ring` (`0x1c000000`); OS and services use ~32 MiB |
| FPGA toolchain | Proprietary Vivado and prebuilt `base.bit` | Open Verilog synthesis (OpenXC7) inside BitBake (general I/O and DIY SDR profiles) |
| Security, SBOM, and updates | Default `xilinx` password, single slot, manual `apt` | SSH keys, RSA-2048 Verified Boot, dual-slot A/B panic fallback, SPDX |
| Board hardware support | Full PYNQ Base Overlay (including HDMI and Python API) | SMP Cortex-A9, DDR3, MicroSD, Gigabit Ethernet, USB 2.0 Host, Watchdog, XADC (6 external A0..A5 VAUX channels + `iiod`), PWM audio and PDM mic, LED0..3, RGB LD4..5, debounced buttons/switches with IRQ, PMOD JA/JB, ChipKIT/Arduino header (UART1, I2C0/1, SPI0, EMIO GPIOs), 64-bit S_AXI_HP0 DMA ring, and `/dev/ptp0` PHC |

### 1.3. Explicit boundaries and assumptions

1. **Immutable BootROM and non-destructive board policy.** Zynq-7000's primary
   boot code is fixed in internal mask ROM ([AMD UG585](https://docs.amd.com/r/en-US/ug585-zynq-7000-SoC-TRM/Introduction?contentId=PvZeLartPjz3snIQEJvTLg)).
   Nothing in this guide writes QSPI flash or burns irreversible eFUSE bits:
   every test runs from MicroSD or RAM, keeping the reference SD card untouched.
2. **Kernel branch lifecycle.** The recipe pins **Linux 7.3.7** from
   [kernel.org](https://www.kernel.org/) by SHA-256 with full real-time
   preemption (`CONFIG_PREEMPT_RT=y`). As of December 2026, the 7.3.y series is
   classified as stable (planned as a candidate longterm branch per the
   [stable maintainer's note](https://lore.kernel.org/all/2026110241-yarn-tweak-084d@gregkh/),
   but not officially LTS until designated on kernel.org).
3. **Compatibility boundaries vs stock PYNQ v3.1.1.** Two interchangeable open
   OpenXC7 bitstreams are included — general I/O (`pynq-z1-axi-led.dtbo`) and
   DIY SDR (`pynq-z1-sdr.dtbo`). Five explicit boundaries relative to the vendor
   stock image remain:
   - **HDMI RX and HDMI TX video (TMDS):** only the DDC control bus (`/dev/i2c-1`)
     is active, without high-speed TMDS SERDES, AXI VDMA, or a DRM framebuffer;
   - **QSPI flash (16 MiB):** intentionally disabled in the Device Tree to
     prevent accidental overwrites of board flash;
   - **ALSA PCM streaming audio:** tone PWM and windowed PDM bit-density sysfs
     attributes are provided instead of a CIC decimator and ALSA DMA audio driver
     for `.wav` playback/capture;
   - **Overlay-switched digital vs analog mode on Arduino A0..A5:** in
     `pynq-z1-axi-led.dtbo`, header pins A0..A5 operate as 3.3 V digital EMIO
     GPIOs, whereas `pynq-z1-sdr.dtbo` disconnects the Bank 13 digital buffers
     and enables Bank 35 `RIOB33` analog pass-transistors so `vaux1`, `vaux9`,
     `vaux6`, `vaux15`, `vaux5`, and `vaux13` measure unshunted voltages via
     PS-XADC and `iiod`;
   - **PYNQ software stack and MicroBlaze IOPs:** instead of Ubuntu, `apt`,
     Jupyter, Python 3, the `pynq` library (XRT/CMA), and three soft-core
     MicroBlaze I/O processors, pure C Linux interfaces (`/dev/pynq-sdr-ring`,
     `/dev/ptp0`, `iiod`, `/dev/gpiochip0`, `/dev/spidev0.0`, `/dev/i2c-0`,
     `/dev/ttyPS1`, `fpga_manager`) are used.
4. **Verified Boot threat model.** RSA-2048 signatures authenticate FIT
   configurations (kernel, base FDT, and overlays) against the public key
   embedded in `u-boot.img` without burning eFUSEs. Because BootROM loads
   `BOOT.BIN` from an unencrypted FAT32 partition without hardware RSA checks,
   and the ext4 slots do not use dm-verity or a monotonic anti-rollback counter,
   this scheme protects remote field updates against image corruption or
   substitution rather than defending against physical SD tampering.

---

## 2. Build environment, distro configuration, and quick start

### 2.1. Ubuntu host preparation and Yocto Scarthgap source layers

Run builds as an ordinary unprivileged user (never under `sudo`) on Ubuntu
22.04, 24.04, or 26.04 with at least 100 GiB of free disk space. Install the
required Yocto, U-Boot, and Device Tree packages:

```bash
sudo apt update &&
sudo apt install build-essential chrpath cpio debianutils device-tree-compiler \
  diffstat fdisk file gawk gcc git iputils-ping libacl1 liblz4-tool locales \
  mtools python3 python3-git python3-jinja2 python3-pexpect python3-pip \
  python3-subunit socat texinfo u-boot-tools unzip wget xz-utils zstd &&
sudo locale-gen en_US.UTF-8
```

**Unprivileged user namespaces on Ubuntu 24.04+ and 26.04.** If
`unshare --user --map-root-user true` fails with `Operation not permitted` due
to AppArmor restrictions, avoid disabling the kernel protection globally. With
administrator approval on a workstation, bind a dedicated Python binary to an
AppArmor profile restricted to your developer group:

```bash
sudo install -d -o root -g root -m 0755 /usr/local/libexec/yocto &&
sudo install -o root -g "$(id -gn)" -m 0750 \
  /usr/bin/python3.12 /usr/local/libexec/yocto/python3 &&
sudo tee /etc/apparmor.d/yocto-bitbake-python >/dev/null <<'EOF' &&
abi <abi/4.0>,
include <tunables/global>

profile yocto-bitbake-python /usr/local/libexec/yocto/python3 flags=(unconfined) {
  userns,
}
EOF
sudo apparmor_parser -r /etc/apparmor.d/yocto-bitbake-python
```

Fetch the pinned external Yocto Scarthgap layers (BitBake 2.8):

| Layer | Repository | Pinned commit |
|---|---|---|
| `poky` | https://git.yoctoproject.org/poky | `0096c7084e2bcfb9f136e827a7fe94920744ac6a` |
| `meta-arm` | https://git.yoctoproject.org/meta-arm | `0a4b911d9fd63ab29c4532a907fae3282dbdcfe4` |
| `meta-xilinx` | https://github.com/Xilinx/meta-xilinx.git | `79fd6ec8b1d373c9b8aa988d51558c250fc81ad3` |
| `meta-openembedded` | https://github.com/openembedded/meta-openembedded.git | `96c2c78e13ff1b954715ff3c6d26bddd50a02509` |

```bash
mkdir -p "$HOME/yocto/sources" && cd "$HOME/yocto" &&
git clone --branch scarthgap --single-branch https://git.yoctoproject.org/poky sources/poky &&
git clone --branch scarthgap --single-branch https://git.yoctoproject.org/meta-arm sources/meta-arm &&
git clone --branch scarthgap --single-branch https://github.com/Xilinx/meta-xilinx.git sources/meta-xilinx &&
git clone --branch scarthgap --single-branch https://github.com/openembedded/meta-openembedded.git sources/meta-openembedded &&
git -C sources/poky checkout --detach 0096c7084e2bcfb9f136e827a7fe94920744ac6a &&
git -C sources/meta-arm checkout --detach 0a4b911d9fd63ab29c4532a907fae3282dbdcfe4 &&
git -C sources/meta-xilinx checkout --detach 79fd6ec8b1d373c9b8aa988d51558c250fc81ad3 &&
git -C sources/meta-openembedded checkout --detach 96c2c78e13ff1b954715ff3c6d26bddd50a02509
```

Clone the project repository and link `meta-pynq-z1-mainline`:

```bash
git clone https://github.com/nick-fedchik/Yocto-Linux-PYNQ-Z1.git "$HOME/yocto/repo" &&
ln -s "$HOME/yocto/repo/meta-pynq-z1-mainline" "$HOME/yocto/meta-pynq-z1-mainline"
```

### 2.2. Release keys and environment initialization via TEMPLATECONF

Before building hardened release images, prepare two key sets outside the build
directory:

1. **Operator SSH public key (mandatory to log into release images).** Release
   recipes lock both root and operator passwords and disable SSH password
   authentication. If `PYNQ_RELEASE_SSH_PUBKEY_FILE` is left empty, the build
   succeeds without error, but the flashed image has no login path:

   ```bash
   mkdir -p -m 0700 "$HOME/yocto/keys" &&
   ssh-keygen -t ed25519 -N "" -C "pynq-operator" \
     -f "$HOME/yocto/keys/pynq_operator_ed25519"
   ```

2. **RSA-2048 FIT signing keypair (required for bit-for-bit reproducibility
   across build directories).** When `PYNQ_FIT_KEY_DIR` is unset, the helper
   recipe generates an ephemeral keypair inside the build directory, changing
   `u-boot.img` and `image.ub` checksums on each clean build:

   ```bash
   mkdir -p -m 0700 "$HOME/yocto/keys/fit-keys" &&
   openssl genpkey -algorithm RSA \
     -pkeyopt rsa_keygen_bits:2048 -pkeyopt rsa_keygen_pubexp:65537 \
     -out "$HOME/yocto/keys/fit-keys/pynq-fit.key" &&
   chmod 0600 "$HOME/yocto/keys/fit-keys/pynq-fit.key" &&
   openssl req -batch -new -x509 \
     -key "$HOME/yocto/keys/fit-keys/pynq-fit.key" \
     -out "$HOME/yocto/keys/fit-keys/pynq-fit.crt" \
     -days 3650 -subj "/CN=PYNQ-Z1 Release FIT Key/"
   ```

Initialize the build directory using an **absolute** `TEMPLATECONF` path (Poky's
setup script changes into the new build directory before resolving the template,
so relative paths fail outside the home workspace):

```bash
export PATH="/usr/local/libexec/yocto:$PATH"
cd "$HOME/yocto" &&
test ! -e build-mainline && test ! -L build-mainline &&
TEMPLATECONF="$HOME/yocto/meta-pynq-z1-mainline/conf/templates/default" \
  source sources/poky/oe-init-build-env build-mainline
```

The template configures all required layers without the legacy stage-1 layer or
forced variable overrides. Add your paths to `conf/local.conf`:

```bitbake
DL_DIR ?= "${TOPDIR}/../build/downloads"
SSTATE_DIR ?= "${TOPDIR}/../build/sstate-cache"

# Enables passwordless root login ONLY in the bench pynq-z1-spl-image:
EXTRA_IMAGE_FEATURES += "debug-tweaks"

PYNQ_FIT_KEY_DIR = "/home/<user>/yocto/keys/fit-keys"
PYNQ_RELEASE_SSH_PUBKEY_FILE = "/home/<user>/yocto/keys/pynq_operator_ed25519.pub"

# Optional: fully offline build AFTER DL_DIR has been populated once:
# BB_NO_NETWORK = "1"

BB_NUMBER_THREADS ?= "16"
PARALLEL_MAKE ?= "-j 16"
```

### 2.3. Building images, board provisioning, and MicroSD flashing

An initial BitBake run with an empty download cache requires network access to
fetch upstream tarballs and the three SHA-256-pinned OpenXC7 archives;
subsequent or clean-room builds can run completely offline:

```bash
bitbake pynq-z1-spl-image pynq-z1-ab-release-image
```

Write the `.wic` image only to a dedicated, verified MicroSD card (writing
destroys all data on the target device; inspect `lsblk` output first to confirm
a whole removable disk with no mounted partitions) and verify every written byte
with `cmp`:

```bash
SD=/dev/REPLACE_WITH_VERIFIED_WHOLE_DISK
IMG="$HOME/yocto/build-mainline/tmp/deploy/images/pynq-z1/pynq-z1-ab-release-image-pynq-z1.rootfs.wic"
test "$(lsblk -dnro TYPE "$SD")" = "disk" &&
test -z "$(lsblk -nrpo MOUNTPOINTS "$SD" | tr -d '[:space:]')" &&
sudo dd if="$IMG" of="$SD" bs=4M conv=fsync status=progress &&
sync && sudo blockdev --flushbufs "$SD" &&
sudo cmp -n "$(stat -Lc %s "$IMG")" "$IMG" "$SD"
```

Then mount partition 1 (FAT32, volume label boot), create `uEnv.txt` with the
board's unique MAC address, and cleanly unmount:

```bash
sudo mkdir -p /mnt/pynq-boot &&
sudo mount /dev/mmcblk0p1 /mnt/pynq-boot &&
printf 'board_ethaddr=b2:08:70:48:39:df\nactive_slot=a\n' | \
  sudo tee /mnt/pynq-boot/uEnv.txt >/dev/null &&
sync && sudo umount /mnt/pynq-boot
```

---

## 3. First- and second-stage bootloaders: U-Boot SPL 2026.01 and open PS7/DDR3 initialization

### 3.1. Why U-Boot SPL was chosen over standalone FSBL

At power-on in SD boot mode, BootROM reads `BOOT.BIN` into OCM (192 KiB
available) before external DDR3 is running. Yocto offers two incompatible
first-stage routes:
- **Standalone FSBL** pulls in `meta-xilinx-standalone`, compiles separate
  bare-metal libraries with FSBL-specific register-init macros, and requires
  Bootgen packaging.
- **U-Boot SPL** builds from the same GPL-2.0-or-later codebase as main U-Boot,
  fits in 92 KiB of OCM, links `ps7_init_gpl.c` directly, formats `spl/boot.bin`
  via `mkimage -T zynqimage` without Bootgen, brings up PLLs and DDR3, and loads
  `u-boot.img` into initialized DRAM.

```mermaid
sequenceDiagram
    autonumber
    participant SD as MicroSD Card
    participant ROM as Factory BootROM
    participant SPL as U-Boot SPL in 192 KiB OCM
    participant UB as U-Boot 2026.01 in 512 MiB DDR3
    participant KRN as Linux 7.3.7 Kernel

    ROM->>SD: Read BOOT.BIN header from FAT32 partition
    SD-->>ROM: Copy SPL (92 KiB) into internal SRAM
    ROM->>SPL: Transfer control before external DRAM exists
    Note over SPL: Execute gen_ps7_init_pynq_z1.py tables<br/>Configure PLLs, MIO, and 16-bit DDR3-1066
    SPL->>SD: Read u-boot.img container into DDR3
    SPL->>UB: Jump to full second-stage bootloader in DRAM
    UB->>SD: Import uEnv.txt and load image_a.ub or image_b.ub
    Note over UB: Verify RSA-2048 signature against control DTB<br/>Inspect SLCR.REBOOT_STATUS trial nibble
    UB->>KRN: Boot verified zImage and slot DTB
    KRN->>SD: Mount active ext4 rootfs (rootfs_a or rootfs_b)
```

We therefore use **U-Boot SPL 2026.01** with `zynq-pynq-z1-lab.dts` and disabled
SPI/QSPI controller drivers and storage-write commands. Inspect the built
containers on the host with:

```bash
dumpimage -l tmp/deploy/images/pynq-z1/pynq-z1-spl-lab/boot.bin
dumpimage -l tmp/deploy/images/pynq-z1/pynq-z1-spl-lab/u-boot.img
fdtget tmp/deploy/images/pynq-z1/pynq-z1-spl-lab/u-boot-spl.dtb / model
```

### 3.2. Synthesizing PS7 initialization tables from AMD UG585 equations without Vivado

Mainline U-Boot has no PYNQ-Z1 PS7 initializer, and its Zybo Z7-20 file is
incompatible: it sets a 32-bit DDR3 bus, a 33.33 MHz input oscillator, and
UART1, whereas PYNQ-Z1 uses a **16-bit** DDR3 chip, a 50 MHz reference crystal,
and UART0 on MIO 14..15.

During initial hardware bring-up we temporarily used a public GPL-2.0-or-later
`ps7_init_gpl.c` for the related Digilent Arty Z7-20 after confirming operation
equivalence with the reference PYNQ-Z1 bootloader across PLL, DDR3, and MIO
tables (differing only in auxiliary PL clock dividers). However, that file still
originated from Vivado's generator.

To remove that dependency completely, `recipes-bsp/u-boot/files/gen_ps7_init_pynq_z1.py`
computes all 18 tables (684 register operations across Silicon 1.0, 2.0, and
3.0) during SPL preparation directly from board parameters and TRM equations:

```mermaid
mindmap
  root((PS_CLK Crystal 50 MHz))
    ARM PLL ×26 — 1300 MHz
      Dual Cortex-A9 SMP — 650 MHz in 6:2:1 mode
    DDR PLL ×21 — 1050 MHz
      DDR_3X Bus — 525 MHz for DDR3-1066
      Internal DDR_2X — 350 MHz
      DCI Impedance Calibration — 10.10 MHz ÷52÷2
    IO PLL ×20 — 1000 MHz
      PS Peripherals
        QSPI and PCAP DMA — 200 MHz
        GEM0 RGMII Ethernet — 125 MHz
        UART0 Console — 100 MHz
        SDIO0 Card Controller — 50 MHz
      PL Fabric Clocks
        FCLK0 ÷5÷2 — 100.00 MHz
        FCLK1 ÷7÷1 — 142.86 MHz
        FCLK2 ÷5÷1 — 200.00 MHz
        FCLK3 ÷3÷2 — 166.67 MHz
```

1. **PLLs and clock tree (AMD UG585 Ch. 25 and Table 25-6).** From the 50 MHz
   crystal, loop-filter constants, PLL multipliers, and peripheral/fabric clock
   dividers are computed for the full hierarchy shown above.
2. **MIO 0..53 mux, DDRIOB buffers, and peripheral resets.** Bank 0 (MIO 0..15)
   is configured for LVCMOS 3.3V (QSPI, UART0 on pins 14..15, Ethernet PHY reset
   on MIO 9); Bank 1 (MIO 16..53) uses LVCMOS 1.8V (GEM0 RGMII on 16..27, USB0
   ULPI on 28..39, SD0 on 40..45 with card detect on MIO 47, USB reset on
   MIO 46, and MDIO on 52..53). For 16-bit DDR3, DDRIOB enables active byte
   lanes 0..1 and parks unused lanes 2..3 with internal pull-ups. UART0 dividers
   produce 115,207 baud (+0.006% error), and masked GPIO writes emit 1 ms reset
   pulses on MIO 46 and MIO 9 without disturbing neighboring pins.
3. **JEDEC DDR3-1066F timings and PCB trace-delay calibration seeds (UG585
   Ch. 10.6.4).** For Micron MT41K256M16 / MT41J256M16 RE-125 (512 MiB, 15 rows,
   10 columns, 3 banks, 1.9048 ns clock period, CL = 7, CWL = 6, BL = 8,
   tRC = 48.91 ns, tRAS = 35 ns, tFAW = 40 ns, tRFC = 300 ns, tRRD = 10 ns,
   tWR = 15 ns), the generator computes mode registers, the 15-row address map,
   and per-lane PHY training seeds from PYNQ-Z1 PCB trace lengths (clock
   25.8 mm, DQS0/1 15.6 and 18.8 mm, DQ0/1 16.5 and 18.0 mm at 160 ps/in) plus
   CLG400 package flight times.

The generated output matched the reference PYNQ-Z1 sequence across all 684 of
684 operations. Booting the new SPL in QEMU confirmed the expected SLCR clock
hierarchy in `/sys/kernel/debug/clk/clk_summary`. Note that QEMU validates SLCR
register writes and clock divider math, but does **not** model DDR3 electrical
timings, PHY leveling, PLL lock, or PS–PL level shifters; pre-power-on DDR3
confidence rests on exact 684-operation equivalence with the Silicon 3.0 tables
already stress-tested on physical hardware.

### 3.3. Incremental hardware validation and DDR3 stress testing

Our laboratory bench has two identical physical Digilent PYNQ-Z1 boards,
designated **pynq1** and **pynq2** on the local network: **pynq1** remained
wired in JTAG mode for parallel Zephyr RTOS experiments (and lent a spare
MicroSD card after backup), while all Yocto Linux hardware validation ran on
**pynq2** with its original SD card set aside untouched as a recovery baseline.
Bootloader replacement on pynq2 was validated in four sequential steps (full
checksums of intermediate and current binaries are listed in section 8.1):

1. **Second-stage U-Boot 2026.01 in RAM.** Loaded at `0x04000000` over TFTP from
   the stock bootloader after disabling instruction and data caches, confirming
   UART console, Gigabit Ethernet, and TFTP Linux 7.3.7 boot.
2. **First-stage SPL in OCM over JTAG.** After clean rootfs unmount and OCM map
   reset, OpenOCD loaded `u-boot-spl.elf` into internal SRAM; the chip executed
   the Silicon 3.0 path, initialized 16-bit 525 MHz DDR3, read `u-boot.img` from
   SD, and booted Linux 7.3.7.
3. **Cold MicroSD boot.** Cold power-on verified the complete chain from factory
   BootROM through custom SPL and `u-boot.img` into SMP Linux 7.3.7 (490,264 kB
   usable RAM, two 64 MiB tmpfs copy checks, Gigabit Ethernet, SSH, one warm
   `reboot`, and two hardware system resets). Excerpt from the physical pynq2
   cold-boot UART capture:

   ```text
   U-Boot SPL 2026.01-pynq-z1-spl-lab (May 18 2026 - 08:20:36 +0000)
   Silicon version:	3
   Trying to boot from MMC1
   
   U-Boot 2026.01-pynq-z1-spl-lab (May 18 2026 - 08:20:36 +0000)
   CPU:   Zynq 7z020
   Silicon: v3.1
   Model: Digilent PYNQ-Z1 (U-Boot lab)
   DRAM:  ECC disabled 512 MiB
   ...
   [    0.000000] Linux version 7.3.7 (oe-user@oe-host) (arm-poky-linux-gnueabi-gcc (GCC) 13.5.0 ...)
   [    0.000000] OF: fdt: Machine model: Digilent PYNQ-Z1
   ```

4. **DDR3 memory stress test.** Atop cold SPL DDR3 initialization on pynq2,
   `memtester 128M 1` locked 128 MiB of physical RAM for 14 min 08 s and passed
   all 16 of 16 address and bit-flip patterns at room temperature (cold-booting
   the newly rebuilt binary from the open Python generator is queued in the
   post-power-on checklist of section 8.2).

---

## 4. Linux 7.3.7 kernel, Device Tree, PS peripherals, networking, and system time

### 4.1. Kernel configuration, source Device Trees, and PS controllers

`linux-pynq-mainline_7.3.7.bb` builds the upstream kernel archive using
`multi_v7_defconfig` and `pynq-fpga.cfg`, enabling Zynq PCAP FPGA management
(`CONFIG_FPGA_MGR_ZYNQ_FPGA=y`, `CONFIG_OF_FPGA_REGION=y`), dynamic DT overlays
(`CONFIG_OF_OVERLAY=y`), strict physical memory protection
(`CONFIG_STRICT_DEVMEM=y`, `CONFIG_IO_STRICT_DEVMEM=y`), the Cadence hardware
watchdog (`CONFIG_CADENCE_WATCHDOG=y`), and USB 2.0 Host class drivers (HID,
mass storage, CDC-ACM, and FTDI, CP210x, CH341, and PL2303 USB-serial adapters).

Three clean source Device Trees are maintained in `pynq-z1-linux-dtb_1.0.bb`
atop `zynq-7000.dtsi`:
- `zynq-pynq-z1-ps-draft.dts` for the single-slot laboratory profile
  (`root=/dev/mmcblk0p2 rw rootwait`), enabling on-chip **XADC** temperature and
  voltage monitoring (`/sys/bus/iio/devices/iio:device0`), **`/dev/watchdog0`**,
  **USB 2.0 High-Speed Host** (`usb1` EHCI over the external ULPI USB3320 PHY:
  because Linux 7.3.7's `ci_hdrc` probes ULPI before `usb-nop-xceiv` deasserts
  reset, MIO 46 is held high via `usb-ulpi-rst-hog` after SPL's 1 ms reset pulse
  so the 60 MHz ULPI clock stays active), the 118-line **GPIO** controller (54
  MIO + 64 EMIO lines with named PMOD JA/JB and ChipKIT/Arduino pin labels), and
  hard PS buses routed via EMIO (`/dev/ttyPS1`, `/dev/i2c-0`, `/dev/i2c-1`,
  `/dev/spidev0.0`);
- `zynq-pynq-z1-ps-slota.dts` and `zynq-pynq-z1-ps-slotb.dts` inheriting the
  full peripheral tree for the dual-slot A/B profile (`/dev/mmcblk0p2` and
  `/dev/mmcblk0p3` with `rootdelay=2 panic=5` so an unmountable slot triggers a
  5-second panic reset instead of hanging indefinitely on `rootwait`).

### 4.2. MDIO scan latency, `/boot/uEnv.txt` format, and MAC provisioning

Hardware testing surfaced two practical networking and boot-configuration rules:

1. **Explicit PHY addressing eliminates a 38-second probe delay.** Without a
   child `ethernet-phy@0` node under the Ethernet controller, the MACB driver
   scanned the MDIO bus and registered at 39.54 s into boot. Declaring PHY
   address 0 explicitly cut driver registration to 1.51 s (three repeat cold
   boots measured 1.52–1.54 s for driver probe and 10.67–11.16 s for Gigabit
   link readiness):

```mermaid
gantt
    title Gigabit Ethernet Readiness from Linux Kernel Start (mm:ss)
    dateFormat mm:ss
    axisFormat %M:%S
    section Without PHY node in DTB
    MACB MDIO bus scan (39.54 s)         :crit, m1, 00:00, 39.54s
    1 Gbps link autonegotiation (46.91 s):crit, l1, after m1, 7.37s
    section Explicit ethernet-phy@0
    MACB probe at address 0 (1.51 s)     :done, m2, 00:00, 1.51s
    1 Gbps link autonegotiation (10.91 s):done, l2, after m2, 9.40s
```

   | Device Tree configuration on board | MACB probe timestamp | 1 Gbps link-up |
   |---|---:|---:|
   | MAC node only, no child PHY node | 39.54 s | 46.91 s |
   | Explicit `ethernet-phy@0` child node | 1.51 s | 10.91 s |

2. **`/boot/uEnv.txt` keys in bench vs release profiles.** The shared DTB omits a
   hardcoded MAC address so a single reproducible image serves multiple boards;
   U-Boot imports whitelisted variables from `/boot/uEnv.txt` on the FAT32 boot
   partition:
   - in the **bench image** (`pynq-z1-spl-image`), `board_ethaddr` and
     `pl_enable_axi` are supported: placing `fpga.bit` on `/boot` together with
     `pl_enable_axi=1` causes U-Boot to program the FPGA before OS boot, keep all
     level shifters open, and select `image.ub#conf-axi`; otherwise it isolates
     PL-to-PS inputs and boots PS-only `#conf-1`:

     ```text
     board_ethaddr=b2:08:70:48:39:df
     pl_enable_axi=1
     ```

   - in the **hardened A/B release image** (`pynq-z1-ab-release-image`), the
     compiled boot command imports `board_ethaddr`, `active_slot` (`a` or `b`),
     and optional `try_slot` (`pynq-ab-update` preserves `board_ethaddr` whenever
     it atomically updates `uEnv.txt`). Unsigned `/boot/fpga.bit` is ignored by
     the release bootloader; PL firmware is loaded in Linux from the verified
     rootfs via `sudo modprobe pynq-fpga-ovl`.

   Because PYNQ-Z1 has no pre-programmed factory MAC EEPROM in a custom boot
   flow, the two boards on our lab LAN use distinct locally administered
   addresses (assign unique addresses on your own network):

   | Bench board | Entry in `/boot/uEnv.txt` | DHCP reservation |
   |---|---|---|
   | pynq1 | `board_ethaddr=9e:5c:1a:8a:bf:53` | 192.168.68.81 |
   | pynq2 | `board_ethaddr=b2:08:70:48:39:df` | 192.168.68.69 |

### 4.3. FAT32 dirty-bit behavior and Chrony time synchronization

Byte-level inspection of `/boot` and Linux 7.3.7's `fs/fat/inode.c` showed that
`fat_set_state()` leaves an already-set FAT32 dirty flag unchanged on clean
unmount (volume header offset 65 stays at 1; read-write mounts prior to clock
sync can also update the two-byte FAT last-access date). Repairing the unmounted
partition once with `fsck.fat -a -v` cleared the warning across subsequent
reboots.

Because PYNQ-Z1 lacks a battery-backed RTC, `/etc/timestamp` seeds initial boot
time. BusyBox `ntpd` adjusts frequency via `adjtimex()` without updating
maximum error bounds, leaving Linux 7.3.7 permanently in an unsynchronized clock
state. Switching to **Chrony 4.5** cleared the kernel unsynchronized flag and
maintained normal leap status within roughly 1.4 ms of public NTP servers.

---

## 5. Programmable logic with OpenXC7: domain isolation, AXI3 peripheral, and IRQ_F2P interrupts

### 5.1. Standalone PL test and why PS7-less bitstreams halt Linux

An initial pure-PL project (`fpga/pynq-z1-led`) divided the external 125 MHz
Ethernet PHY clock (pin H16) to blink LED0 at roughly 1 Hz; `nextpnr-xilinx`
reported a routed maximum frequency of 411.52 MHz, and volatile JTAG loading
succeeded cleanly.

Loading that PS7-less bitstream under custom U-Boot SPL with open PS–PL level
shifters immediately halted Linux. Halting Cortex-A9 over OpenOCD caught the
program counter inside fast-interrupt handling (`__fiq_svc` and
`handle_fiq_as_nmi`). Per AMD UG585 Ch. 7, the upper four bits of `IRQF2P[19:16]`
are inverted inside the PS and drive `nFIQ` and `nIRQ` of both Cortex-A9 cores
directly, whereas the lower sixteen bits feed active-high GIC SPIs. Omitting the
hard PS7 macro leaves undriven boundary nets high, asserting active-low FIQ
continuously after inversion. Two integration rules follow:
- for pure-PL designs without AXI, the bench boot script enables only PS-to-PL
  level shifters (`0xA`) and keeps fabric resets asserted;
- for AXI and interrupt integration, `main.v` instantiates the hard PS7 macro
  with all 325 inputs explicitly bound.

### 5.2. AXI3 controller on M_AXI_GP0, contact debouncing, and interrupts

`axi_led_ctrl.v` runs on FCLK0 (100 MHz through a global clock buffer),
synchronizes reset release, and implements an **AXI3** 32-bit slave across a
4 KiB window (`0x40000000..0x40000FFF`):

- **Full AXI3 burst and byte-strobe support.** Zynq's M_AXI_GP0 interconnect
  emits multi-beat FIXED, INCR, and WRAP bursts (during block loads/stores) as
  well as narrow byte or halfword write strobes; mishandling `RLAST` or
  out-of-window decode responses stalls the CPU interconnect. The controller
  supports decoupled write address/data channels, byte strobes, all three AXI3
  burst modes, and returns decode error outside the 4 KiB window.
- **Contact debouncing and interrupt generation.** Both slide switches and all
  four pushbuttons pass through two-stage synchronizers and per-channel
  100,000-cycle (1.0 ms at 100 MHz) stability counters with glitch-free reset
  initialization.

| Offset | Register | Access | Bitfields |
|---:|---|---|---|
| `0x00` | `ID_REG` | Read-only | Peripheral identifier `0x50594E31` (ASCII PYN1) |
| `0x04` | `CTRL_REG` | Read / write | Bits 3..0 manual LED3..0 state; bits 7..4 override mask (resets to `0xF0` with all LEDs off) |
| `0x08` | `STATUS_REG` | Read-only | Bits 3..0 active LEDs, 5..4 debounced switches, 9..6 debounced buttons |
| `0x0C` | `COUNT_REG` | Read-only | Free-running 32-bit 100 MHz cycle counter |
| `0x10` | `SCRATCH_REG` | Read / write | 32-bit test register supporting narrow byte-strobe writes |
| `0x14` | `IRQ_EN_REG` | Read / write | Interrupt enable mask (bits 1..0 switches, 5..2 buttons, bit 6 self-test) |
| `0x18` | `IRQ_STAT_REG` | Write-1-to-Clear | Latched pending events; writing 1 clears bits while preserving new edges |
| `0x1C` | `IRQ_TRIG_REG` | Write-only | Writing 1 injects a pending event for automated end-to-end IRQ self-testing |
| `0x20` | `RGB4_PWM_REG` | Read / write | Three 8-bit 24.41 kHz PWM channels for tri-color LD4 (bits 23..16 red, 15..8 green, 7..0 blue) |
| `0x24` | `RGB5_PWM_REG` | Read / write | Three 8-bit 24.41 kHz PWM channels for tri-color LD5 (bits 23..16 red, 15..8 green, 7..0 blue) |
| `0x28` | `AUDIO_CTRL_REG` | Read / write | Bit 0 `AUD_SD` amp enable, bit 1 `M_CLK` 2.50 MHz PDM mic enable, bits 31..16 `AUD_PWM` tone divider |
| `0x2C` | `PDM_MIC_REG` | Read-only | Bits 31..16 16-bit frame counter, bits 15..0 PDM 1-density across 4096 clocks (1.64 ms) |

Alongside the AXI3 peripheral, top-level `main.v` routes PYNQ-Z1 expansion
headers through 7-series bidirectional IOBUF primitives (`T = ~EMIO*TN`)
directly to hard PS7 controllers:
- **PMOD JA (8 pins) and PMOD JB (8 pins)** → EMIO GPIO 0..15 (`/dev/gpiochip0`
  offsets 54..69 with interrupt support in `gpio-zynq`);
- **ChipKIT / Arduino Shield header:** D0/D1 → UART1 (`/dev/ttyPS1`),
  SCL/SDA → I2C0 (`/dev/i2c-0`), SPI header → SPI0 (`/dev/spidev0.0`, with
  slave-select input tied high to prevent master mode-fault errors), digital
  pins D2..D13, A0..A5, and IO26..IO42 → EMIO GPIO 16..50 (offsets 70..104), and
  the onboard crypto-auth data pin → EMIO GPIO 51 (offset 105);
- **HDMI TX DDC channel** → I2C1 (`/dev/i2c-1`).

The registered interrupt output drives `IRQF2P[0]` (with the remaining nineteen
lines tied low), mapping to **GIC ID 61** (shared peripheral interrupt SPI 29,
active high) per AMD UG585 Table 7-4.

### 5.3. Self-contained RTL simulation and OpenXC7 synthesis in BitBake

`pynq-z1-axi-led-fpga_1.0.bb` runs simulation and full bitstream synthesis
without an external Apio installation and works completely offline once the
download cache is populated:
1. Unpacks three SHA-256-pinned Linux x86-64 archives: OpenXC7 synthesis tools,
   the XC7Z020-CLG400 device database, and OSS CAD Suite simulation binaries.
2. Runs `axi_led_ctrl_tb.v` in Icarus Verilog, verifying skewed write channels,
   burst reads, RGB PWM channels, audio tone divider and PDM microphone
   decimator, contact-bounce rejection, switch and button interrupts,
   Write-1-to-Clear operations, and software interrupt injection.
3. Synthesizes with relative RTL filenames and strips host `"src"` path
   attributes from `hardware.json` (zero build-path leakage), then runs seeded
   place-and-route (`nextpnr-xilinx --seed 1` → fasm2frames → xc7frames2bit)
   across 82 package pins achieving **107.00 MHz** against the 100.00 MHz
   target.
4. `bit2zynqbin.py` extracts the timestamp-free configuration frame payload
   (4,045,564 bytes), byte-swaps 32-bit words for Zynq PCAP DMA (sync word
   `66 55 99 aa`), verifies both SHA-256 digests, and writes deterministic
   `/lib/firmware/pynq-z1-axi-led.bin`.

---

## 6. Linux kernel integration: Device Tree Overlays and platform driver

### 6.1. Retiring `/dev/mem` and runtime vs boot-time DT Overlays

With strict `/dev/mem` protection active, PL nodes stay out of the base PS-only
DTB and are applied through two overlays targeting `&fpga_full`:
- **`zynq-pynq-z1-axi-led.dtso`** — declares `pynq-z1-axi-led.bin`, clock FCLK0,
  and interrupt `<0 29 4>` for runtime Linux programming via
  `modprobe pynq-fpga-ovl` (~266 ms over PCAP DMA);
- **`zynq-pynq-z1-axi-led-ext.dtso`** — sets `external-fpga-config` for bench
  FIT `image.ub#conf-axi` when U-Boot preloads a PS7 bitstream (in the hardened
  release bootloader, only slot configurations boot, so PL is always programmed
  dynamically in Linux from the verified rootfs).

### 6.2. Platform driver `pynq-axi-led.ko` and two-stage interrupt handling

`pynq-axi-led.ko` binds automatically via `eudev` when the overlay populates the
compatible device node:
1. Enables FCLK0 through the Common Clock Framework, claims `40000000-40000fff`
   in `/proc/iomem`, and verifies the PYN1 hardware signature.
2. Registers ten standard Linux LED devices — four green LEDs
   `pynq-z1:green:ld0..3` (defaulting to off) and six 8-bit PWM channels
   `pynq-z1:{red,green,blue}:ld4..5` (`max_brightness = 255`) — alongside
   control, counter, interrupt, audio (`audio_enable`, `audio_freq_hz`), and
   digital PDM microphone (`mic_enable`, `mic_pdm_density`) sysfs attributes.
3. Requests a threaded `IRQF_ONESHOT` handler via `devm_request_threaded_irq()`:

```mermaid
sequenceDiagram
    autonumber
    participant PIN as BTN or SW Contact
    participant RTL as PL axi_led_ctrl
    participant GIC as GIC Controller SPI 29
    participant HISR as Hard IRQ Handler
    participant TISR as Threaded IRQ kthread
    participant APP as Userspace poll POLLPRI

    PIN->>RTL: Mechanical transition with contact bounce
    Note over RTL: Two-stage synchronizer and 100,000-cycle<br/>debounce counter (1.0 ms at 100 MHz)
    RTL->>GIC: Latch event in IRQ_STAT and assert high IRQF2P[0]
    GIC->>HISR: Mask SPI 29 (IRQF_ONESHOT) and invoke hardirq
    HISR->>RTL: Read IRQ_STAT masked by IRQ_EN
    HISR->>RTL: Write W1C clear mask to IRQ_STAT over M_AXI_GP0
    HISR->>RTL: Immediate readl(IRQ_STAT) to flush posted AXI write
    RTL-->>GIC: Deassert IRQF2P[0] before GIC End-of-Interrupt
    HISR-->>TISR: Return IRQ_WAKE_THREAD
    TISR->>APP: Call sysfs_notify in process context and wake poll
    TISR-->>GIC: Complete handler and unmask SPI 29
```

Splitting the handler solves two Zynq-7000 hardware/kernel constraints at once:
- `sysfs_notify()` acquires a sleeping `kernfs` lock and therefore cannot run in
  atomic hardirq context;
- `M_AXI_GP0` posts CPU writes in interconnect buffers: without an immediate
  `readl()` readback before returning from hardirq, the level-sensitive
  `IRQF2P[0]` line could remain high across GIC End-of-Interrupt and retrigger
  spuriously.

On module unload, managed resources release in reverse order: hardware interrupt
enable is cleared first, followed by IRQ free, LED unregistration, MMIO unmap,
and clock disable. On both physical bench boards (pynq1 and pynq2), runtime
`modprobe pynq-fpga-ovl` verified PCAP DMA programming (measured 99.93 MHz,
10 Linux LED devices defaulting to off, audio tone divider, live 2.50 MHz PDM
microphone frame capture, XADC die telemetry, USB 2.0 EHCI Host, hardware
watchdog, bidirectional EMIO JA0 IOBUF drive/readback, SPI0 transfers, and
I2C0/I2C1 bus probes). Self-test log from board pynq2:

```text
fpga_manager state : operating
/proc/iomem claim  : 40000000-40000fff : 40000000.axi-led-ctrl
sysfs device_id    : 0x50594e31 (PYN1)
CCF fclk_hz / meas : 100000000 Hz / +20034537 cycles in 0.2005 s -> 99.93 MHz
sysfs scratch      : 0xDEADBEEF then 0x12345678
Linux LEDs / inputs: mask=0xA->0xA, mask=0x5->0x5, hw_mode=0xF->0x0, sw=0x3, btns=0x0
RGB PWM LEDs       : ld4_r=128/255, ld5_b=200/255 (restored to 0)
Audio PWM / PDM Mic: tone=440 Hz (muted), mic_pdm=1736/4096 (seq=5)
Zynq XADC telemetry: die_temp=44.8 C, VCCODDR=1.497 V
PS/EMIO buses      : gpiochip0=118 lines (line54='JA0'), usb1=ok, wdt=ok, i2c0=ok, i2c1=ok, spi0=ok, ttyPS1=ok
PL->PS IRQ_F2P     : irq_count 0 -> 1, last_events=0x40, poll=POLLPRI
PASS: Kernel driver + DT overlay + IRQ_F2P verified via sysfs/LED class (no /dev/mem)!
```

### 6.3. Real-time `PREEMPT_RT` and DIY FPGA SDR profile (`pynq-z1-sdr.dtbo` and `pynq-sdr-ring.ko`)

For wideband software-defined radio experimentation without Vivado and without
Python or GNU Radio on the target rootfs, a second runtime overlay loads via
`modprobe pynq-fpga-ovl dtbo=pynq-z1-sdr.dtbo`:

1. **Real-time preemption and isolated 32 MiB DDR3 DMA carveout.** The kernel
   enables `CONFIG_PREEMPT_RT=y` and high-resolution timers (`cyclictest -S -m
   -p 80 -i 1000 -l 10000` measures 40–43 µs average and 69–86 µs max latency
   across both Cortex-A9 cores). A 32 MiB `no-map` `reserved-memory` region at
   `0x1c000000..0x1dffffff` (`sdr_dma_ring`) paired with `fdt_high=0x0f000000`
   in U-Boot isolates the ring buffer cleanly from Linux `System RAM` and CMA.
2. **Resolving the Arduino A0..A5 pad collision and Bank 35 analog pass-gates
   in OpenXC7.** PYNQ-Z1 wires header pins A0..A5 both to Bank 13 digital pins
   (`Y11, Y12, W11, V11, T5, U10`) and, via a 2.32 kΩ / 1.00 kΩ divider, to
   Bank 35 differential pairs (`VAUX1`, `VAUX9`, `VAUX6`, `VAUX15`, `VAUX5`,
   `VAUX13`). Because OpenXC7's `xc7z020clg400` chipdb omits the `XADC` BEL and
   `prjxray-db/zynq7` lacks FASM definitions for the `RIOB33` analog CMOS
   transmission gates, `pynq-z1-sdr-fpga_1.0.bb` removes all digital buffers on
   `ck_a[0..5]` (and frees `PMOD JA/JB` for a 12-bit 65 MSPS AD9226 bus) while
   `enable_xadc_vaux_frames.py` deterministically enables the Bank 35 analog
   pass-gate words in frames `0x000024a6` and `0x000024a7`. In addition,
   `pynq_fpga_ovl.ko` triggers `device_reprobe()` on `f8007100.adc` after every
   PCAP load so `xilinx-xadc` restores the `VAUX` sequencer cleared by `PROG_B`
   (applying 3.30 V verified live ADC counts of 4053 / 4017 ≈ 3.28 V and remote
   streaming via `iio_info -n <board-ip>`).
3. **64-bit `S_AXI_HP0` burst engine, exact 65.000 MHz `FCLK1`, and hardware
   PHC (`/dev/ptp0`).** `pynq-sdr-ring.ko` reparents `fclk1_mux` to `ARMPLL`
   (1300 MHz / 20 = exact **65.000 MHz**), deasserts `AFI0` resets in
   `SLCR.FPGA_RST_CTRL` (`0xF8000240`), configures 64-bit bus width in `AFI0`
   (`0xF8008000`), exposes `/dev/pynq-sdr-ring` with write-combining 32 MiB
   `mmap` (hardware-clamped in RTL to `0x1c000000..0x1dffffff`) and
   `poll(POLLIN)` on `IRQ_F2P[1]` (GIC SPI 30), and registers `/dev/ptp0` backed
   by a 64-bit Q5.27 fractional nanosecond accumulator in PL. `pynq_fpga_ovl.ko`
   synchronously loads the matching child driver via `request_module()`, while
   `/etc/init.d/iiod` honors `IIOD_OPTS` in `/etc/default/iiod` for TCP 30431
   interface binding (`pynq-sdr-check` confirmed bit-exact 64-bit I/Q wrap
   transfers and 0-LSB `+100 ppm` PHC `adjfine` accuracy on both boards).

---

## 7. Verified Boot, atomic A/B updates, and bit-for-bit reproducibility

### 7.1. RSA-2048 FIT Verified Boot and closing U-Boot bypass vectors

`pynq-u-boot-spl-release` pairs FIT signature enforcement with command-surface
lockdown:
- negative boot delay (`CONFIG_BOOTDELAY=-2`) without Ctrl+C handling blocks
  interactive UART shell escape;
- disabling generic distro boot scripts, external `boot.scr`, legacy image
  formats, and raw `bootz` prevents booting unsigned scripts or raw kernels;
- the RSA-2048 public key is embedded into the control DTB of `u-boot.img` with
  `required = "conf"`, and `pynq-z1-fit-signed` signs every configuration inside
  `image.ub`.

Verify the embedded public key and FIT signature on the host with:

```bash
DEPLOY="tmp/deploy/images/pynq-z1"
dumpimage -T flat_dt -p 1 -o /tmp/uboot-ctl.dtb "$DEPLOY/pynq-z1-spl-release/u-boot.img" &&
fdtget /tmp/uboot-ctl.dtb /signature/key-pynq-fit required &&
fdtget -t bx "$DEPLOY/pynq-z1-fit-signed/image.ub" /configurations/conf-1/signature-0 value | head -c 48 && echo
rm -f /tmp/uboot-ctl.dtb
```

Corrupting any kernel or FDT byte inside `image.ub` in QEMU aborts boot
immediately with `Bad Data Hash`.

### 7.2. Field A/B updates and SLCR reset-status persistence

`wic/pynq-z1-ab-sd.wks` creates four primary MBR partitions with deterministic
filesystem UUIDs:

```mermaid
erDiagram
    WIC_AB_IMAGE ||--|| P1_BOOT_FAT32 : "mmcblk0p1 128MiB"
    WIC_AB_IMAGE ||--|| P2_ROOTFS_A : "mmcblk0p2 active"
    WIC_AB_IMAGE ||--|| P3_ROOTFS_B : "mmcblk0p3 standby"
    WIC_AB_IMAGE ||--|| P4_DATA_EXT4 : "mmcblk0p4 32MiB"

    P1_BOOT_FAT32 ||--|{ SIGNED_FIT : "image_a.ub / image_b.ub"
    P2_ROOTFS_A ||--|| PL_AND_TOOLS : "slot A payload"
    P3_ROOTFS_B ||--|| PL_AND_TOOLS : "slot B payload"

    P1_BOOT_FAT32 {
        bin BOOT_BIN "SPL + PS7/DDR3 tables"
        fit u_boot_img "U-Boot + RSA-2048 public key"
        env uEnv_txt "board_ethaddr, active_slot, try_slot"
    }
    SIGNED_FIT {
        img zImage "Linux 7.3.7 kernel"
        dtb slot_dtb "slota.dtb or slotb.dtb (panic=5)"
        sig rsa2048 "Configuration signature"
    }
    PL_AND_TOOLS {
        bin axi_led_bin "OpenXC7 PL firmware"
        ko kernel_mods "pynq-axi-led.ko + pynq-fpga-ovl.ko"
        elf ab_updater "/usr/sbin/pynq-ab-update"
    }
```

Automatic fallback requires a one-shot trial flag that **survives warm and panic
resets** without writing SD media from U-Boot, yet clears on cold power-off.
Hardware testing on pynq2 revealed an important detail in Linux's
`zynq_slcr_system_restart()` (`arch/arm/mach-zynq/slcr.c`): before asserting
`PSS_RST_CTRL`, the kernel masks `SLCR.REBOOT_STATUS` (`0xF8000258`) with
`0xF0FFFFFF`, clearing bits `[27:24]` while **preserving upper nibble
`[31:28]`**. The release boot command therefore records its one-shot marker
`0xa0000000` in that upper nibble:

```mermaid
stateDiagram-v2
    [*] --> SlotA
    state "Active Slot A (active_slot=a, try_slot=none)" as SlotA
    state "Update Staged (try_slot=b, SLCR[31:28]=0x0)" as StagedB
    state "Trial Boot of Slot B (try_slot=b, SLCR[31:28]=0xa)" as TrialB
    state "Active Slot B (active_slot=b, try_slot=none)" as SlotB
    state "Automatic Fallback to Slot A" as FallbackA

    SlotA --> StagedB : pynq-ab-update install + reboot
    StagedB --> TrialB : U-Boot writes 0xa0000000 to SLCR and boots conf-b
    TrialB --> SlotB : Healthy SSH login + pynq-ab-update commit
    TrialB --> FallbackA : Root mount failure or kernel panic (panic=5 keeps 0xa)
    FallbackA --> SlotA : U-Boot clears 0xa, boots Slot A + rollback cleans uEnv.txt

    note right of TrialB
      Cold power-off (POR_B) resets
      SLCR to 0x0 so power loss does
      not trigger a false rollback
    end note
```

`/usr/sbin/pynq-ab-update` drives the userspace lifecycle, validating active
slot state, ext4 and FDT magic headers, and FIT signature nodes, flushing block
caches before full read-back verification, and preserving `board_ethaddr` when
atomically replacing `uEnv.txt`:

```sh
# 1. Inspect slot state on the board (expect booted_slot=a active_slot=a try_slot=none):
sudo /usr/sbin/pynq-ab-update status

# 2. Copy update artifacts from host and install into inactive slot b:
# (on host): scp rootfs.ext4 image.ub pynq@192.168.68.69:/tmp/
sudo /usr/sbin/pynq-ab-update install /tmp/rootfs.ext4 /tmp/image.ub
sudo reboot

# 3. After verifying the new boot in slot b, commit it:
sudo /usr/sbin/pynq-ab-update status
sudo /usr/sbin/pynq-ab-update commit

# 4. Rollback: after an automatic fallback, clears the failed try_slot;
# in steady state, switches active_slot to the standby partition for next reboot:
sudo /usr/sbin/pynq-ab-update rollback
```

On physical board pynq2, a continuous two-cycle test confirmed that 93 live UART
Ctrl+C bursts were ignored, unbootable Slot B panicked after 2 seconds and reset
after 5 seconds, `0xa0000000` survived `PSS_RST_CTRL`, U-Boot fell back to
Slot A, and `pynq-ab-update rollback` cleared `try_slot=b`. Full `install →
reboot → commit` switching was additionally verified in QEMU. Excerpt from the
continuous two-cycle hardware UART log on pynq2:

```text
## Loading kernel (any) from FIT Image at 10000000 ...
   Using 'conf-b' configuration
   Verifying Hash Integrity ... sha256,rsa2048:pynq-fit+ OK
...
[    4.966964] VFS: Cannot open root device "/dev/mmcblk0p3" or unknown-block(179,3): error -6
[    5.124126] Kernel panic - not syncing: VFS: Unable to mount root fs on unknown-block(179,3)
[    5.168187] Rebooting in 5 seconds..

U-Boot SPL 2026.01-pynq-z1-spl-release (May 18 2026 - 08:20:36 +0000)
Silicon version:	3
Trying to boot from MMC1
...
Previous trial b rebooted before commit - falling back to a
## Loading kernel (any) from FIT Image at 10000000 ...
   Using 'conf-1' configuration
   Verifying Hash Integrity ... sha256,rsa2048:pynq-fit+ OK
```

### 7.3. OS hardening and cold no-sstate bit-for-bit reproducibility

Release images strip debug tweaks, lock all account passwords, enforce mode 0700
on the operator home directory, run Dropbear SSH in key-only mode, exclude raw
`/dev/mem` utilities, apply `sysctl` hardening, and restrict
`/etc/sudoers.d/pynq-operator` to five administrative commands: slot updates,
FPGA overlay load/unload, and system reboot.

Five determinism fixes ensure bit-for-bit identical `.wic` images across
independent cold builds without shared `sstate-cache`:
- fixed ext4 `--fsuuid` identifiers across all `.wks` partition entries;
- `mkdosfs --invariant` on `/boot` to eliminate wall-clock timestamps in the
  FAT32 volume label entry;
- removing unused `u-boot-xlnx-scr` from machine dependencies so no
  build-timestamped scripts enter `/boot`;
- pinning single-threaded `KGZIP="pigz -p 1"` from Yocto's native pigz instead
  of host gzip when compressing `zImage`;
- pinning `SOURCE_DATE_EPOCH` on local-file recipes and sharing
  `PYNQ_FIT_KEY_DIR`.

A complete cold offline build from scratch (5,297 BitBake tasks, empty
`SSTATE_DIR`, network disabled, separate build path) matched the primary build
with **zero byte differences** across all 15 deployed binaries and all three
`.wic` images (verification on a second physical host remains a follow-up step).

---

## 8. Artifact matrix and post-power-on board checklist

### 8.1. Current build checksums (distro pynq-z1-mainline 1.0)

The table separates verification of the current binary from silicon validation
across physical bench boards pynq1 and pynq2:

| Artifact in deploy directory | Current SHA-256 | Current binary verified on | Silicon validation on pynq1 / pynq2 |
|---|---|---|---|
| `pynq-z1-spl-lab/boot.bin` | `41d4d205820668140a7cba7105dd4bbb6713d2fb1182c6c07c9dc8fe40750ce6` | Cold MicroSD boot on pynq1 and pynq2; 684 of 684 ref match; QEMU | FCLK0..3 (100 / 142.86 / 200 / 166.67 MHz) + 128 MiB memtester |
| `pynq-z1-spl-lab/u-boot.img` | `fee045832be3f08983522b5c9d60d3fc73a4f8d69401f233853cb4fa5cb7ebca` | Byte-identical binary: pynq1, pynq2, and QEMU | Cold MicroSD boot and per-board `/boot/uEnv.txt` MAC import |
| `pynq-z1-boot-script/boot.scr` | `93e4d29bb3fe9804ad5bfcaef313f9c80ad0783a3b909f81a008cf52f59683dc` | Booted from MicroSD on pynq1 and pynq2 (`fdt_high=0x0f000000`) | Clean 32 MiB `0x1c000000..0x1dffffff` carveout in `/proc/iomem` |
| `pynq-z1-spl-release/boot.bin` | `400247b3f8b9c17248a94ffee1d4bafc6e385ebab6524873045320f7a1220125` | 684 of 684 ref match; QEMU Verified Boot | Revision `f0184bce...` (two-cycle fallback and 93 UART Ctrl+C bursts) |
| `pynq-z1-spl-release/u-boot.img` | `9838721ea9eb2d975d1e14475b79cb8ffa305497363aadda399d8b4332eb4800` | Built with `fdt_high=0x0f000000` and embedded RSA-2048 public key | Automatic panic fallback proven on pynq2 (`41c9ac3d...`) |
| `/lib/firmware/pynq-z1-axi-led.bin` | `2c0bf2017e9a30b2759c961863caf1a9ffc3c1062459ddbf8fd01bf5befa4457` | pynq1 and pynq2 silicon (82 pins, 107.00 MHz, zero host paths in JSON) | PCAP DMA, 10 LED/RGB PWM channels, 2.50 MHz PDM mic, EMIO IOBUF/SPI0/I2C0..1, IRQ_F2P[0] |
| `/lib/firmware/pynq-z1-sdr.bin` | `bfa993bd6f5f2603e76af2cc65845e651aabaa5534aa395e62c6e09089317bc1` | pynq1 and pynq2 silicon (78.41 MHz vs 75 MHz target, Bank 35 VAUX gates) | 65 MHz FCLK1, 64-bit S_AXI_HP0 32 MiB ring DMA, `/dev/ptp0`, VAUX1/9, IRQ_F2P[1] |
| `devicetree/zynq-pynq-z1-axi-led.dtbo` | `ce03252c8f74d797166bd686d3689484b9b7710cbf47947531060596b93990bf` | Live overlay load on pynq1 and pynq2; build-time overlay check | Runtime `pynq-fpga-ovl` load and GIC ID 61 delivery on both boards |
| `devicetree/zynq-pynq-z1-axi-led-ext.dtbo` | `bdeb820067c9b2648134dea85b02f7ae41ef27251f1ca3436fd81e8a89269642` | Build-time overlay application check | Revision `fd36a3ff...` verified via conf-axi boot on pynq2 |
| `devicetree/zynq-pynq-z1-sdr.dtbo` | `551df5338bac170e7b998832d967fc484dfbb1857e3c29caf5cc6ec924861f1d` | Live `dtbo=pynq-z1-sdr.dtbo` load on pynq1 and pynq2 | Binds `pynq-sdr-ring.ko`, `/dev/pynq-sdr-ring`, `/dev/ptp0`, GIC ID 62 |
| `zImage` (Linux 7.3.7 PREEMPT_RT) | `35344f04c7fe724f5072f302f833c9a81a1e09a3b0d57b09b1747c7dc169f914` | Booted live on pynq1 and pynq2 inside FIT `89970c88...` | `cyclictest` (65–120 µs max), IIO VAUX + `iiod`, PTP/PPS, USB 2.0 EHCI, Watchdog |
| `pynq-z1-fit-lab/image.ub` | `89970c88bb88ef7a6bf7a4fd2d1b61deb326c4b50e56a767139d615d269fc434` | Booted from MicroSD on pynq1 and pynq2 | Passed both `pynq-axi-sysfs-check` and `pynq-sdr-check` on both boards |
| `pynq-z1-fit-signed/image.ub` | `c527cfbe64060254453a60388f7b358076ff6260f6dcb5ab5e1ff4e7defd9d3d` | Build-time RSA-2048 signing check with slota/slotb trees | Signing mechanism verified on pynq2 with revision `1e9153f9...` (current binary not yet reflashed) |
| `pynq-z1-spl-image-pynq-z1.rootfs.wic` | `6fdc2baed9d857fabbda089f66858469be031b8ccdee10761f986f0a331ba1fd` | Python-free bench WIC fully synced onto live pynq1 and pynq2 | Entire `/boot` and rootfs running live on pynq1 and pynq2 |
| `pynq-z1-release-image-pynq-z1.rootfs.wic` | `2698a9cdb08f55008512f211be9601dc9d957beb54d754f8bb5d0fb56e347e5b` | Single-slot Python-free hardened WIC with signed FIT `c527cfbe...` | — |
| `pynq-z1-ab-release-image-pynq-z1.rootfs.wic` | `90f005668af12a0192548dfaee7a06a7867e6d5352244765764916bc54322497` | Dual-slot Python-free hardened WIC with signed FIT `c527cfbe...` | Two-cycle panic fallback proven on pynq2 on prior revision `1dbc2f46...` |

### 8.2. Checklist once the board is powered back on

1. Set `PYNQ_RELEASE_SSH_PUBKEY_FILE` in `conf/local.conf`, run
   `bitbake pynq-z1-ab-release-image`, flash the `.wic` to a dedicated test
   MicroSD card with byte-level `cmp` verification, and create `uEnv.txt` on
   partition 1 as shown in section 2.3.
2. Cold-boot the board on the new `BOOT.BIN` produced by
   `gen_ps7_init_pynq_z1.py`, log in over SSH as operator, and verify fabric
   clock rates in `/sys/kernel/debug/clk/clk_summary`.
3. Run `sudo modprobe pynq-fpga-ovl && pynq-axi-sysfs-check` to confirm both the
   automated software interrupt self-test (`POLLPRI` and `/proc/interrupts`) and
   live physical edge interrupts from pushbuttons BTN0..3 and switches SW0..1.

---

## Distribution layer source tree

All custom and modified source code is published in
[nick-fedchik/Yocto-Linux-PYNQ-Z1](https://github.com/nick-fedchik/Yocto-Linux-PYNQ-Z1)
under the licenses of the respective subsystems: modified Linux 7.3.7 kernel
sources, loadable kernel modules (`pynq-axi-led`, `pynq-fpga-ovl`,
`pynq-sdr-ring`), and Device Trees/Overlays are also mirrored under top-level
`linux-kernel/` under **GPL-2.0-only** (UAPI ioctl header under **GPL-2.0-only
WITH Linux-syscall-note**), `gen_ps7_init_pynq_z1.py` for U-Boot SPL under
**GPL-2.0-or-later**, Verilog RTL, BitBake recipes, and userspace C utilities
under **MIT**, and documentation/articles under **Apache-2.0** (single-file
offline extraction of all 84 files in `meta-pynq-z1-mainline/` is preserved in
Appendix A of `docs/PYNQ-Z1-Yocto-Linux-Mainline-Guideline-EN.md`).
