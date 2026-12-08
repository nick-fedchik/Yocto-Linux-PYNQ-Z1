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

## Appendix A. Create the distribution layer

The self-contained script below materializes all 84 files of
`meta-pynq-z1-mainline` under `$HOME/yocto/meta-pynq-z1-mainline`:

````bash
(
  set -eu
  mkdir -p "$HOME/yocto"
  LAYER="$HOME/yocto/meta-pynq-z1-mainline"
  mkdir "$LAYER"
  mkdir -p "$LAYER/conf"
  mkdir -p "$LAYER/conf/distro"
  mkdir -p "$LAYER/conf/machine"
  mkdir -p "$LAYER/conf/templates"
  mkdir -p "$LAYER/conf/templates/default"
  mkdir -p "$LAYER/recipes-bsp"
  mkdir -p "$LAYER/recipes-bsp/boot-script"
  mkdir -p "$LAYER/recipes-bsp/boot-script/files"
  mkdir -p "$LAYER/recipes-bsp/devicetree"
  mkdir -p "$LAYER/recipes-bsp/devicetree/files"
  mkdir -p "$LAYER/recipes-bsp/fpga"
  mkdir -p "$LAYER/recipes-bsp/fpga/files"
  mkdir -p "$LAYER/recipes-bsp/images"
  mkdir -p "$LAYER/recipes-bsp/images/files"
  mkdir -p "$LAYER/recipes-bsp/keys"
  mkdir -p "$LAYER/recipes-bsp/u-boot"
  mkdir -p "$LAYER/recipes-bsp/u-boot/files"
  mkdir -p "$LAYER/recipes-core"
  mkdir -p "$LAYER/recipes-core/busybox"
  mkdir -p "$LAYER/recipes-core/busybox/files"
  mkdir -p "$LAYER/recipes-core/images"
  mkdir -p "$LAYER/recipes-core/pynq-ab-update"
  mkdir -p "$LAYER/recipes-core/pynq-ab-update/files"
  mkdir -p "$LAYER/recipes-core/pynq-axi-check"
  mkdir -p "$LAYER/recipes-core/pynq-axi-check/files"
  mkdir -p "$LAYER/recipes-core/pynq-hardening"
  mkdir -p "$LAYER/recipes-core/pynq-hardening/files"
  mkdir -p "$LAYER/recipes-core/pynq-ntpd"
  mkdir -p "$LAYER/recipes-core/pynq-ntpd/files"
  mkdir -p "$LAYER/recipes-core/util-linux"
  mkdir -p "$LAYER/recipes-core/util-linux/files"
  mkdir -p "$LAYER/recipes-devtools"
  mkdir -p "$LAYER/recipes-devtools/bootgen"
  mkdir -p "$LAYER/recipes-devtools/bootgen/files"
  mkdir -p "$LAYER/recipes-kernel"
  mkdir -p "$LAYER/recipes-kernel/linux"
  mkdir -p "$LAYER/recipes-kernel/linux/files"
  mkdir -p "$LAYER/recipes-kernel/pynq-axi-led"
  mkdir -p "$LAYER/recipes-kernel/pynq-axi-led/files"
  mkdir -p "$LAYER/recipes-kernel/pynq-sdr-ring"
  mkdir -p "$LAYER/recipes-kernel/pynq-sdr-ring/files"
  mkdir -p "$LAYER/recipes-rt"
  mkdir -p "$LAYER/recipes-rt/rt-tests"
  mkdir -p "$LAYER/recipes-support"
  mkdir -p "$LAYER/recipes-support/chrony"
  mkdir -p "$LAYER/recipes-support/chrony/files"
  mkdir -p "$LAYER/recipes-support/libiio"
  mkdir -p "$LAYER/recipes-support/libiio/files"
  mkdir -p "$LAYER/scripts"
  mkdir -p "$LAYER/wic"

  cat <<'PYNQ_EOF' > "$LAYER/README.md"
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
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/conf/distro/pynq-z1-mainline.conf"
require conf/distro/poky.conf

DISTRO = "pynq-z1-mainline"
DISTRO_NAME = "PYNQ-Z1 Mainline OpenXC7 Yocto"
DISTRO_VERSION = "1.0"
DISTRO_CODENAME = "scarthgap"
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/conf/layer.conf"
BBPATH .= ":${LAYERDIR}"
BBFILES += "${LAYERDIR}/recipes-*/*/*.bb"
BBFILES += "${LAYERDIR}/recipes-*/*/*.bbappend"

BBFILE_COLLECTIONS += "pynqz1mainline"
BBFILE_PATTERN_pynqz1mainline = "^${LAYERDIR}/"
BBFILE_PRIORITY_pynqz1mainline = "9"
LAYERDEPENDS_pynqz1mainline = "core yocto xilinx openembedded-layer networking-layer"
LAYERSERIES_COMPAT_pynqz1mainline = "scarthgap"
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/conf/machine/pynq-z1.conf"
#@TYPE: Machine
#@NAME: Digilent PYNQ-Z1
#@DESCRIPTION: Standalone Zynq-7000 XC7Z020 PYNQ-Z1 machine configuration (SPL + Mainline Linux + OpenXC7)

require conf/machine/zynq-generic.conf

MACHINEOVERRIDES =. "pynq-z1:"
XILINX_WITH_ESW = ""
MACHINE_ESSENTIAL_EXTRA_RDEPENDS:remove = "u-boot-xlnx-scr"

PREFERRED_PROVIDER_virtual/kernel ?= "linux-pynq-mainline"
KERNEL_IMAGETYPE ?= "zImage"
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/conf/templates/default/bblayers.conf.sample"
BBLAYERS_CONF_VERSION = "2"

BBPATH = "${TOPDIR}"
BBFILES ?= ""

BBLAYERS ?= " \
  ##OEROOT##/meta \
  ##OEROOT##/meta-poky \
  ##OEROOT##/meta-yocto-bsp \
  ##OEROOT##/../meta-arm/meta-arm-toolchain \
  ##OEROOT##/../meta-arm/meta-arm \
  ##OEROOT##/../meta-xilinx/meta-xilinx-core \
  ##OEROOT##/../meta-openembedded/meta-oe \
  ##OEROOT##/../meta-openembedded/meta-python \
  ##OEROOT##/../meta-openembedded/meta-networking \
  ##OEROOT##/../../meta-pynq-z1-mainline \
"
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/conf/templates/default/conf-notes.txt"
Common targets for Digilent PYNQ-Z1 (DISTRO = "pynq-z1-mainline"):
    pynq-z1-ab-release-image  (Verified Boot RSA-2048 + dual-slot A/B + OpenXC7 PL)
    pynq-z1-release-image     (Verified Boot RSA-2048 single-slot hardened image)
    pynq-z1-spl-image         (Lab image with custom SPL, boot.scr, and debug tools)
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/conf/templates/default/local.conf.sample"
MACHINE ?= "pynq-z1"
DISTRO ?= "pynq-z1-mainline"

CONF_VERSION = "2"

# For bit-for-bit reproducible Verified Boot builds across clean directories,
# supply a fixed RSA-2048 key directory (pynq-fit.key + pynq-fit.crt):
# PYNQ_FIT_KEY_DIR = "/abs/path/to/fit-keys"

# Before flashing release images to an SD card, provide the operator SSH public key:
# PYNQ_RELEASE_SSH_PUBKEY_FILE = "/abs/path/to/operator_ed25519.pub"
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/boot-script/files/boot.cmd"
# Load optional per-board MAC and optional PL bitstream, then boot FIT.
# Keep relocated FDT below 0x0f000000 so reserved-memory 0x1c000000..0x1dffffff stays free.
setenv fdt_high 0x0f000000
setenv bootargs
setenv board_ethaddr
setenv pl_enable_axi
setenv pl_bit_loaded 0
if fatload mmc 0:1 0x03100000 uEnv.txt; then
    if env import -t -r 0x03100000 ${filesize} board_ethaddr pl_enable_axi; then
        if test -n "${board_ethaddr}"; then
            env set -f ethaddr "${board_ethaddr}"
        fi
    fi
fi
if fatload mmc 0:1 0x04000000 fpga.bit; then
    if fpga loadb 0 0x04000000 ${filesize}; then
        setenv pl_bit_loaded 1
    fi
fi
if test "${pl_enable_axi}" = "1" && test "${pl_bit_loaded}" = "1"; then
    if fatload mmc 0:1 0x10000000 image.ub; then
        bootm 0x10000000#conf-axi
    fi
else
    mw.l 0xf8000008 0xdf0d
    mw.l 0xf8000240 0xf
    mw.l 0xf8000900 0x0
    mw.l 0xf8000900 0xa
    mw.l 0xf8000004 0x767b
    if fatload mmc 0:1 0x10000000 image.ub; then
        bootm 0x10000000
    fi
fi
echo "PYNQ-Z1 SD boot failed"
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/boot-script/pynq-z1-boot-script_1.0.bb"
SUMMARY = "Experimental PYNQ-Z1 SD boot script"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"
COMPATIBLE_MACHINE = "^pynq-z1$"
PACKAGE_ARCH = "${MACHINE_ARCH}"

SRC_URI = "file://boot.cmd"
S = "${WORKDIR}"
B = "${WORKDIR}/build"

DEPENDS = "u-boot-mkimage-native"
inherit deploy

do_compile() {
    mkimage -A arm -O linux -T script -C none \
        -n "PYNQ-Z1 SD boot" -d ${WORKDIR}/boot.cmd ${B}/boot.scr
}

do_deploy() {
    install -Dm 0644 ${B}/boot.scr ${DEPLOYDIR}/pynq-z1-boot-script/boot.scr
}
addtask deploy after do_compile before do_build
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/devicetree/files/zynq-pynq-z1-axi-led-ext.dtso"
// SPDX-License-Identifier: GPL-2.0-only
/dts-v1/;
/plugin/;

&fpga_full {
	#address-cells = <1>;
	#size-cells = <1>;
	external-fpga-config;

	axi-led-ctrl@40000000 {
		compatible = "openxc7,pynq-z1-axi-led-1.0";
		reg = <0x40000000 0x1000>;
		clocks = <&clkc 15>;
		clock-names = "s_axi_aclk";
		interrupt-parent = <&intc>;
		interrupts = <0 29 4>;
	};
};
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/devicetree/files/zynq-pynq-z1-axi-led.dtso"
// SPDX-License-Identifier: GPL-2.0-only
/dts-v1/;
/plugin/;

&fpga_full {
	#address-cells = <1>;
	#size-cells = <1>;
	firmware-name = "pynq-z1-axi-led.bin";

	axi-led-ctrl@40000000 {
		compatible = "openxc7,pynq-z1-axi-led-1.0";
		reg = <0x40000000 0x1000>;
		clocks = <&clkc 15>;
		clock-names = "s_axi_aclk";
		interrupt-parent = <&intc>;
		interrupts = <0 29 4>;
	};
};
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/devicetree/files/zynq-pynq-z1-ps-draft.dts"
// SPDX-License-Identifier: GPL-2.0-only
/dts-v1/;

#include "zynq-7000.dtsi"
#include <dt-bindings/gpio/gpio.h>

/ {
	model = "Digilent PYNQ-Z1";
	compatible = "digilent,pynq-z1", "xlnx,zynq-7000";

	aliases {
		ethernet0 = &gem0;
		i2c0 = &i2c0;
		i2c1 = &i2c1;
		mmc0 = &sdhci0;
		serial0 = &uart0;
		serial1 = &uart1;
		spi0 = &spi0;
	};

	memory@0 {
		device_type = "memory";
		reg = <0x00000000 0x20000000>;
	};

	reserved-memory {
		#address-cells = <1>;
		#size-cells = <1>;
		ranges;

		sdr_dma_ring: buffer@1c000000 {
			no-map;
			reg = <0x1c000000 0x02000000>;
		};
	};

	chosen {
		bootargs = "root=/dev/mmcblk0p2 rw rootfstype=ext4 rootwait devtmpfs.mount=1 clk_ignore_unused";
		stdout-path = "serial0:115200n8";
	};

	usb_phy0: phy0 {
		compatible = "usb-nop-xceiv";
		#phy-cells = <0>;
	};
};

&cpu0 {
	operating-points = <
		650000 1000000
		325000 1000000
	>;
};

&clkc {
	ps-clk-frequency = <50000000>;
};

&adc {
	status = "okay";

	/*
	 * PYNQ-Z1 Arduino analog header A0..A5 routed via 2.32k/1.00k divider
	 * to Bank 35 differential VAUX pairs (xlnx,channels reg = vaux_idx + 1):
	 *   A0 -> VAUX1  (E17/D18) -> reg = <2>
	 *   A4 -> VAUX5  (J20/H20) -> reg = <6>
	 *   A2 -> VAUX6  (K14/J14) -> reg = <7>
	 *   A1 -> VAUX9  (E18/E19) -> reg = <10>
	 *   A5 -> VAUX13 (G19/G20) -> reg = <14>
	 *   A3 -> VAUX15 (K16/J16) -> reg = <16>
	 */
	xlnx,channels {
		#address-cells = <1>;
		#size-cells = <0>;

		channel@2 {
			reg = <2>;
		};

		channel@6 {
			reg = <6>;
		};

		channel@7 {
			reg = <7>;
		};

		channel@10 {
			reg = <10>;
		};

		channel@14 {
			reg = <14>;
		};

		channel@16 {
			reg = <16>;
		};
	};
};

&watchdog0 {
	status = "okay";
	timeout-sec = <10>;
};

&gpio0 {
	status = "okay";
	gpio-line-names =
		"MIO0", "MIO1_QSPI_CS", "MIO2_QSPI_IO0", "MIO3_QSPI_IO1",
		"MIO4_QSPI_IO2", "MIO5_QSPI_IO3", "MIO6_QSPI_CLK", "MIO7",
		"MIO8_QSPI_FBCLK", "MIO9_ETH_RST_N", "MIO10", "MIO11",
		"MIO12", "MIO13", "MIO14_UART0_RX", "MIO15_UART0_TX",
		"MIO16_ETH_TXCK", "MIO17_ETH_TXD0", "MIO18_ETH_TXD1", "MIO19_ETH_TXD2",
		"MIO20_ETH_TXD3", "MIO21_ETH_TXCTL", "MIO22_ETH_RXCK", "MIO23_ETH_RXD0",
		"MIO24_ETH_RXD1", "MIO25_ETH_RXD2", "MIO26_ETH_RXD3", "MIO27_ETH_RXCTL",
		"MIO28_USB_D4", "MIO29_USB_DIR", "MIO30_USB_STP", "MIO31_USB_NXT",
		"MIO32_USB_D0", "MIO33_USB_D1", "MIO34_USB_D2", "MIO35_USB_D3",
		"MIO36_USB_CLK", "MIO37_USB_D5", "MIO38_USB_D6", "MIO39_USB_D7",
		"MIO40_SD_CLK", "MIO41_SD_CMD", "MIO42_SD_D0", "MIO43_SD_D1",
		"MIO44_SD_D2", "MIO45_SD_D3", "MIO46_USB_RST_N", "MIO47_SD_CD",
		"MIO48", "MIO49", "MIO50", "MIO51",
		"MIO52_ETH_MDC", "MIO53_ETH_MDIO",
		"JA0", "JA1", "JA2", "JA3", "JA4", "JA5", "JA6", "JA7",
		"JB0", "JB1", "JB2", "JB3", "JB4", "JB5", "JB6", "JB7",
		"CK_IO2", "CK_IO3", "CK_IO4", "CK_IO5", "CK_IO6", "CK_IO7",
		"CK_IO8", "CK_IO9", "CK_IO10", "CK_IO11", "CK_IO12", "CK_IO13",
		"CK_A0", "CK_A1", "CK_A2", "CK_A3", "CK_A4", "CK_A5",
		"CK_IO26", "CK_IO27", "CK_IO28", "CK_IO29", "CK_IO30", "CK_IO31",
		"CK_IO32", "CK_IO33", "CK_IO34", "CK_IO35", "CK_IO36", "CK_IO37",
		"CK_IO38", "CK_IO39", "CK_IO40", "CK_IO41", "CK_IO42", "CRYPTO_SDA";

	usb-ulpi-rst-hog {
		gpio-hog;
		gpios = <46 GPIO_ACTIVE_HIGH>;
		output-high;
		line-name = "usb0-ulpi-rst-n";
	};
};

&uart0 {
	status = "okay";
};

&uart1 {
	status = "okay";
};

&i2c0 {
	status = "okay";
	clock-frequency = <400000>;
};

&i2c1 {
	status = "okay";
	clock-frequency = <100000>;
};

&spi0 {
	status = "okay";
	num-cs = <1>;

	spidev@0 {
		compatible = "rohm,dh2228fv";
		reg = <0>;
		spi-max-frequency = <10000000>;
	};
};

&sdhci0 {
	status = "okay";
};

&usb0 {
	status = "okay";
	dr_mode = "host";
	usb-phy = <&usb_phy0>;
};

&gem0 {
	status = "okay";
	phy-mode = "rgmii-id";
	phy-handle = <&ethernet_phy>;

	ethernet_phy: ethernet-phy@0 {
		reg = <0>;
	};
};
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/devicetree/files/zynq-pynq-z1-ps-slota.dts"
// SPDX-License-Identifier: GPL-2.0-only
#include "zynq-pynq-z1-ps-draft.dts"

/ {
	chosen {
		bootargs = "root=/dev/mmcblk0p2 rw rootfstype=ext4 rootdelay=2 devtmpfs.mount=1 clk_ignore_unused panic=5";
		stdout-path = "serial0:115200n8";
	};
};
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/devicetree/files/zynq-pynq-z1-ps-slotb.dts"
// SPDX-License-Identifier: GPL-2.0-only
#include "zynq-pynq-z1-ps-draft.dts"

/ {
	chosen {
		bootargs = "root=/dev/mmcblk0p3 rw rootfstype=ext4 rootdelay=2 devtmpfs.mount=1 clk_ignore_unused panic=5";
		stdout-path = "serial0:115200n8";
	};
};
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/devicetree/files/zynq-pynq-z1-sdr.dtso"
// SPDX-License-Identifier: GPL-2.0-only
/dts-v1/;
/plugin/;

&fpga_full {
	#address-cells = <1>;
	#size-cells = <1>;
	firmware-name = "pynq-z1-sdr.bin";

	sdr-ring@40000000 {
		compatible = "openxc7,pynq-z1-sdr-ring-1.0";
		reg = <0x40000000 0x1000>, <0xf8008000 0x1000>;
		reg-names = "axi_ctrl", "afi0";
		memory-region = <&sdr_dma_ring>;
		syscon = <&slcr>;
		clocks = <&clkc 15>, <&clkc 16>, <&clkc 0>;
		clock-names = "s_axi_aclk", "sdr_clk", "armpll";
		interrupt-parent = <&intc>;
		interrupts = <0 30 4>;
	};
};
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/devicetree/pynq-z1-linux-dtb_1.0.bb"
SUMMARY = "Mainline Linux Device Trees and Overlays for Digilent PYNQ-Z1"
LICENSE = "GPL-2.0-only"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/GPL-2.0-only;md5=801f80980d171dd6425610833a22dbe6"
COMPATIBLE_MACHINE = "^pynq-z1$"

SRC_URI = "file://zynq-pynq-z1-ps-draft.dts \
    file://zynq-pynq-z1-ps-slota.dts \
    file://zynq-pynq-z1-ps-slotb.dts \
    file://zynq-pynq-z1-axi-led.dtso \
    file://zynq-pynq-z1-axi-led-ext.dtso \
    file://zynq-pynq-z1-sdr.dtso"
DT_FILES = "zynq-pynq-z1-ps-draft.dts \
    zynq-pynq-z1-ps-slota.dts \
    zynq-pynq-z1-ps-slotb.dts \
    zynq-pynq-z1-axi-led.dtso \
    zynq-pynq-z1-axi-led-ext.dtso \
    zynq-pynq-z1-sdr.dtso"

inherit devicetree

SOURCE_DATE_EPOCH = "${SOURCE_DATE_EPOCH_FALLBACK}"
PROVIDES = ""

do_install:append() {
    install -Dm 0644 ${B}/zynq-pynq-z1-axi-led.dtbo \
        ${D}${nonarch_base_libdir}/firmware/pynq-z1-axi-led.dtbo
    install -Dm 0644 ${B}/zynq-pynq-z1-sdr.dtbo \
        ${D}${nonarch_base_libdir}/firmware/pynq-z1-sdr.dtbo
}

FILES:${PN} += " \
    ${nonarch_base_libdir}/firmware/pynq-z1-axi-led.dtbo \
    ${nonarch_base_libdir}/firmware/pynq-z1-sdr.dtbo \
"
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/fpga/files/axi_led_ctrl.v"
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps
`default_nettype none

/*
 * Zynq-7000 M_AXI_GP0 AXI3 32-bit slave register peripheral with PL->PS IRQ
 * Mapped 4 KiB aperture: 0x4000_0000 .. 0x4000_0FFF (outside -> DECERR 2'b11)
 *   0x00 ID_REG         (RO)  : 32'h5059_4E31 ("PYN1")
 *   0x04 CTRL_REG       (RW)  : [3:0] manual LED state, [7:4] per-LED override enable (reset 0xF0: all LEDs off)
 *   0x08 STATUS_REG     (RO)  : {22'b0, btns_deb[3:0], sw_deb[1:0], leds[3:0]}
 *   0x0C COUNT_REG      (RO)  : 32-bit free-running cycle counter on aclk (100 MHz)
 *   0x10 SCRATCH_REG    (RW)  : 32-bit read/write test register (supports WSTRB)
 *   0x14 IRQ_EN_REG     (RW)  : [6:0] IRQ enable ([1:0]=SW, [5:2]=BTN, [6]=SW_TRIG)
 *   0x18 IRQ_STAT_REG   (RW1C): [6:0] latched pending events (write 1 to clear)
 *   0x1C IRQ_TRIG_REG   (WO)  : [6:0] write 1 to inject event into IRQ_STAT_REG
 *   0x20 RGB4_PWM_REG   (RW)  : [23:16] LD4_R, [15:8] LD4_G, [7:0] LD4_B 8-bit PWM duty (24.41 kHz)
 *   0x24 RGB5_PWM_REG   (RW)  : [23:16] LD5_R, [15:8] LD5_G, [7:0] LD5_B 8-bit PWM duty (24.41 kHz)
 *   0x28 AUDIO_CTRL_REG (RW)  : [0] aud_en (AUD_SD), [1] mic_en (M_CLK 2.5 MHz), [31:16] tone half-period div (1.5625 MHz base)
 *   0x2C PDM_MIC_REG    (RO)  : [31:16] 16-bit frame seq, [15:0] 1-density over 4096 PDM clocks (1.6384 ms)
 */
module axi_led_ctrl #(
    parameter integer ID_WIDTH        = 12,
    parameter integer BLINK_BIT       = 26,
    parameter integer DEBOUNCE_CYCLES = 100000,
    parameter integer PDM_WINDOW_BITS = 4096
) (
    input  wire                  aclk,
    input  wire                  aresetn,

    input  wire [ID_WIDTH-1:0]   s_axi_awid,
    input  wire [31:0]           s_axi_awaddr,
    input  wire [3:0]            s_axi_awlen,
    input  wire [1:0]            s_axi_awburst,
    input  wire                  s_axi_awvalid,
    output reg                   s_axi_awready,

    input  wire [31:0]           s_axi_wdata,
    input  wire [3:0]            s_axi_wstrb,
    input  wire                  s_axi_wlast,
    input  wire                  s_axi_wvalid,
    output reg                   s_axi_wready,

    output reg  [ID_WIDTH-1:0]   s_axi_bid,
    output reg  [1:0]            s_axi_bresp,
    output reg                   s_axi_bvalid,
    input  wire                  s_axi_bready,

    input  wire [ID_WIDTH-1:0]   s_axi_arid,
    input  wire [31:0]           s_axi_araddr,
    input  wire [3:0]            s_axi_arlen,
    input  wire [1:0]            s_axi_arburst,
    input  wire                  s_axi_arvalid,
    output reg                   s_axi_arready,

    output reg  [ID_WIDTH-1:0]   s_axi_rid,
    output reg  [31:0]           s_axi_rdata,
    output reg  [1:0]            s_axi_rresp,
    output wire                  s_axi_rlast,
    output reg                   s_axi_rvalid,
    input  wire                  s_axi_rready,

    input  wire [1:0]            sw,
    input  wire [3:0]            btns,
    output wire [3:0]            leds,
    output wire [5:0]            rgb_leds,
    output reg                   aud_pwm,
    output wire                  aud_sd,
    output reg                   m_clk,
    input  wire                  m_data,
    output reg                   irq
);
    localparam [1:0] AXI_RESP_OKAY   = 2'b00;
    localparam [1:0] AXI_RESP_DECERR = 2'b11;

    function addr_in_4k_window(input [31:0] addr);
        begin
            addr_in_4k_window = (addr[29:12] == 18'd0);
        end
    endfunction

    function [31:0] axi_next_addr(
        input [31:0] addr,
        input [1:0]  burst,
        input [3:0]  burst_len
    );
        reg [31:0] wrap_mask;
        begin
            wrap_mask = {26'd0, burst_len, 2'b11};
            case (burst)
                2'b00:   axi_next_addr = addr; // FIXED
                2'b10:   axi_next_addr = (addr & ~wrap_mask) | ((addr + 32'd4) & wrap_mask); // WRAP
                default: axi_next_addr = addr + 32'd4; // INCR
            endcase
        end
    endfunction

    // 2-FF input synchronizers + per-channel debounce + edge detector for {btns[3:0], sw[1:0]}
    reg [1:0] sw_meta = 2'b00, sw_sync = 2'b00;
    reg [3:0] btns_meta = 4'b0000, btns_sync = 4'b0000;
    always @(posedge aclk) begin
        if (!aresetn) begin
            sw_meta   <= 2'b00;
            sw_sync   <= 2'b00;
            btns_meta <= 4'b0000;
            btns_sync <= 4'b0000;
        end else begin
            sw_meta   <= sw;
            sw_sync   <= sw_meta;
            btns_meta <= btns;
            btns_sync <= btns_meta;
        end
    end

    localparam integer DEB_TOP = (DEBOUNCE_CYCLES > 1) ? (DEBOUNCE_CYCLES - 1) : 0;
    wire [5:0] raw_in = {btns_sync, sw_sync};
    reg  [5:0] deb_state;
    reg  [5:0] deb_edge;
    reg        deb_init  = 1'b0;
    reg  [1:0] init_wait = 2'd0;

    always @(posedge aclk) begin
        if (!aresetn) begin
            deb_init  <= 1'b0;
            init_wait <= 2'd0;
        end else if (!deb_init) begin
            if (init_wait == 2'd2)
                deb_init <= 1'b1;
            else
                init_wait <= init_wait + 2'd1;
        end
    end

    genvar ch;
    generate
        for (ch = 0; ch < 6; ch = ch + 1) begin : gen_debounce
            reg [19:0] cnt = 20'd0;
            always @(posedge aclk) begin
                if (!aresetn) begin
                    deb_state[ch] <= 1'b0;
                    deb_edge[ch]  <= 1'b0;
                    cnt           <= 20'd0;
                end else if (!deb_init) begin
                    deb_edge[ch] <= 1'b0;
                    cnt          <= 20'd0;
                    if (init_wait == 2'd2)
                        deb_state[ch] <= raw_in[ch];
                end else if (raw_in[ch] == deb_state[ch]) begin
                    cnt          <= 20'd0;
                    deb_edge[ch] <= 1'b0;
                end else if (cnt == DEB_TOP[19:0]) begin
                    deb_state[ch] <= raw_in[ch];
                    cnt           <= 20'd0;
                    deb_edge[ch]  <= 1'b1;
                end else begin
                    cnt          <= cnt + 20'd1;
                    deb_edge[ch] <= 1'b0;
                end
            end
        end
    endgenerate

    wire [1:0] sw_deb   = deb_state[1:0];
    wire [3:0] btns_deb = deb_state[5:2];

    // Free-running counter and registers
    reg [31:0] cycle_count    = 32'd0;
    reg [31:0] ctrl_reg       = 32'h0000_00F0;
    reg [31:0] scratch_reg    = 32'd0;
    reg [23:0] rgb4_pwm_reg   = 24'd0;
    reg [23:0] rgb5_pwm_reg   = 24'd0;
    reg [31:0] audio_ctrl_reg = 32'd0;
    reg [6:0]  irq_en_reg     = 7'd0;
    reg [6:0]  irq_stat_reg   = 7'd0;
    reg [6:0]  w1c_pulse      = 7'd0;
    reg [6:0]  trig_pulse     = 7'd0;

    wire [3:0] hw_leds = {3'b000, cycle_count[BLINK_BIT]};
    genvar g;
    generate
        for (g = 0; g < 4; g = g + 1) begin : gen_leds
            assign leds[g] = ctrl_reg[g + 4] ? ctrl_reg[g] : hw_leds[g];
        end
    endgenerate

    // 6-channel 8-bit PWM for LD4 (B,G,R) and LD5 (B,G,R) at 100 MHz / 4096 = 24.41 kHz
    wire [7:0] pwm_phase = cycle_count[11:4];
    function pwm_out_bit(input [7:0] duty, input [7:0] phase);
        begin
            if (duty == 8'd0)
                pwm_out_bit = 1'b0;
            else if (duty == 8'd255)
                pwm_out_bit = 1'b1;
            else
                pwm_out_bit = (phase < duty);
        end
    endfunction

    assign rgb_leds[0] = pwm_out_bit(rgb4_pwm_reg[7:0],   pwm_phase); // LD4_B
    assign rgb_leds[1] = pwm_out_bit(rgb4_pwm_reg[15:8],  pwm_phase); // LD4_G
    assign rgb_leds[2] = pwm_out_bit(rgb4_pwm_reg[23:16], pwm_phase); // LD4_R
    assign rgb_leds[3] = pwm_out_bit(rgb5_pwm_reg[7:0],   pwm_phase); // LD5_B
    assign rgb_leds[4] = pwm_out_bit(rgb5_pwm_reg[15:8],  pwm_phase); // LD5_G
    assign rgb_leds[5] = pwm_out_bit(rgb5_pwm_reg[23:16], pwm_phase); // LD5_R

    // Audio square-wave/PWM tone generator (prescaled by 64 -> 1.5625 MHz tick)
    wire        aud_en       = audio_ctrl_reg[0];
    wire        mic_en       = audio_ctrl_reg[1];
    wire [15:0] aud_half_div = audio_ctrl_reg[31:16];
    reg  [5:0]  aud_presc    = 6'd0;
    reg  [15:0] aud_div_cnt  = 16'd0;
    assign aud_sd = aud_en;

    always @(posedge aclk) begin
        if (!aresetn || !aud_en || aud_half_div == 16'd0) begin
            aud_presc   <= 6'd0;
            aud_div_cnt <= 16'd0;
            aud_pwm     <= 1'b0;
        end else begin
            aud_presc <= aud_presc + 6'd1;
            if (aud_presc == 6'd63) begin
                if (aud_div_cnt + 16'd1 >= aud_half_div) begin
                    aud_div_cnt <= 16'd0;
                    aud_pwm     <= ~aud_pwm;
                end else begin
                    aud_div_cnt <= aud_div_cnt + 16'd1;
                end
            end
        end
    end

    // Onboard PDM microphone clock (100 MHz / 40 = 2.50 MHz) and 1-density window counter
    reg        m_data_meta = 1'b0, m_data_sync = 1'b0;
    reg  [5:0] pdm_clk_cnt = 6'd0;
    reg [15:0] pdm_bit_cnt = 16'd0;
    reg [15:0] pdm_acc     = 16'd0;
    reg [15:0] pdm_ones    = 16'd0;
    reg [15:0] pdm_seq     = 16'd0;

    always @(posedge aclk) begin
        if (!aresetn) begin
            m_data_meta <= 1'b0;
            m_data_sync <= 1'b0;
        end else begin
            m_data_meta <= m_data;
            m_data_sync <= m_data_meta;
        end
    end

    always @(posedge aclk) begin
        if (!aresetn || !mic_en) begin
            pdm_clk_cnt <= 6'd0;
            m_clk       <= 1'b0;
            pdm_bit_cnt <= 16'd0;
            pdm_acc     <= 16'd0;
            if (!aresetn) begin
                pdm_ones <= 16'd0;
                pdm_seq  <= 16'd0;
            end
        end else begin
            if (pdm_clk_cnt == 6'd19) begin
                pdm_clk_cnt <= 6'd0;
                m_clk       <= ~m_clk;
                if (!m_clk) begin
                    // Rising edge of m_clk: sample synchronized PDM bitstream
                    if (pdm_bit_cnt + 16'd1 >= PDM_WINDOW_BITS[15:0]) begin
                        pdm_ones    <= pdm_acc + {15'd0, m_data_sync};
                        pdm_seq     <= pdm_seq + 16'd1;
                        pdm_bit_cnt <= 16'd0;
                        pdm_acc     <= 16'd0;
                    end else begin
                        pdm_bit_cnt <= pdm_bit_cnt + 16'd1;
                        pdm_acc     <= pdm_acc + {15'd0, m_data_sync};
                    end
                end
            end else begin
                pdm_clk_cnt <= pdm_clk_cnt + 6'd1;
            end
        end
    end

    always @(posedge aclk) begin
        if (!aresetn)
            cycle_count <= 32'd0;
        else
            cycle_count <= cycle_count + 32'd1;
    end

    // AXI3 Write FSM (supports decoupled AW/W arrival, WSTRB, FIXED/INCR/WRAP, 4 KiB decode)
    reg                aw_active   = 1'b0;
    reg [ID_WIDTH-1:0] aw_id_q     = {ID_WIDTH{1'b0}};
    reg [31:0]         aw_addr_q   = 32'd0;
    reg [3:0]          aw_len_q    = 4'd0;
    reg [1:0]          aw_burst_q  = 2'b01;
    reg                aw_err_q    = 1'b0;

    reg                w_buffered  = 1'b0;
    reg [31:0]         w_data_q    = 32'd0;
    reg [3:0]          w_strb_q    = 4'd0;
    reg                w_last_q    = 1'b0;

    wire aw_fire = s_axi_awvalid && s_axi_awready;
    wire w_fire  = s_axi_wvalid  && s_axi_wready;

    task apply_reg_write(
        input [31:0] addr,
        input [31:0] data,
        input [3:0]  strb
    );
        begin
            if (addr_in_4k_window(addr) && addr[11:6] == 6'd0) begin
                case (addr[5:2])
                    4'h1: begin
                        if (strb[0]) ctrl_reg[7:0]   <= data[7:0];
                        if (strb[1]) ctrl_reg[15:8]  <= data[15:8];
                        if (strb[2]) ctrl_reg[23:16] <= data[23:16];
                        if (strb[3]) ctrl_reg[31:24] <= data[31:24];
                    end
                    4'h4: begin
                        if (strb[0]) scratch_reg[7:0]   <= data[7:0];
                        if (strb[1]) scratch_reg[15:8]  <= data[15:8];
                        if (strb[2]) scratch_reg[23:16] <= data[23:16];
                        if (strb[3]) scratch_reg[31:24] <= data[31:24];
                    end
                    4'h5: begin
                        if (strb[0]) irq_en_reg <= data[6:0];
                    end
                    4'h6: begin
                        if (strb[0]) w1c_pulse <= data[6:0];
                    end
                    4'h7: begin
                        if (strb[0]) trig_pulse <= data[6:0];
                    end
                    4'h8: begin
                        if (strb[0]) rgb4_pwm_reg[7:0]   <= data[7:0];
                        if (strb[1]) rgb4_pwm_reg[15:8]  <= data[15:8];
                        if (strb[2]) rgb4_pwm_reg[23:16] <= data[23:16];
                    end
                    4'h9: begin
                        if (strb[0]) rgb5_pwm_reg[7:0]   <= data[7:0];
                        if (strb[1]) rgb5_pwm_reg[15:8]  <= data[15:8];
                        if (strb[2]) rgb5_pwm_reg[23:16] <= data[23:16];
                    end
                    4'hA: begin
                        if (strb[0]) audio_ctrl_reg[7:0]   <= data[7:0];
                        if (strb[1]) audio_ctrl_reg[15:8]  <= data[15:8];
                        if (strb[2]) audio_ctrl_reg[23:16] <= data[23:16];
                        if (strb[3]) audio_ctrl_reg[31:24] <= data[31:24];
                    end
                    default: ;
                endcase
            end
        end
    endtask

    wire [6:0] next_irq_stat = (irq_stat_reg & ~w1c_pulse) | {1'b0, deb_edge} | trig_pulse;

    always @(posedge aclk) begin
        if (!aresetn) begin
            irq_stat_reg <= 7'd0;
            irq          <= 1'b0;
        end else begin
            irq_stat_reg <= next_irq_stat;
            irq          <= |(next_irq_stat & irq_en_reg);
        end
    end

    always @(posedge aclk) begin
        if (!aresetn) begin
            s_axi_awready <= 1'b1;
            s_axi_wready  <= 1'b1;
            s_axi_bvalid  <= 1'b0;
            s_axi_bid     <= {ID_WIDTH{1'b0}};
            s_axi_bresp   <= AXI_RESP_OKAY;
            aw_active      <= 1'b0;
            aw_err_q       <= 1'b0;
            w_buffered     <= 1'b0;
            ctrl_reg       <= 32'h0000_00F0;
            scratch_reg    <= 32'd0;
            rgb4_pwm_reg   <= 24'd0;
            rgb5_pwm_reg   <= 24'd0;
            audio_ctrl_reg <= 32'd0;
            irq_en_reg     <= 7'd0;
            w1c_pulse      <= 7'd0;
            trig_pulse     <= 7'd0;
        end else begin
            w1c_pulse  <= 7'd0;
            trig_pulse <= 7'd0;
            if (s_axi_bvalid && s_axi_bready) begin
                s_axi_bvalid  <= 1'b0;
                s_axi_awready <= 1'b1;
                s_axi_wready  <= 1'b1;
            end

            if (aw_fire && w_fire) begin
                apply_reg_write(s_axi_awaddr, s_axi_wdata, s_axi_wstrb);
                if (s_axi_wlast) begin
                    s_axi_awready <= 1'b0;
                    s_axi_wready  <= 1'b0;
                    s_axi_bid     <= s_axi_awid;
                    s_axi_bresp   <= addr_in_4k_window(s_axi_awaddr) ? AXI_RESP_OKAY : AXI_RESP_DECERR;
                    s_axi_bvalid  <= 1'b1;
                end else begin
                    aw_active     <= 1'b1;
                    aw_id_q       <= s_axi_awid;
                    aw_len_q      <= s_axi_awlen;
                    aw_burst_q    <= s_axi_awburst;
                    aw_err_q      <= !addr_in_4k_window(s_axi_awaddr);
                    aw_addr_q     <= axi_next_addr(s_axi_awaddr, s_axi_awburst, s_axi_awlen);
                    s_axi_awready <= 1'b0;
                    s_axi_wready  <= 1'b1;
                end
            end else if (aw_fire && w_buffered) begin
                apply_reg_write(s_axi_awaddr, w_data_q, w_strb_q);
                w_buffered <= 1'b0;
                if (w_last_q) begin
                    s_axi_awready <= 1'b0;
                    s_axi_wready  <= 1'b0;
                    s_axi_bid     <= s_axi_awid;
                    s_axi_bresp   <= addr_in_4k_window(s_axi_awaddr) ? AXI_RESP_OKAY : AXI_RESP_DECERR;
                    s_axi_bvalid  <= 1'b1;
                end else begin
                    aw_active     <= 1'b1;
                    aw_id_q       <= s_axi_awid;
                    aw_len_q      <= s_axi_awlen;
                    aw_burst_q    <= s_axi_awburst;
                    aw_err_q      <= !addr_in_4k_window(s_axi_awaddr);
                    aw_addr_q     <= axi_next_addr(s_axi_awaddr, s_axi_awburst, s_axi_awlen);
                    s_axi_awready <= 1'b0;
                    s_axi_wready  <= 1'b1;
                end
            end else if (aw_fire) begin
                aw_active     <= 1'b1;
                aw_id_q       <= s_axi_awid;
                aw_addr_q     <= s_axi_awaddr;
                aw_len_q      <= s_axi_awlen;
                aw_burst_q    <= s_axi_awburst;
                aw_err_q      <= 1'b0;
                s_axi_awready <= 1'b0;
            end else if (w_fire && aw_active) begin
                apply_reg_write(aw_addr_q, s_axi_wdata, s_axi_wstrb);
                if (s_axi_wlast) begin
                    aw_active    <= 1'b0;
                    s_axi_wready <= 1'b0;
                    s_axi_bid    <= aw_id_q;
                    s_axi_bresp  <= (aw_err_q || !addr_in_4k_window(aw_addr_q)) ? AXI_RESP_DECERR : AXI_RESP_OKAY;
                    s_axi_bvalid <= 1'b1;
                end else begin
                    aw_err_q  <= aw_err_q || !addr_in_4k_window(aw_addr_q);
                    aw_addr_q <= axi_next_addr(aw_addr_q, aw_burst_q, aw_len_q);
                end
            end else if (w_fire && !aw_active) begin
                w_buffered   <= 1'b1;
                w_data_q     <= s_axi_wdata;
                w_strb_q     <= s_axi_wstrb;
                w_last_q     <= s_axi_wlast;
                s_axi_wready <= 1'b0;
            end
        end
    end

    // AXI3 Read FSM (supports single-beat and FIXED/INCR/WRAP bursts with RID + RLAST + 4 KiB decode)
    reg [3:0]  rd_beats_left = 4'd0;
    reg [3:0]  rd_len_q      = 4'd0;
    reg [31:0] rd_addr_q     = 32'd0;
    reg [1:0]  rd_burst_q    = 2'b01;

    assign s_axi_rlast = (rd_beats_left == 4'd0);

    function [31:0] read_reg_mux(input [31:0] addr);
        begin
            if (!addr_in_4k_window(addr) || addr[11:6] != 6'd0) begin
                read_reg_mux = 32'h0000_0000;
            end else begin
                case (addr[5:2])
                    4'h0: read_reg_mux = 32'h5059_4E31; // "PYN1"
                    4'h1: read_reg_mux = ctrl_reg;
                    4'h2: read_reg_mux = {22'd0, btns_deb, sw_deb, leds};
                    4'h3: read_reg_mux = cycle_count;
                    4'h4: read_reg_mux = scratch_reg;
                    4'h5: read_reg_mux = {25'd0, irq_en_reg};
                    4'h6: read_reg_mux = {25'd0, irq_stat_reg};
                    4'h8: read_reg_mux = {8'd0, rgb4_pwm_reg};
                    4'h9: read_reg_mux = {8'd0, rgb5_pwm_reg};
                    4'hA: read_reg_mux = audio_ctrl_reg;
                    4'hB: read_reg_mux = {pdm_seq, pdm_ones};
                    default: read_reg_mux = 32'h0000_0000;
                endcase
            end
        end
    endfunction

    wire [31:0] next_rd_addr = axi_next_addr(rd_addr_q, rd_burst_q, rd_len_q);

    always @(posedge aclk) begin
        if (!aresetn) begin
            s_axi_arready <= 1'b1;
            s_axi_rvalid  <= 1'b0;
            s_axi_rid     <= {ID_WIDTH{1'b0}};
            s_axi_rdata   <= 32'd0;
            s_axi_rresp   <= AXI_RESP_OKAY;
            rd_beats_left <= 4'd0;
            rd_len_q      <= 4'd0;
            rd_addr_q     <= 32'd0;
            rd_burst_q    <= 2'b01;
        end else begin
            if (s_axi_arvalid && s_axi_arready) begin
                s_axi_arready <= 1'b0;
                s_axi_rid     <= s_axi_arid;
                s_axi_rdata   <= read_reg_mux(s_axi_araddr);
                s_axi_rresp   <= addr_in_4k_window(s_axi_araddr) ? AXI_RESP_OKAY : AXI_RESP_DECERR;
                s_axi_rvalid  <= 1'b1;
                rd_beats_left <= s_axi_arlen;
                rd_len_q      <= s_axi_arlen;
                rd_addr_q     <= s_axi_araddr;
                rd_burst_q    <= s_axi_arburst;
            end else if (s_axi_rvalid && s_axi_rready) begin
                if (rd_beats_left == 4'd0) begin
                    s_axi_rvalid  <= 1'b0;
                    s_axi_arready <= 1'b1;
                end else begin
                    rd_beats_left <= rd_beats_left - 4'd1;
                    rd_addr_q     <= next_rd_addr;
                    s_axi_rdata   <= read_reg_mux(next_rd_addr);
                    s_axi_rresp   <= addr_in_4k_window(next_rd_addr) ? AXI_RESP_OKAY : AXI_RESP_DECERR;
                end
            end
        end
    end
endmodule

`default_nettype wire
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/fpga/files/axi_led_ctrl_tb.v"
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps
`default_nettype none

module axi_led_ctrl_tb;
    reg         aclk = 1'b0;
    reg         aresetn = 1'b0;

    reg  [11:0] awid = 12'd0;
    reg  [31:0] awaddr = 32'd0;
    reg  [3:0]  awlen = 4'd0;
    reg  [1:0]  awburst = 2'b01;
    reg         awvalid = 1'b0;
    wire        awready;

    reg  [31:0] wdata = 32'd0;
    reg  [3:0]  wstrb = 4'hF;
    reg         wlast = 1'b0;
    reg         wvalid = 1'b0;
    wire        wready;

    wire [11:0] bid;
    wire [1:0]  bresp;
    wire        bvalid;
    reg         bready = 1'b1;

    reg  [11:0] arid = 12'd0;
    reg  [31:0] araddr = 32'd0;
    reg  [3:0]  arlen = 4'd0;
    reg  [1:0]  arburst = 2'b01;
    reg         arvalid = 1'b0;
    wire        arready;

    wire [11:0] rid;
    wire [31:0] rdata;
    wire [1:0]  rresp;
    wire        rlast;
    wire        rvalid;
    reg         rready = 1'b1;

    reg  [1:0]  sw = 2'b10;
    reg  [3:0]  btns = 4'b0101;
    wire [3:0]  leds;
    wire [5:0]  rgb_leds;
    wire        aud_pwm;
    wire        aud_sd;
    wire        m_clk;
    reg         m_data = 1'b1;
    wire        irq;

    axi_led_ctrl #(
        .ID_WIDTH(12),
        .BLINK_BIT(2),
        .DEBOUNCE_CYCLES(4),
        .PDM_WINDOW_BITS(8)
    ) dut (
        .aclk(aclk),
        .aresetn(aresetn),
        .s_axi_awid(awid),
        .s_axi_awaddr(awaddr),
        .s_axi_awlen(awlen),
        .s_axi_awburst(awburst),
        .s_axi_awvalid(awvalid),
        .s_axi_awready(awready),
        .s_axi_wdata(wdata),
        .s_axi_wstrb(wstrb),
        .s_axi_wlast(wlast),
        .s_axi_wvalid(wvalid),
        .s_axi_wready(wready),
        .s_axi_bid(bid),
        .s_axi_bresp(bresp),
        .s_axi_bvalid(bvalid),
        .s_axi_bready(bready),
        .s_axi_arid(arid),
        .s_axi_araddr(araddr),
        .s_axi_arlen(arlen),
        .s_axi_arburst(arburst),
        .s_axi_arvalid(arvalid),
        .s_axi_arready(arready),
        .s_axi_rid(rid),
        .s_axi_rdata(rdata),
        .s_axi_rresp(rresp),
        .s_axi_rlast(rlast),
        .s_axi_rvalid(rvalid),
        .s_axi_rready(rready),
        .sw(sw),
        .btns(btns),
        .leds(leds),
        .rgb_leds(rgb_leds),
        .aud_pwm(aud_pwm),
        .aud_sd(aud_sd),
        .m_clk(m_clk),
        .m_data(m_data),
        .irq(irq)
    );

    always #5 aclk = ~aclk;

    task axi_read_single(
        input  [11:0] id,
        input  [31:0] addr,
        output [31:0] data_out
    );
        begin
            @(posedge aclk);
            arid    <= id;
            araddr  <= addr;
            arlen   <= 4'd0;
            arburst <= 2'b01;
            arvalid <= 1'b1;
            while (!arready) @(posedge aclk);
            @(posedge aclk);
            arvalid <= 1'b0;
            while (!rvalid) @(posedge aclk);
            if (rid !== id) $fatal(1, "RID mismatch: got %h expected %h", rid, id);
            if (rlast !== 1'b1) $fatal(1, "RLAST not asserted on single read");
            if (rresp !== 2'b00) $fatal(1, "RRESP error: %b", rresp);
            data_out = rdata;
            @(posedge aclk);
        end
    endtask

    task axi_write_single(
        input [11:0] id,
        input [31:0] addr,
        input [31:0] data_in,
        input [3:0]  strb_in,
        input [1:0]  skew_mode // 0=same cycle, 1=AW first, 2=W first
    );
        begin
            @(posedge aclk);
            awid    <= id;
            awaddr  <= addr;
            awlen   <= 4'd0;
            awburst <= 2'b01;
            wdata   <= data_in;
            wstrb   <= strb_in;
            wlast   <= 1'b1;
            if (skew_mode == 2'd0) begin
                awvalid <= 1'b1;
                wvalid  <= 1'b1;
                @(posedge aclk);
                awvalid <= 1'b0;
                wvalid  <= 1'b0;
            end else if (skew_mode == 2'd1) begin
                awvalid <= 1'b1;
                @(posedge aclk);
                awvalid <= 1'b0;
                @(posedge aclk);
                wvalid  <= 1'b1;
                @(posedge aclk);
                wvalid  <= 1'b0;
            end else begin
                wvalid  <= 1'b1;
                @(posedge aclk);
                wvalid  <= 1'b0;
                @(posedge aclk);
                awvalid <= 1'b1;
                @(posedge aclk);
                awvalid <= 1'b0;
            end
            while (!bvalid) @(posedge aclk);
            if (bid !== id) $fatal(1, "BID mismatch: got %h expected %h", bid, id);
            if (bresp !== 2'b00) $fatal(1, "BRESP error: %b", bresp);
            @(posedge aclk);
        end
    endtask

    reg [31:0] val, val2;

    initial begin
        repeat (3) @(posedge aclk);
        aresetn <= 1'b1;
        repeat (3) @(posedge aclk);

        // 1. Check ID_REG == "PYN1" and default LEDs OFF (CTRL_REG == 0xF0)
        if (leds !== 4'b0000 || rgb_leds !== 6'b000000 || aud_sd !== 1'b0 || m_clk !== 1'b0)
            $fatal(1, "Peripherals not idle-off after reset: leds=%b rgb=%b", leds, rgb_leds);
        axi_read_single(12'h1A3, 32'h4000_0000, val);
        if (val !== 32'h5059_4E31) $fatal(1, "ID_REG mismatch: %h", val);

        // 2. Check free-running COUNT_REG advances
        axi_read_single(12'h055, 32'h4000_000C, val);
        axi_read_single(12'h056, 32'h4000_000C, val2);
        if (val2 <= val) $fatal(1, "COUNT_REG did not increment: %0d -> %0d", val, val2);

        // 3. Test SCRATCH_REG with same-cycle, AW-first, and W-first + WSTRB
        axi_write_single(12'h222, 32'h4000_0010, 32'hDEAD_BEEF, 4'hF, 2'd0);
        axi_read_single(12'h223, 32'h4000_0010, val);
        if (val !== 32'hDEAD_BEEF) $fatal(1, "SCRATCH same-cycle mismatch: %h", val);

        axi_write_single(12'h333, 32'h4000_0010, 32'h0000_CAFE, 4'b0011, 2'd1);
        axi_read_single(12'h334, 32'h4000_0010, val);
        if (val !== 32'hDEAD_CAFE) $fatal(1, "SCRATCH AW-first WSTRB mismatch: %h", val);

        // 4. Test CTRL_REG software LED override (W-first) + STATUS_REG sw/btns readback
        axi_write_single(12'h444, 32'h4000_0004, 32'h0000_00FA, 4'hF, 2'd2);
        #1;
        if (leds !== 4'b1010) $fatal(1, "LED override mismatch: %b", leds);
        axi_read_single(12'h445, 32'h4000_0008, val);
        if (val[9:0] !== {4'b0101, 2'b10, 4'b1010})
            $fatal(1, "STATUS_REG mismatch: %h", val);

        // 5. Test 2-beat INCR burst read (0x00 ID_REG, 0x04 CTRL_REG)
        @(posedge aclk);
        arid    <= 12'h777;
        araddr  <= 32'h4000_0000;
        arlen   <= 4'd1;
        arburst <= 2'b01;
        arvalid <= 1'b1;
        while (!arready) @(posedge aclk);
        @(posedge aclk);
        arvalid <= 1'b0;
        while (!rvalid) @(posedge aclk);
        if (rdata !== 32'h5059_4E31 || rlast !== 1'b0 || rid !== 12'h777)
            $fatal(1, "Burst beat 0 mismatch: data=%h rlast=%b rid=%h", rdata, rlast, rid);
        @(posedge aclk);
        while (!rvalid) @(posedge aclk);
        if (rdata !== 32'h0000_00FA || rlast !== 1'b1 || rid !== 12'h777)
            $fatal(1, "Burst beat 1 mismatch: data=%h rlast=%b rid=%h", rdata, rlast, rid);
        @(posedge aclk);

        // 6. Test 2-beat INCR burst write (0x04 CTRL_REG = 0xF5, 0x08 RO ignored) + WRAP read
        @(posedge aclk);
        awid    <= 12'h888;
        awaddr  <= 32'h4000_0004;
        awlen   <= 4'd1;
        awburst <= 2'b01;
        awvalid <= 1'b1;
        wdata   <= 32'h0000_00F5;
        wstrb   <= 4'hF;
        wlast   <= 1'b0;
        wvalid  <= 1'b1;
        @(posedge aclk);
        awvalid <= 1'b0;
        wdata   <= 32'hAAAA_5555;
        wlast   <= 1'b1;
        @(posedge aclk);
        wvalid  <= 1'b0;
        while (!bvalid) @(posedge aclk);
        if (bid !== 12'h888 || bresp !== 2'b00)
            $fatal(1, "Burst write response mismatch: bid=%h bresp=%b", bid, bresp);
        @(posedge aclk);
        if (leds !== 4'b0101) $fatal(1, "Burst write CTRL_REG LED mismatch: %b", leds);

        // 2-beat WRAP burst read starting at 0x04 wraps back to 0x00
        @(posedge aclk);
        arid    <= 12'h889;
        araddr  <= 32'h4000_0004;
        arlen   <= 4'd1;
        arburst <= 2'b10; // WRAP
        arvalid <= 1'b1;
        while (!arready) @(posedge aclk);
        @(posedge aclk);
        arvalid <= 1'b0;
        while (!rvalid) @(posedge aclk);
        if (rdata !== 32'h0000_00F5 || rlast !== 1'b0 || rresp !== 2'b00)
            $fatal(1, "WRAP beat 0 mismatch: data=%h rlast=%b rresp=%b", rdata, rlast, rresp);
        @(posedge aclk);
        while (!rvalid) @(posedge aclk);
        if (rdata !== 32'h5059_4E31 || rlast !== 1'b1 || rresp !== 2'b00)
            $fatal(1, "WRAP beat 1 mismatch: data=%h rlast=%b rresp=%b", rdata, rlast, rresp);
        @(posedge aclk);

        // 7. Test out-of-window DECERR (outside 4 KiB 0x4000_0000..0x4000_0FFF)
        @(posedge aclk);
        awid    <= 12'h999;
        awaddr  <= 32'h4000_1004;
        awlen   <= 4'd0;
        awburst <= 2'b01;
        awvalid <= 1'b1;
        wdata   <= 32'h0000_00FF;
        wstrb   <= 4'hF;
        wlast   <= 1'b1;
        wvalid  <= 1'b1;
        @(posedge aclk);
        awvalid <= 1'b0;
        wvalid  <= 1'b0;
        while (!bvalid) @(posedge aclk);
        if (bid !== 12'h999 || bresp !== 2'b11)
            $fatal(1, "Expected DECERR on out-of-window write, got bid=%h bresp=%b", bid, bresp);
        @(posedge aclk);
        if (leds !== 4'b0101) $fatal(1, "Out-of-window write mutated CTRL_REG!");

        @(posedge aclk);
        arid    <= 12'h99A;
        araddr  <= 32'h4000_1000;
        arlen   <= 4'd0;
        arburst <= 2'b01;
        arvalid <= 1'b1;
        while (!arready) @(posedge aclk);
        @(posedge aclk);
        arvalid <= 1'b0;
        while (!rvalid) @(posedge aclk);
        if (rid !== 12'h99A || rresp !== 2'b11 || rlast !== 1'b1)
            $fatal(1, "Expected DECERR on out-of-window read, got rid=%h rresp=%b", rid, rresp);
        @(posedge aclk);

        // 8. Test PL->PS IRQ_F2P: initial quiet state, bounce rejection, debounced edge, W1C, and SW_TRIG
        if (irq !== 1'b0) $fatal(1, "IRQ asserted unexpectedly after reset");
        axi_read_single(12'hA00, 32'h4000_0018, val);
        if (val !== 32'h0000_0000) $fatal(1, "Initial IRQ_STAT non-zero: %h", val);

        // Enable all 7 interrupt sources (SW[1:0], BTN[3:0], SW_TRIG)
        axi_write_single(12'hA01, 32'h4000_0014, 32'h0000_007F, 4'hF, 2'd0);
        if (irq !== 1'b0) $fatal(1, "IRQ asserted with empty IRQ_STAT");

        // Short 2-cycle contact bounce (< DEBOUNCE_CYCLES=4) on btns[1] must be rejected
        btns[1] <= 1'b1;
        repeat (2) @(posedge aclk);
        btns[1] <= 1'b0;
        repeat (8) @(posedge aclk);
        if (irq !== 1'b0) $fatal(1, "Glitch (< DEBOUNCE_CYCLES) falsely triggered IRQ");

        // Valid sustained press on btns[1] (bit 3 of IRQ_STAT) and toggle on sw[0] (bit 0)
        btns[1] <= 1'b1;
        sw[0]   <= 1'b1;
        repeat (8) @(posedge aclk);
        if (irq !== 1'b1) $fatal(1, "Debounced BTN1 + SW0 edges did not assert IRQ");
        axi_read_single(12'hA02, 32'h4000_0018, val);
        if (val !== 32'h0000_0009) $fatal(1, "Expected IRQ_STAT=0x09 (BTN1|SW0), got %h", val);

        // Partial W1C clear of SW0 (0x01) must leave BTN1 (0x08) pending and keep IRQ high
        axi_write_single(12'hA03, 32'h4000_0018, 32'h0000_0001, 4'h1, 2'd0);
        repeat (2) @(posedge aclk);
        if (irq !== 1'b1) $fatal(1, "IRQ dropped while BTN1 still pending");
        axi_read_single(12'hA04, 32'h4000_0018, val);
        if (val !== 32'h0000_0008) $fatal(1, "Expected IRQ_STAT=0x08 after partial W1C, got %h", val);

        // Clear remaining BTN1 (0x08) -> IRQ must deassert cleanly
        axi_write_single(12'hA05, 32'h4000_0018, 32'h0000_0008, 4'h1, 2'd0);
        repeat (2) @(posedge aclk);
        if (irq !== 1'b0) $fatal(1, "IRQ did not deassert after full W1C clear");

        // Software self-test trigger via IRQ_TRIG_REG (bit 6 = 0x40) + mask gating check
        axi_write_single(12'hA06, 32'h4000_001C, 32'h0000_0040, 4'h1, 2'd0);
        repeat (2) @(posedge aclk);
        if (irq !== 1'b1) $fatal(1, "IRQ_TRIG_REG did not assert IRQ");
        axi_write_single(12'hA07, 32'h4000_0014, 32'h0000_0000, 4'h1, 2'd0);
        repeat (2) @(posedge aclk);
        if (irq !== 1'b0) $fatal(1, "Disabling IRQ_EN did not gate IRQ line");
        axi_write_single(12'hA08, 32'h4000_0018, 32'h0000_0040, 4'h1, 2'd0);
        axi_read_single(12'hA09, 32'h4000_0018, val);
        if (val !== 32'h0000_0000) $fatal(1, "Expected IRQ_STAT=0 after W1C, got %h", val);

        // 9. Test RGB4/RGB5 8-bit PWM registers (0x20, 0x24): full, zero, and 50% (128/256) duty
        axi_write_single(12'hB01, 32'h4000_0020, 32'h00FF_00FF, 4'h7, 2'd0);
        axi_write_single(12'hB02, 32'h4000_0024, 32'h0000_FF00, 4'h7, 2'd0);
        #1;
        if (rgb_leds !== 6'b010_101)
            $fatal(1, "Expected rgb_leds=010_101 at full/zero duty, got %b", rgb_leds);

        axi_write_single(12'hB03, 32'h4000_0020, 32'h0000_0080, 4'h7, 2'd0);
        begin : pwm_mid_check
            integer k, hi_cnt;
            hi_cnt = 0;
            for (k = 0; k < 4096; k = k + 1) begin
                @(posedge aclk);
                if (rgb_leds[0] === 1'b1) hi_cnt = hi_cnt + 1;
            end
            if (hi_cnt != 2048)
                $fatal(1, "Expected 2048/4096 high cycles at duty=128, got %0d", hi_cnt);
        end

        // 10. Test Audio tone generator (0x28: aud_en=1, mic_en=1, aud_half_div=1) & PDM Mic (0x2C)
        axi_write_single(12'hC01, 32'h4000_0028, 32'h0001_0003, 4'hF, 2'd0);
        begin : aud_pdm_check
            integer k, saw_hi, saw_lo;
            saw_hi = 0;
            saw_lo = 0;
            for (k = 0; k < 400; k = k + 1) begin
                @(posedge aclk);
                if (aud_pwm === 1'b1) saw_hi = 1;
                if (aud_pwm === 1'b0) saw_lo = 1;
            end
            if (aud_sd !== 1'b1 || !saw_hi || !saw_lo)
                $fatal(1, "Audio check failed: aud_sd=%b saw_hi=%0d saw_lo=%0d", aud_sd, saw_hi, saw_lo);
        end
        axi_read_single(12'hC02, 32'h4000_002C, val);
        if (val[31:16] == 16'd0 || val[15:0] != 16'd8)
            $fatal(1, "PDM_MIC_REG unexpected all-ones value (expected seq>=1, ones=8): %h", val);

        // Toggle m_data on every m_clk negedge -> expect 4/8 (50% density)
        begin : pdm_toggle_check
            integer edges;
            for (edges = 0; edges < 20; edges = edges + 1) begin
                @(negedge m_clk);
                m_data <= ~m_data;
            end
        end
        axi_read_single(12'hC03, 32'h4000_002C, val);
        if (val[15:0] != 16'd4)
            $fatal(1, "PDM_MIC_REG unexpected 50%% toggle density (expected 4/8): %h", val);

        $display("PASS: axi_led_ctrl AXI3 + RGB PWM + Audio/PDM + debounce + IRQ_F2P verified");
        $finish;
    end
endmodule

`default_nettype wire
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/fpga/files/bit2zynqbin.py"
#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Extract Xilinx 7-series .bit 'e' payload and 32-bit byte-swap for zynq-fpga."""

import hashlib
import struct
import sys


def extract_bit_e_payload(data: bytes) -> bytes:
    pos = 0
    hdr_len = struct.unpack_from(">H", data, pos)[0]
    pos += 2 + hdr_len
    pos += 2  # skip format version word (0x0001)
    while pos < len(data):
        key = chr(data[pos])
        pos += 1
        if key == "e":
            plen = struct.unpack_from(">I", data, pos)[0]
            pos += 4
            if pos + plen != len(data):
                raise ValueError(f"Unexpected trailing bytes: {len(data) - (pos + plen)}")
            return data[pos : pos + plen]
        flen = struct.unpack_from(">H", data, pos)[0]
        pos += 2 + flen
    raise ValueError("Missing 'e' bitstream payload field")


def main() -> int:
    if len(sys.argv) != 5:
        print(
            "Usage: bit2zynqbin.py INPUT.bit OUTPUT.bin EXPECTED_RAW_SHA256 EXPECTED_BIN_SHA256",
            file=sys.stderr,
        )
        return 2

    in_bit, out_bin, exp_raw, exp_bin = sys.argv[1:]
    with open(in_bit, "rb") as f:
        raw = extract_bit_e_payload(f.read())

    if len(raw) % 4 != 0:
        raise ValueError(f"Payload length {len(raw)} is not 32-bit word aligned")

    raw_sha = hashlib.sha256(raw).hexdigest()
    if exp_raw != "auto" and raw_sha != exp_raw:
        raise ValueError(f"Raw payload SHA-256 mismatch: {raw_sha} != {exp_raw}")

    swapped = bytearray(len(raw))
    swapped[0::4] = raw[3::4]
    swapped[1::4] = raw[2::4]
    swapped[2::4] = raw[1::4]
    swapped[3::4] = raw[0::4]

    if b"\x66\x55\x99\xaa" not in swapped[:128]:
        raise ValueError("Swapped sync word 66 55 99 aa not found in header window")

    bin_sha = hashlib.sha256(swapped).hexdigest()
    if exp_bin != "auto" and bin_sha != exp_bin:
        raise ValueError(f"Swapped .bin SHA-256 mismatch: {bin_sha} != {exp_bin}")

    with open(out_bin, "wb") as f:
        f.write(swapped)
    print(f"RAW_SHA256={raw_sha} BIN_SHA256={bin_sha}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/fpga/files/enable_xadc_vaux_frames.py"
#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Enable Bank 35 RIOB33 analog VAUX pass-transistors in OpenXC7 frames.

OpenXC7's precompiled xc7z020clg400 chipdb omits the XADC BEL, and
prjxray-db/zynq7 does not emit FASM bits for the Bank 35 RIOB33.IOB_PADOUT ->
RIOB_MONITOR_P/N analog CMOS transmission gates. Without those configuration
words in frames 0x000024a6 (+0x26) and 0x000024a7 (+0x27), external analog
inputs on PYNQ-Z1 Arduino A0..A5 remain open-circuited at the IOB pad ring.

This deterministic post-fasm2frames pass enables the analog input mode words on
the six PYNQ-Z1 Arduino VAUX differential pairs in Bank 35 (base 0x00002480):
  - A0 -> VAUX1  (E17/D18, RIOB33_X73Y143, word offset 87)
  - A1 -> VAUX9  (E18/E19, RIOB33_X73Y139, word offset 79)
  - A4 -> VAUX5  (J20/H20, RIOB33_X73Y115, word offset 30)
  - A5 -> VAUX13 (G19/G20, RIOB33_X73Y113, word offset 26)
  - A2 -> VAUX6  (K14/J14, RIOB33_X73Y109, word offset 18)
  - A3 -> VAUX15 (K16/J16, RIOB33_X73Y101, word offset  2)
"""

import sys

BANK35_VAUX_OFFSETS = (87, 79, 30, 26, 18, 2)
ANALOG_FRAME_WORDS = (
    (0x000024A6, (0x00004104, 0x00000000, 0x41000000, 0x00400000)),
    (0x000024A7, (0x00000200, 0x00000082, 0x00000000, 0x20820000)),
)


def main() -> int:
    if len(sys.argv) != 3:
        sys.stderr.write(f"Usage: {sys.argv[0]} INPUT.frames OUTPUT.frames\n")
        return 2

    in_path, out_path = sys.argv[1], sys.argv[2]
    frames: dict[int, list[int]] = {}
    with open(in_path, "r", encoding="utf-8") as f:
        for line in f:
            s = line.strip()
            if not s:
                continue
            fa_str, words_str = s.split(None, 1)
            fa = int(fa_str, 16)
            frames[fa] = [int(w, 16) for w in words_str.split(",")]

    for faddr, pat in ANALOG_FRAME_WORDS:
        if faddr not in frames:
            frames[faddr] = [0] * 101
        row = frames[faddr]
        for woff in BANK35_VAUX_OFFSETS:
            for i in range(4):
                row[woff + i] |= pat[i]

    with open(out_path, "w", encoding="utf-8") as out:
        for fa in sorted(frames):
            words_hex = ",".join(f"0x{w:08x}" for w in frames[fa])
            out.write(f"0x{fa:08x} {words_hex}\n")

    return 0


if __name__ == "__main__":
    sys.exit(main())
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/fpga/files/main.v"
// SPDX-License-Identifier: MIT
`default_nettype none

module main (
    input  wire [1:0]  sw,
    input  wire [3:0]  btns,
    output wire [3:0]  leds,
    output wire [5:0]  rgb_leds,
    output wire        aud_pwm,
    output wire        aud_sd,
    output wire        m_clk,
    input  wire        m_data,
    inout  wire [7:0]  ja,
    inout  wire [7:0]  jb,
    input  wire        ck_uart_rx,
    output wire        ck_uart_tx,
    inout  wire [11:0] ck_io_low,
    inout  wire [5:0]  ck_a,
    inout  wire [16:0] ck_io_high,
    inout  wire        crypto_sda,
    inout  wire        ck_sck,
    inout  wire        ck_mosi,
    inout  wire        ck_miso,
    inout  wire        ck_ss,
    inout  wire        ck_scl,
    inout  wire        ck_sda,
    inout  wire        hdmi_tx_scl,
    inout  wire        hdmi_tx_sda
);
    wire [3:0] fclk_unbuf;
    wire [3:0] fclk_resetn;
    wire       axi_clk;

    BUFG fclk0_bufg (
        .I(fclk_unbuf[0]),
        .O(axi_clk)
    );

    wire        gp0_aresetn;
    wire [11:0] gp0_awid;
    wire [31:0] gp0_awaddr;
    wire [3:0]  gp0_awlen;
    wire [1:0]  gp0_awburst;
    wire        gp0_awvalid;
    wire        gp0_awready;

    wire [31:0] gp0_wdata;
    wire [3:0]  gp0_wstrb;
    wire        gp0_wlast;
    wire        gp0_wvalid;
    wire        gp0_wready;

    wire [11:0] gp0_bid;
    wire [1:0]  gp0_bresp;
    wire        gp0_bvalid;
    wire        gp0_bready;

    wire [11:0] gp0_arid;
    wire [31:0] gp0_araddr;
    wire [3:0]  gp0_arlen;
    wire [1:0]  gp0_arburst;
    wire        gp0_arvalid;
    wire        gp0_arready;

    wire [11:0] gp0_rid;
    wire [31:0] gp0_rdata;
    wire [1:0]  gp0_rresp;
    wire        gp0_rlast;
    wire        gp0_rvalid;
    wire        gp0_rready;

    wire       pl_irq_f2p0;

    // Synchronize active-low reset deassertion to axi_clk
    reg [1:0] rstn_sync = 2'b00;
    wire raw_rstn = fclk_resetn[0] & gp0_aresetn;
    always @(posedge axi_clk or negedge raw_rstn) begin
        if (!raw_rstn)
            rstn_sync <= 2'b00;
        else
            rstn_sync <= {rstn_sync[0], 1'b1};
    end

    axi_led_ctrl #(
        .ID_WIDTH(12),
        .BLINK_BIT(26),
        .DEBOUNCE_CYCLES(100000)
    ) u_axi_led_ctrl (
        .aclk(axi_clk),
        .aresetn(rstn_sync[1]),

        .s_axi_awid(gp0_awid),
        .s_axi_awaddr(gp0_awaddr),
        .s_axi_awlen(gp0_awlen),
        .s_axi_awburst(gp0_awburst),
        .s_axi_awvalid(gp0_awvalid),
        .s_axi_awready(gp0_awready),

        .s_axi_wdata(gp0_wdata),
        .s_axi_wstrb(gp0_wstrb),
        .s_axi_wlast(gp0_wlast),
        .s_axi_wvalid(gp0_wvalid),
        .s_axi_wready(gp0_wready),

        .s_axi_bid(gp0_bid),
        .s_axi_bresp(gp0_bresp),
        .s_axi_bvalid(gp0_bvalid),
        .s_axi_bready(gp0_bready),

        .s_axi_arid(gp0_arid),
        .s_axi_araddr(gp0_araddr),
        .s_axi_arlen(gp0_arlen),
        .s_axi_arburst(gp0_arburst),
        .s_axi_arvalid(gp0_arvalid),
        .s_axi_arready(gp0_arready),

        .s_axi_rid(gp0_rid),
        .s_axi_rdata(gp0_rdata),
        .s_axi_rresp(gp0_rresp),
        .s_axi_rlast(gp0_rlast),
        .s_axi_rvalid(gp0_rvalid),
        .s_axi_rready(gp0_rready),

        .sw(sw),
        .btns(btns),
        .leds(leds),
        .rgb_leds(rgb_leds),
        .aud_pwm(aud_pwm),
        .aud_sd(aud_sd),
        .m_clk(m_clk),
        .m_data(m_data),
        .irq(pl_irq_f2p0)
    );

    // Zynq PS7 EMIO bidirectional expansion routing (52 EMIO GPIO + I2C0/1 + SPI0 + UART1)
    wire [63:0] emio_gpio_o;
    wire [63:0] emio_gpio_tn;
    wire [51:0] emio_gpio_i_52;
    wire [63:0] emio_gpio_i = {12'b0, emio_gpio_i_52};

    genvar gi;
    generate
        for (gi = 0; gi < 8; gi = gi + 1) begin : gen_ja
            IOBUF u_iobuf_ja (.I(emio_gpio_o[gi]), .O(emio_gpio_i_52[gi]), .T(~emio_gpio_tn[gi]), .IO(ja[gi]));
            IOBUF u_iobuf_jb (.I(emio_gpio_o[8 + gi]), .O(emio_gpio_i_52[8 + gi]), .T(~emio_gpio_tn[8 + gi]), .IO(jb[gi]));
        end
        for (gi = 0; gi < 12; gi = gi + 1) begin : gen_ck_low
            IOBUF u_iobuf_ck_low (.I(emio_gpio_o[16 + gi]), .O(emio_gpio_i_52[16 + gi]), .T(~emio_gpio_tn[16 + gi]), .IO(ck_io_low[gi]));
        end
        for (gi = 0; gi < 6; gi = gi + 1) begin : gen_ck_a
            IOBUF u_iobuf_ck_a (.I(emio_gpio_o[28 + gi]), .O(emio_gpio_i_52[28 + gi]), .T(~emio_gpio_tn[28 + gi]), .IO(ck_a[gi]));
        end
        for (gi = 0; gi < 17; gi = gi + 1) begin : gen_ck_high
            IOBUF u_iobuf_ck_high (.I(emio_gpio_o[34 + gi]), .O(emio_gpio_i_52[34 + gi]), .T(~emio_gpio_tn[34 + gi]), .IO(ck_io_high[gi]));
        end
    endgenerate
    IOBUF u_iobuf_crypto (.I(emio_gpio_o[51]), .O(emio_gpio_i_52[51]), .T(~emio_gpio_tn[51]), .IO(crypto_sda));

    wire i2c0_sclo, i2c0_scltn, i2c0_scli;
    wire i2c0_sdao, i2c0_sdatn, i2c0_sdai;
    IOBUF u_iobuf_i2c0_scl (.I(i2c0_sclo), .O(i2c0_scli), .T(~i2c0_scltn), .IO(ck_scl));
    IOBUF u_iobuf_i2c0_sda (.I(i2c0_sdao), .O(i2c0_sdai), .T(~i2c0_sdatn), .IO(ck_sda));

    wire i2c1_sclo, i2c1_scltn, i2c1_scli;
    wire i2c1_sdao, i2c1_sdatn, i2c1_sdai;
    IOBUF u_iobuf_i2c1_scl (.I(i2c1_sclo), .O(i2c1_scli), .T(~i2c1_scltn), .IO(hdmi_tx_scl));
    IOBUF u_iobuf_i2c1_sda (.I(i2c1_sdao), .O(i2c1_sdai), .T(~i2c1_sdatn), .IO(hdmi_tx_sda));

    wire        spi0_sclko, spi0_sclktn, spi0_sclki;
    wire        spi0_mo,    spi0_motn,   spi0_si;
    wire        spi0_so,    spi0_stn,    spi0_mi;
    wire [2:0]  spi0_sson;
    wire        spi0_ssntn;
    wire        spi0_ss_unused;
    IOBUF u_iobuf_spi0_sck  (.I(spi0_sclko),    .O(spi0_sclki),     .T(~spi0_sclktn), .IO(ck_sck));
    IOBUF u_iobuf_spi0_mosi (.I(spi0_mo),       .O(spi0_si),        .T(~spi0_motn),   .IO(ck_mosi));
    IOBUF u_iobuf_spi0_miso (.I(spi0_so),       .O(spi0_mi),        .T(~spi0_stn),    .IO(ck_miso));
    IOBUF u_iobuf_spi0_ss0  (.I(spi0_sson[0]),  .O(spi0_ss_unused), .T(~spi0_ssntn),  .IO(ck_ss));

    /*
     * Instantiate the Zynq-7000 PS7 hard macro (Yosys share/yosys/xilinx/cells_xtra.v)
     * with explicit zero tie-offs on all unused PS7 inputs (including IRQF2P[19:1] so
     * inverted nFIQ/nIRQ lines [19:16] remain inactive) and IRQF2P[0] driven by
     * pl_irq_f2p0 -> GIC ID 61 (GIC_SPI 29, level-high) (325/325 PS7 inputs driven).
     */
    (* keep *) PS7 ps7_i (
        .FCLKCLK(fclk_unbuf),
        .FCLKRESETN(fclk_resetn),
        .MAXIGP0ARESETN(gp0_aresetn),
        .MAXIGP0AWID(gp0_awid),
        .MAXIGP0AWADDR(gp0_awaddr),
        .MAXIGP0AWLEN(gp0_awlen),
        .MAXIGP0AWBURST(gp0_awburst),
        .MAXIGP0AWVALID(gp0_awvalid),
        .MAXIGP0WDATA(gp0_wdata),
        .MAXIGP0WSTRB(gp0_wstrb),
        .MAXIGP0WLAST(gp0_wlast),
        .MAXIGP0WVALID(gp0_wvalid),
        .MAXIGP0BREADY(gp0_bready),
        .MAXIGP0ARID(gp0_arid),
        .MAXIGP0ARADDR(gp0_araddr),
        .MAXIGP0ARLEN(gp0_arlen),
        .MAXIGP0ARBURST(gp0_arburst),
        .MAXIGP0ARVALID(gp0_arvalid),
        .MAXIGP0RREADY(gp0_rready),
        .MAXIGP0ACLK(axi_clk),
        .MAXIGP0AWREADY(gp0_awready),
        .MAXIGP0WREADY(gp0_wready),
        .MAXIGP0BID(gp0_bid),
        .MAXIGP0BRESP(gp0_bresp),
        .MAXIGP0BVALID(gp0_bvalid),
        .MAXIGP0ARREADY(gp0_arready),
        .MAXIGP0RID(gp0_rid),
        .MAXIGP0RDATA(gp0_rdata),
        .MAXIGP0RRESP(gp0_rresp),
        .MAXIGP0RLAST(gp0_rlast),
        .MAXIGP0RVALID(gp0_rvalid),
        .DDRARB(4'b0),
        .DMA0ACLK(1'b0),
        .DMA0DAREADY(1'b0),
        .DMA0DRLAST(1'b0),
        .DMA0DRTYPE(2'b0),
        .DMA0DRVALID(1'b0),
        .DMA1ACLK(1'b0),
        .DMA1DAREADY(1'b0),
        .DMA1DRLAST(1'b0),
        .DMA1DRTYPE(2'b0),
        .DMA1DRVALID(1'b0),
        .DMA2ACLK(1'b0),
        .DMA2DAREADY(1'b0),
        .DMA2DRLAST(1'b0),
        .DMA2DRTYPE(2'b0),
        .DMA2DRVALID(1'b0),
        .DMA3ACLK(1'b0),
        .DMA3DAREADY(1'b0),
        .DMA3DRLAST(1'b0),
        .DMA3DRTYPE(2'b0),
        .DMA3DRVALID(1'b0),
        .EMIOCAN0PHYRX(1'b0),
        .EMIOCAN1PHYRX(1'b0),
        .EMIOENET0EXTINTIN(1'b0),
        .EMIOENET0GMIICOL(1'b0),
        .EMIOENET0GMIICRS(1'b0),
        .EMIOENET0GMIIRXCLK(1'b0),
        .EMIOENET0GMIIRXD(8'b0),
        .EMIOENET0GMIIRXDV(1'b0),
        .EMIOENET0GMIIRXER(1'b0),
        .EMIOENET0GMIITXCLK(1'b0),
        .EMIOENET0MDIOI(1'b0),
        .EMIOENET1EXTINTIN(1'b0),
        .EMIOENET1GMIICOL(1'b0),
        .EMIOENET1GMIICRS(1'b0),
        .EMIOENET1GMIIRXCLK(1'b0),
        .EMIOENET1GMIIRXD(8'b0),
        .EMIOENET1GMIIRXDV(1'b0),
        .EMIOENET1GMIIRXER(1'b0),
        .EMIOENET1GMIITXCLK(1'b0),
        .EMIOENET1MDIOI(1'b0),
        .EMIOGPIOO(emio_gpio_o),
        .EMIOGPIOTN(emio_gpio_tn),
        .EMIOGPIOI(emio_gpio_i),
        .EMIOI2C0SCLO(i2c0_sclo),
        .EMIOI2C0SCLTN(i2c0_scltn),
        .EMIOI2C0SDAO(i2c0_sdao),
        .EMIOI2C0SDATN(i2c0_sdatn),
        .EMIOI2C0SCLI(i2c0_scli),
        .EMIOI2C0SDAI(i2c0_sdai),
        .EMIOI2C1SCLO(i2c1_sclo),
        .EMIOI2C1SCLTN(i2c1_scltn),
        .EMIOI2C1SDAO(i2c1_sdao),
        .EMIOI2C1SDATN(i2c1_sdatn),
        .EMIOI2C1SCLI(i2c1_scli),
        .EMIOI2C1SDAI(i2c1_sdai),
        .EMIOPJTAGTCK(1'b0),
        .EMIOPJTAGTDI(1'b0),
        .EMIOPJTAGTMS(1'b0),
        .EMIOSDIO0CDN(1'b0),
        .EMIOSDIO0CLKFB(1'b0),
        .EMIOSDIO0CMDI(1'b0),
        .EMIOSDIO0DATAI(4'b0),
        .EMIOSDIO0WP(1'b0),
        .EMIOSDIO1CDN(1'b0),
        .EMIOSDIO1CLKFB(1'b0),
        .EMIOSDIO1CMDI(1'b0),
        .EMIOSDIO1DATAI(4'b0),
        .EMIOSDIO1WP(1'b0),
        .EMIOSPI0MO(spi0_mo),
        .EMIOSPI0MOTN(spi0_motn),
        .EMIOSPI0SCLKO(spi0_sclko),
        .EMIOSPI0SCLKTN(spi0_sclktn),
        .EMIOSPI0SO(spi0_so),
        .EMIOSPI0STN(spi0_stn),
        .EMIOSPI0SSON(spi0_sson),
        .EMIOSPI0SSNTN(spi0_ssntn),
        .EMIOSPI0MI(spi0_mi),
        .EMIOSPI0SCLKI(spi0_sclki),
        .EMIOSPI0SI(spi0_si),
        .EMIOSPI0SSIN(1'b1),
        .EMIOSPI1MI(1'b0),
        .EMIOSPI1SCLKI(1'b0),
        .EMIOSPI1SI(1'b0),
        .EMIOSPI1SSIN(1'b1),
        .EMIOSRAMINTIN(1'b0),
        .EMIOTRACECLK(1'b0),
        .EMIOTTC0CLKI(3'b0),
        .EMIOTTC1CLKI(3'b0),
        .EMIOUART0CTSN(1'b0),
        .EMIOUART0DCDN(1'b0),
        .EMIOUART0DSRN(1'b0),
        .EMIOUART0RIN(1'b0),
        .EMIOUART0RX(1'b0),
        .EMIOUART1TX(ck_uart_tx),
        .EMIOUART1CTSN(1'b0),
        .EMIOUART1DCDN(1'b0),
        .EMIOUART1DSRN(1'b0),
        .EMIOUART1RIN(1'b0),
        .EMIOUART1RX(ck_uart_rx),
        .EMIOUSB0VBUSPWRFAULT(1'b0),
        .EMIOUSB1VBUSPWRFAULT(1'b0),
        .EMIOWDTCLKI(1'b0),
        .EVENTEVENTI(1'b0),
        .FCLKCLKTRIGN(4'b0),
        .FPGAIDLEN(1'b0),
        .FTMDTRACEINATID(4'b0),
        .FTMDTRACEINCLOCK(1'b0),
        .FTMDTRACEINDATA(32'b0),
        .FTMDTRACEINVALID(1'b0),
        .FTMTF2PDEBUG(32'b0),
        .FTMTF2PTRIG(4'b0),
        .FTMTP2FTRIGACK(4'b0),
        .IRQF2P({19'b0, pl_irq_f2p0}),
        .MAXIGP1ACLK(1'b0),
        .MAXIGP1ARREADY(1'b0),
        .MAXIGP1AWREADY(1'b0),
        .MAXIGP1BID(12'b0),
        .MAXIGP1BRESP(2'b0),
        .MAXIGP1BVALID(1'b0),
        .MAXIGP1RDATA(32'b0),
        .MAXIGP1RID(12'b0),
        .MAXIGP1RLAST(1'b0),
        .MAXIGP1RRESP(2'b0),
        .MAXIGP1RVALID(1'b0),
        .MAXIGP1WREADY(1'b0),
        .SAXIACPACLK(1'b0),
        .SAXIACPARADDR(32'b0),
        .SAXIACPARBURST(2'b0),
        .SAXIACPARCACHE(4'b0),
        .SAXIACPARID(3'b0),
        .SAXIACPARLEN(4'b0),
        .SAXIACPARLOCK(2'b0),
        .SAXIACPARPROT(3'b0),
        .SAXIACPARQOS(4'b0),
        .SAXIACPARSIZE(2'b0),
        .SAXIACPARUSER(5'b0),
        .SAXIACPARVALID(1'b0),
        .SAXIACPAWADDR(32'b0),
        .SAXIACPAWBURST(2'b0),
        .SAXIACPAWCACHE(4'b0),
        .SAXIACPAWID(3'b0),
        .SAXIACPAWLEN(4'b0),
        .SAXIACPAWLOCK(2'b0),
        .SAXIACPAWPROT(3'b0),
        .SAXIACPAWQOS(4'b0),
        .SAXIACPAWSIZE(2'b0),
        .SAXIACPAWUSER(5'b0),
        .SAXIACPAWVALID(1'b0),
        .SAXIACPBREADY(1'b0),
        .SAXIACPRREADY(1'b0),
        .SAXIACPWDATA(64'b0),
        .SAXIACPWID(3'b0),
        .SAXIACPWLAST(1'b0),
        .SAXIACPWSTRB(8'b0),
        .SAXIACPWVALID(1'b0),
        .SAXIGP0ACLK(1'b0),
        .SAXIGP0ARADDR(32'b0),
        .SAXIGP0ARBURST(2'b0),
        .SAXIGP0ARCACHE(4'b0),
        .SAXIGP0ARID(6'b0),
        .SAXIGP0ARLEN(4'b0),
        .SAXIGP0ARLOCK(2'b0),
        .SAXIGP0ARPROT(3'b0),
        .SAXIGP0ARQOS(4'b0),
        .SAXIGP0ARSIZE(2'b0),
        .SAXIGP0ARVALID(1'b0),
        .SAXIGP0AWADDR(32'b0),
        .SAXIGP0AWBURST(2'b0),
        .SAXIGP0AWCACHE(4'b0),
        .SAXIGP0AWID(6'b0),
        .SAXIGP0AWLEN(4'b0),
        .SAXIGP0AWLOCK(2'b0),
        .SAXIGP0AWPROT(3'b0),
        .SAXIGP0AWQOS(4'b0),
        .SAXIGP0AWSIZE(2'b0),
        .SAXIGP0AWVALID(1'b0),
        .SAXIGP0BREADY(1'b0),
        .SAXIGP0RREADY(1'b0),
        .SAXIGP0WDATA(32'b0),
        .SAXIGP0WID(6'b0),
        .SAXIGP0WLAST(1'b0),
        .SAXIGP0WSTRB(4'b0),
        .SAXIGP0WVALID(1'b0),
        .SAXIGP1ACLK(1'b0),
        .SAXIGP1ARADDR(32'b0),
        .SAXIGP1ARBURST(2'b0),
        .SAXIGP1ARCACHE(4'b0),
        .SAXIGP1ARID(6'b0),
        .SAXIGP1ARLEN(4'b0),
        .SAXIGP1ARLOCK(2'b0),
        .SAXIGP1ARPROT(3'b0),
        .SAXIGP1ARQOS(4'b0),
        .SAXIGP1ARSIZE(2'b0),
        .SAXIGP1ARVALID(1'b0),
        .SAXIGP1AWADDR(32'b0),
        .SAXIGP1AWBURST(2'b0),
        .SAXIGP1AWCACHE(4'b0),
        .SAXIGP1AWID(6'b0),
        .SAXIGP1AWLEN(4'b0),
        .SAXIGP1AWLOCK(2'b0),
        .SAXIGP1AWPROT(3'b0),
        .SAXIGP1AWQOS(4'b0),
        .SAXIGP1AWSIZE(2'b0),
        .SAXIGP1AWVALID(1'b0),
        .SAXIGP1BREADY(1'b0),
        .SAXIGP1RREADY(1'b0),
        .SAXIGP1WDATA(32'b0),
        .SAXIGP1WID(6'b0),
        .SAXIGP1WLAST(1'b0),
        .SAXIGP1WSTRB(4'b0),
        .SAXIGP1WVALID(1'b0),
        .SAXIHP0ACLK(1'b0),
        .SAXIHP0ARADDR(32'b0),
        .SAXIHP0ARBURST(2'b0),
        .SAXIHP0ARCACHE(4'b0),
        .SAXIHP0ARID(6'b0),
        .SAXIHP0ARLEN(4'b0),
        .SAXIHP0ARLOCK(2'b0),
        .SAXIHP0ARPROT(3'b0),
        .SAXIHP0ARQOS(4'b0),
        .SAXIHP0ARSIZE(2'b0),
        .SAXIHP0ARVALID(1'b0),
        .SAXIHP0AWADDR(32'b0),
        .SAXIHP0AWBURST(2'b0),
        .SAXIHP0AWCACHE(4'b0),
        .SAXIHP0AWID(6'b0),
        .SAXIHP0AWLEN(4'b0),
        .SAXIHP0AWLOCK(2'b0),
        .SAXIHP0AWPROT(3'b0),
        .SAXIHP0AWQOS(4'b0),
        .SAXIHP0AWSIZE(2'b0),
        .SAXIHP0AWVALID(1'b0),
        .SAXIHP0BREADY(1'b0),
        .SAXIHP0RDISSUECAP1EN(1'b0),
        .SAXIHP0RREADY(1'b0),
        .SAXIHP0WDATA(64'b0),
        .SAXIHP0WID(6'b0),
        .SAXIHP0WLAST(1'b0),
        .SAXIHP0WRISSUECAP1EN(1'b0),
        .SAXIHP0WSTRB(8'b0),
        .SAXIHP0WVALID(1'b0),
        .SAXIHP1ACLK(1'b0),
        .SAXIHP1ARADDR(32'b0),
        .SAXIHP1ARBURST(2'b0),
        .SAXIHP1ARCACHE(4'b0),
        .SAXIHP1ARID(6'b0),
        .SAXIHP1ARLEN(4'b0),
        .SAXIHP1ARLOCK(2'b0),
        .SAXIHP1ARPROT(3'b0),
        .SAXIHP1ARQOS(4'b0),
        .SAXIHP1ARSIZE(2'b0),
        .SAXIHP1ARVALID(1'b0),
        .SAXIHP1AWADDR(32'b0),
        .SAXIHP1AWBURST(2'b0),
        .SAXIHP1AWCACHE(4'b0),
        .SAXIHP1AWID(6'b0),
        .SAXIHP1AWLEN(4'b0),
        .SAXIHP1AWLOCK(2'b0),
        .SAXIHP1AWPROT(3'b0),
        .SAXIHP1AWQOS(4'b0),
        .SAXIHP1AWSIZE(2'b0),
        .SAXIHP1AWVALID(1'b0),
        .SAXIHP1BREADY(1'b0),
        .SAXIHP1RDISSUECAP1EN(1'b0),
        .SAXIHP1RREADY(1'b0),
        .SAXIHP1WDATA(64'b0),
        .SAXIHP1WID(6'b0),
        .SAXIHP1WLAST(1'b0),
        .SAXIHP1WRISSUECAP1EN(1'b0),
        .SAXIHP1WSTRB(8'b0),
        .SAXIHP1WVALID(1'b0),
        .SAXIHP2ACLK(1'b0),
        .SAXIHP2ARADDR(32'b0),
        .SAXIHP2ARBURST(2'b0),
        .SAXIHP2ARCACHE(4'b0),
        .SAXIHP2ARID(6'b0),
        .SAXIHP2ARLEN(4'b0),
        .SAXIHP2ARLOCK(2'b0),
        .SAXIHP2ARPROT(3'b0),
        .SAXIHP2ARQOS(4'b0),
        .SAXIHP2ARSIZE(2'b0),
        .SAXIHP2ARVALID(1'b0),
        .SAXIHP2AWADDR(32'b0),
        .SAXIHP2AWBURST(2'b0),
        .SAXIHP2AWCACHE(4'b0),
        .SAXIHP2AWID(6'b0),
        .SAXIHP2AWLEN(4'b0),
        .SAXIHP2AWLOCK(2'b0),
        .SAXIHP2AWPROT(3'b0),
        .SAXIHP2AWQOS(4'b0),
        .SAXIHP2AWSIZE(2'b0),
        .SAXIHP2AWVALID(1'b0),
        .SAXIHP2BREADY(1'b0),
        .SAXIHP2RDISSUECAP1EN(1'b0),
        .SAXIHP2RREADY(1'b0),
        .SAXIHP2WDATA(64'b0),
        .SAXIHP2WID(6'b0),
        .SAXIHP2WLAST(1'b0),
        .SAXIHP2WRISSUECAP1EN(1'b0),
        .SAXIHP2WSTRB(8'b0),
        .SAXIHP2WVALID(1'b0),
        .SAXIHP3ACLK(1'b0),
        .SAXIHP3ARADDR(32'b0),
        .SAXIHP3ARBURST(2'b0),
        .SAXIHP3ARCACHE(4'b0),
        .SAXIHP3ARID(6'b0),
        .SAXIHP3ARLEN(4'b0),
        .SAXIHP3ARLOCK(2'b0),
        .SAXIHP3ARPROT(3'b0),
        .SAXIHP3ARQOS(4'b0),
        .SAXIHP3ARSIZE(2'b0),
        .SAXIHP3ARVALID(1'b0),
        .SAXIHP3AWADDR(32'b0),
        .SAXIHP3AWBURST(2'b0),
        .SAXIHP3AWCACHE(4'b0),
        .SAXIHP3AWID(6'b0),
        .SAXIHP3AWLEN(4'b0),
        .SAXIHP3AWLOCK(2'b0),
        .SAXIHP3AWPROT(3'b0),
        .SAXIHP3AWQOS(4'b0),
        .SAXIHP3AWSIZE(2'b0),
        .SAXIHP3AWVALID(1'b0),
        .SAXIHP3BREADY(1'b0),
        .SAXIHP3RDISSUECAP1EN(1'b0),
        .SAXIHP3RREADY(1'b0),
        .SAXIHP3WDATA(64'b0),
        .SAXIHP3WID(6'b0),
        .SAXIHP3WLAST(1'b0),
        .SAXIHP3WRISSUECAP1EN(1'b0),
        .SAXIHP3WSTRB(8'b0),
        .SAXIHP3WVALID(1'b0)
    );
endmodule

`default_nettype wire
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/fpga/files/pynq-z1-sdr.xdc"
# SPDX-License-Identifier: MIT
# Digilent PYNQ-Z1 Rev.C XDC for OpenXC7 DIY SDR profile (pynq-z1-sdr.bin):
#   - ck_a[5:0] (Y11, Y12, W11, V11, T5, U10) and Bank 35 VAUX pairs
#     (E17/D18, E18/E19, K14/J14, K16/J16, J20/H20, G19/G20) intentionally
#     omitted so Arduino A0..A5 feed unshunted analog signals into PS-XADC.
#   - PMOD JA[7:0] and PMOD JB[7:0] freed for 12-bit 65 MSPS AD9226 bus.

# Slide switches SW0..SW1
set_property -dict {PACKAGE_PIN M20 IOSTANDARD LVCMOS33} [get_ports {sw[0]}]
set_property -dict {PACKAGE_PIN M19 IOSTANDARD LVCMOS33} [get_ports {sw[1]}]

# Push-buttons BTN0..BTN3
set_property -dict {PACKAGE_PIN D19 IOSTANDARD LVCMOS33} [get_ports {btns[0]}]
set_property -dict {PACKAGE_PIN D20 IOSTANDARD LVCMOS33} [get_ports {btns[1]}]
set_property -dict {PACKAGE_PIN L20 IOSTANDARD LVCMOS33} [get_ports {btns[2]}]
set_property -dict {PACKAGE_PIN L19 IOSTANDARD LVCMOS33} [get_ports {btns[3]}]

# User LEDs LD0..LD3
set_property -dict {PACKAGE_PIN R14 IOSTANDARD LVCMOS33} [get_ports {leds[0]}]
set_property -dict {PACKAGE_PIN P14 IOSTANDARD LVCMOS33} [get_ports {leds[1]}]
set_property -dict {PACKAGE_PIN N16 IOSTANDARD LVCMOS33} [get_ports {leds[2]}]
set_property -dict {PACKAGE_PIN M14 IOSTANDARD LVCMOS33} [get_ports {leds[3]}]

# ChipKIT / Arduino Shield: UART1 (D0=RX, D1=TX)
set_property -dict {PACKAGE_PIN T14 IOSTANDARD LVCMOS33 PULLUP TRUE} [get_ports ck_uart_rx]
set_property -dict {PACKAGE_PIN U12 IOSTANDARD LVCMOS33} [get_ports ck_uart_tx]

# ChipKIT / Arduino Shield: Digital D2..D13 -> EMIO GPIO[16..27]
set_property -dict {PACKAGE_PIN U13 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[0]}]
set_property -dict {PACKAGE_PIN V13 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[1]}]
set_property -dict {PACKAGE_PIN V15 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[2]}]
set_property -dict {PACKAGE_PIN T15 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[3]}]
set_property -dict {PACKAGE_PIN R16 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[4]}]
set_property -dict {PACKAGE_PIN U17 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[5]}]
set_property -dict {PACKAGE_PIN V17 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[6]}]
set_property -dict {PACKAGE_PIN V18 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[7]}]
set_property -dict {PACKAGE_PIN T16 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[8]}]
set_property -dict {PACKAGE_PIN R17 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[9]}]
set_property -dict {PACKAGE_PIN P18 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[10]}]
set_property -dict {PACKAGE_PIN N17 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[11]}]

# ChipKIT inner header IO26..IO42 -> EMIO GPIO[34..50]
set_property -dict {PACKAGE_PIN U5  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[0]}]
set_property -dict {PACKAGE_PIN V5  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[1]}]
set_property -dict {PACKAGE_PIN V6  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[2]}]
set_property -dict {PACKAGE_PIN U7  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[3]}]
set_property -dict {PACKAGE_PIN V7  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[4]}]
set_property -dict {PACKAGE_PIN U8  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[5]}]
set_property -dict {PACKAGE_PIN V8  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[6]}]
set_property -dict {PACKAGE_PIN V10 IOSTANDARD LVCMOS33} [get_ports {ck_io_high[7]}]
set_property -dict {PACKAGE_PIN W10 IOSTANDARD LVCMOS33} [get_ports {ck_io_high[8]}]
set_property -dict {PACKAGE_PIN W6  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[9]}]
set_property -dict {PACKAGE_PIN Y6  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[10]}]
set_property -dict {PACKAGE_PIN Y7  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[11]}]
set_property -dict {PACKAGE_PIN W8  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[12]}]
set_property -dict {PACKAGE_PIN Y8  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[13]}]
set_property -dict {PACKAGE_PIN W9  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[14]}]
set_property -dict {PACKAGE_PIN Y9  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[15]}]
set_property -dict {PACKAGE_PIN Y13 IOSTANDARD LVCMOS33} [get_ports {ck_io_high[16]}]

# CryptoAuth SDA -> EMIO GPIO[51]
set_property -dict {PACKAGE_PIN J15 IOSTANDARD LVCMOS33 PULLUP TRUE} [get_ports crypto_sda]

# ChipKIT / Arduino SPI0 header (synthesizer LO control)
set_property -dict {PACKAGE_PIN W15 IOSTANDARD LVCMOS33 PULLUP TRUE} [get_ports ck_miso]
set_property -dict {PACKAGE_PIN T12 IOSTANDARD LVCMOS33} [get_ports ck_mosi]
set_property -dict {PACKAGE_PIN H15 IOSTANDARD LVCMOS33} [get_ports ck_sck]
set_property -dict {PACKAGE_PIN F16 IOSTANDARD LVCMOS33 PULLUP TRUE} [get_ports ck_ss]

# ChipKIT / Arduino I2C0 (Si5351 synthesizer control) & HDMI TX DDC I2C1
set_property -dict {PACKAGE_PIN P16 IOSTANDARD LVCMOS33 PULLUP TRUE} [get_ports ck_scl]
set_property -dict {PACKAGE_PIN P15 IOSTANDARD LVCMOS33 PULLUP TRUE} [get_ports ck_sda]
set_property -dict {PACKAGE_PIN M17 IOSTANDARD LVCMOS33 PULLUP TRUE} [get_ports hdmi_tx_scl]
set_property -dict {PACKAGE_PIN M18 IOSTANDARD LVCMOS33 PULLUP TRUE} [get_ports hdmi_tx_sda]
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/fpga/files/pynq-z1.xdc"
# Monochromatic LEDs, Slide Switches, and Pushbuttons
set_property -dict { PACKAGE_PIN R14 IOSTANDARD LVCMOS33 } [get_ports {leds[0]}]
set_property -dict { PACKAGE_PIN P14 IOSTANDARD LVCMOS33 } [get_ports {leds[1]}]
set_property -dict { PACKAGE_PIN N16 IOSTANDARD LVCMOS33 } [get_ports {leds[2]}]
set_property -dict { PACKAGE_PIN M14 IOSTANDARD LVCMOS33 } [get_ports {leds[3]}]
set_property -dict { PACKAGE_PIN M20 IOSTANDARD LVCMOS33 } [get_ports {sw[0]}]
set_property -dict { PACKAGE_PIN M19 IOSTANDARD LVCMOS33 } [get_ports {sw[1]}]
set_property -dict { PACKAGE_PIN D19 IOSTANDARD LVCMOS33 } [get_ports {btns[0]}]
set_property -dict { PACKAGE_PIN D20 IOSTANDARD LVCMOS33 } [get_ports {btns[1]}]
set_property -dict { PACKAGE_PIN L20 IOSTANDARD LVCMOS33 } [get_ports {btns[2]}]
set_property -dict { PACKAGE_PIN L19 IOSTANDARD LVCMOS33 } [get_ports {btns[3]}]

# Tri-color RGB LEDs LD4 (B,G,R) and LD5 (B,G,R)
set_property -dict { PACKAGE_PIN L15 IOSTANDARD LVCMOS33 } [get_ports {rgb_leds[0]}]
set_property -dict { PACKAGE_PIN G17 IOSTANDARD LVCMOS33 } [get_ports {rgb_leds[1]}]
set_property -dict { PACKAGE_PIN N15 IOSTANDARD LVCMOS33 } [get_ports {rgb_leds[2]}]
set_property -dict { PACKAGE_PIN G14 IOSTANDARD LVCMOS33 } [get_ports {rgb_leds[3]}]
set_property -dict { PACKAGE_PIN L14 IOSTANDARD LVCMOS33 } [get_ports {rgb_leds[4]}]
set_property -dict { PACKAGE_PIN M15 IOSTANDARD LVCMOS33 } [get_ports {rgb_leds[5]}]

# Mono Audio Out & Onboard PDM MEMS Microphone
set_property -dict { PACKAGE_PIN R18 IOSTANDARD LVCMOS33 } [get_ports {aud_pwm}]
set_property -dict { PACKAGE_PIN T17 IOSTANDARD LVCMOS33 } [get_ports {aud_sd}]
set_property -dict { PACKAGE_PIN F17 IOSTANDARD LVCMOS33 } [get_ports {m_clk}]
set_property -dict { PACKAGE_PIN G18 IOSTANDARD LVCMOS33 } [get_ports {m_data}]

# PMOD JA (EMIO GPIO 0..7 -> Linux GPIO 54..61)
set_property -dict { PACKAGE_PIN Y18 IOSTANDARD LVCMOS33 } [get_ports {ja[0]}]
set_property -dict { PACKAGE_PIN Y19 IOSTANDARD LVCMOS33 } [get_ports {ja[1]}]
set_property -dict { PACKAGE_PIN Y16 IOSTANDARD LVCMOS33 } [get_ports {ja[2]}]
set_property -dict { PACKAGE_PIN Y17 IOSTANDARD LVCMOS33 } [get_ports {ja[3]}]
set_property -dict { PACKAGE_PIN U18 IOSTANDARD LVCMOS33 } [get_ports {ja[4]}]
set_property -dict { PACKAGE_PIN U19 IOSTANDARD LVCMOS33 } [get_ports {ja[5]}]
set_property -dict { PACKAGE_PIN W18 IOSTANDARD LVCMOS33 } [get_ports {ja[6]}]
set_property -dict { PACKAGE_PIN W19 IOSTANDARD LVCMOS33 } [get_ports {ja[7]}]

# PMOD JB (EMIO GPIO 8..15 -> Linux GPIO 62..69)
set_property -dict { PACKAGE_PIN W14 IOSTANDARD LVCMOS33 } [get_ports {jb[0]}]
set_property -dict { PACKAGE_PIN Y14 IOSTANDARD LVCMOS33 } [get_ports {jb[1]}]
set_property -dict { PACKAGE_PIN T11 IOSTANDARD LVCMOS33 } [get_ports {jb[2]}]
set_property -dict { PACKAGE_PIN T10 IOSTANDARD LVCMOS33 } [get_ports {jb[3]}]
set_property -dict { PACKAGE_PIN V16 IOSTANDARD LVCMOS33 } [get_ports {jb[4]}]
set_property -dict { PACKAGE_PIN W16 IOSTANDARD LVCMOS33 } [get_ports {jb[5]}]
set_property -dict { PACKAGE_PIN V12 IOSTANDARD LVCMOS33 } [get_ports {jb[6]}]
set_property -dict { PACKAGE_PIN W13 IOSTANDARD LVCMOS33 } [get_ports {jb[7]}]

# ChipKIT/Arduino UART1 (D0 RX, D1 TX -> /dev/ttyPS1)
set_property -dict { PACKAGE_PIN T14 IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports {ck_uart_rx}]
set_property -dict { PACKAGE_PIN U12 IOSTANDARD LVCMOS33 } [get_ports {ck_uart_tx}]

# ChipKIT/Arduino Digital Low D2..D13 (EMIO GPIO 16..27 -> Linux GPIO 70..81)
set_property -dict { PACKAGE_PIN U13 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[0]}]
set_property -dict { PACKAGE_PIN V13 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[1]}]
set_property -dict { PACKAGE_PIN V15 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[2]}]
set_property -dict { PACKAGE_PIN T15 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[3]}]
set_property -dict { PACKAGE_PIN R16 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[4]}]
set_property -dict { PACKAGE_PIN U17 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[5]}]
set_property -dict { PACKAGE_PIN V17 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[6]}]
set_property -dict { PACKAGE_PIN V18 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[7]}]
set_property -dict { PACKAGE_PIN T16 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[8]}]
set_property -dict { PACKAGE_PIN R17 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[9]}]
set_property -dict { PACKAGE_PIN P18 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[10]}]
set_property -dict { PACKAGE_PIN N17 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[11]}]

# ChipKIT/Arduino Outer Analog-as-Digital A0..A5 (EMIO GPIO 28..33 -> Linux GPIO 82..87)
set_property -dict { PACKAGE_PIN Y11 IOSTANDARD LVCMOS33 } [get_ports {ck_a[0]}]
set_property -dict { PACKAGE_PIN Y12 IOSTANDARD LVCMOS33 } [get_ports {ck_a[1]}]
set_property -dict { PACKAGE_PIN W11 IOSTANDARD LVCMOS33 } [get_ports {ck_a[2]}]
set_property -dict { PACKAGE_PIN V11 IOSTANDARD LVCMOS33 } [get_ports {ck_a[3]}]
set_property -dict { PACKAGE_PIN T5  IOSTANDARD LVCMOS33 } [get_ports {ck_a[4]}]
set_property -dict { PACKAGE_PIN U10 IOSTANDARD LVCMOS33 } [get_ports {ck_a[5]}]

# ChipKIT/Arduino Digital High IO26..IO42 (EMIO GPIO 34..50 -> Linux GPIO 88..104)
set_property -dict { PACKAGE_PIN U5  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[0]}]
set_property -dict { PACKAGE_PIN V5  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[1]}]
set_property -dict { PACKAGE_PIN V6  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[2]}]
set_property -dict { PACKAGE_PIN U7  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[3]}]
set_property -dict { PACKAGE_PIN V7  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[4]}]
set_property -dict { PACKAGE_PIN U8  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[5]}]
set_property -dict { PACKAGE_PIN V8  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[6]}]
set_property -dict { PACKAGE_PIN V10 IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[7]}]
set_property -dict { PACKAGE_PIN W10 IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[8]}]
set_property -dict { PACKAGE_PIN W6  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[9]}]
set_property -dict { PACKAGE_PIN Y6  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[10]}]
set_property -dict { PACKAGE_PIN Y7  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[11]}]
set_property -dict { PACKAGE_PIN W8  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[12]}]
set_property -dict { PACKAGE_PIN Y8  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[13]}]
set_property -dict { PACKAGE_PIN W9  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[14]}]
set_property -dict { PACKAGE_PIN Y9  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[15]}]
set_property -dict { PACKAGE_PIN Y13 IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[16]}]

# Crypto SDA (EMIO GPIO 51 -> Linux GPIO 105)
set_property -dict { PACKAGE_PIN J15 IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports {crypto_sda}]

# ChipKIT/Arduino SPI0 (/dev/spidev0.0)
set_property -dict { PACKAGE_PIN W15 IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports {ck_miso}]
set_property -dict { PACKAGE_PIN T12 IOSTANDARD LVCMOS33 } [get_ports {ck_mosi}]
set_property -dict { PACKAGE_PIN H15 IOSTANDARD LVCMOS33 } [get_ports {ck_sck}]
set_property -dict { PACKAGE_PIN F16 IOSTANDARD LVCMOS33 } [get_ports {ck_ss}]

# ChipKIT/Arduino I2C0 (/dev/i2c-0) & HDMI TX DDC I2C1 (/dev/i2c-1)
set_property -dict { PACKAGE_PIN P16 IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports {ck_scl}]
set_property -dict { PACKAGE_PIN P15 IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports {ck_sda}]
set_property -dict { PACKAGE_PIN M17 IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports {hdmi_tx_scl}]
set_property -dict { PACKAGE_PIN M18 IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports {hdmi_tx_sda}]
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/fpga/files/sdr_axi_ring.v"
// SPDX-License-Identifier: MIT
/*
 * OpenXC7 DIY SDR Ring DMA + IEEE-1588 PHC peripheral for Zynq-7000:
 *   - M_AXI_GP0 32-bit AXI3 slave (4 KiB window 0x4000_0000..0x4000_0FFF)
 *   - S_AXI_HP0 64-bit AXI3 master streaming 16-beat (128-byte) INCR bursts
 *     into reserved DDR3 ring buffer 0x1C00_0000..0x1DFF_FFFF (32 MiB)
 *   - Hardware address clamp preventing any write outside 0x1C00_0000..0x1DFF_FFFF
 *   - Write-response (BVALID) ordered WR_OFFSET advancement + IRQF2P[1] (SPI 30)
 *   - 64-bit IEEE-1588 PHC nanosecond clock with Q5.27 fractional addend at 65 MHz
 */
`default_nettype none

module sdr_axi_ring #(
    parameter integer ID_WIDTH        = 12,
    parameter integer DEBOUNCE_CYCLES = 65000
) (
    input  wire                  aclk,
    input  wire                  ctrl_aresetn,
    input  wire                  hp0_aresetn,

    // M_AXI_GP0 32-bit AXI3 Slave (control, status, PHC)
    input  wire [ID_WIDTH-1:0]   s_axi_awid,
    input  wire [31:0]           s_axi_awaddr,
    input  wire [3:0]            s_axi_awlen,
    input  wire [1:0]            s_axi_awburst,
    input  wire                  s_axi_awvalid,
    output reg                   s_axi_awready,

    input  wire [31:0]           s_axi_wdata,
    input  wire [3:0]            s_axi_wstrb,
    input  wire                  s_axi_wlast,
    input  wire                  s_axi_wvalid,
    output reg                   s_axi_wready,

    output reg  [ID_WIDTH-1:0]   s_axi_bid,
    output reg  [1:0]            s_axi_bresp,
    output reg                   s_axi_bvalid,
    input  wire                  s_axi_bready,

    input  wire [ID_WIDTH-1:0]   s_axi_arid,
    input  wire [31:0]           s_axi_araddr,
    input  wire [3:0]            s_axi_arlen,
    input  wire [1:0]            s_axi_arburst,
    input  wire                  s_axi_arvalid,
    output reg                   s_axi_arready,

    output reg  [ID_WIDTH-1:0]   s_axi_rid,
    output reg  [31:0]           s_axi_rdata,
    output reg  [1:0]            s_axi_rresp,
    output reg                   s_axi_rlast,
    output reg                   s_axi_rvalid,
    input  wire                  s_axi_rready,

    // S_AXI_HP0 64-bit AXI3 Master (write-only high-throughput IQ DMA)
    output wire [5:0]            m_axi_awid,
    output reg  [31:0]           m_axi_awaddr,
    output wire [3:0]            m_axi_awlen,
    output wire [1:0]            m_axi_awsize,
    output wire [1:0]            m_axi_awburst,
    output wire [1:0]            m_axi_awlock,
    output wire [3:0]            m_axi_awcache,
    output wire [2:0]            m_axi_awprot,
    output wire [3:0]            m_axi_awqos,
    output reg                   m_axi_awvalid,
    input  wire                  m_axi_awready,

    output wire [5:0]            m_axi_wid,
    output wire [63:0]           m_axi_wdata,
    output wire [7:0]            m_axi_wstrb,
    output wire                  m_axi_wlast,
    output reg                   m_axi_wvalid,
    input  wire                  m_axi_wready,

    input  wire [5:0]            m_axi_bid,
    input  wire [1:0]            m_axi_bresp,
    input  wire                  m_axi_bvalid,
    output wire                  m_axi_bready,

    // Board status I/O & interrupt IRQF2P[1]
    input  wire [1:0]            sw,
    input  wire [3:0]            btns,
    output wire [3:0]            leds,
    output reg                   irq
);
    localparam [1:0] AXI_OKAY   = 2'b00;
    localparam [1:0] AXI_DECERR = 2'b11;

    // Constant S_AXI_HP0 64-bit 16-beat (128-byte) INCR burst attributes
    assign m_axi_awid    = 6'd0;
    assign m_axi_awlen   = 4'd15;   // 16 beats * 8 bytes = 128 bytes/burst
    assign m_axi_awsize  = 2'b11;   // 8 bytes/beat (64-bit)
    assign m_axi_awburst = 2'b01;   // INCR
    assign m_axi_awlock  = 2'b00;   // Normal
    assign m_axi_awcache = 4'b0011; // Normal Non-cacheable Bufferable
    assign m_axi_awprot  = 3'b000;  // Secure data access to DDR3
    assign m_axi_awqos   = 4'b0000;
    assign m_axi_wid     = 6'd0;
    assign m_axi_wstrb   = 8'hFF;
    assign m_axi_bready  = 1'b1;

    // 2-FF input synchronizer & debouncer for SW[1:0] and BTN[3:0]
    wire [5:0] raw_in = {btns, sw};
    reg  [5:0] sync_s1  = 6'd0;
    reg  [5:0] sync_s2  = 6'd0;
    reg  [5:0] deb_val  = 6'd0;
    reg        deb_init = 1'b0;
    reg [16:0] deb_cnt [0:5];
    integer di;

    always @(posedge aclk) begin
        if (!ctrl_aresetn) begin
            sync_s1  <= 6'd0;
            sync_s2  <= 6'd0;
            deb_val  <= 6'd0;
            deb_init <= 1'b0;
            for (di = 0; di < 6; di = di + 1)
                deb_cnt[di] <= 17'd0;
        end else begin
            sync_s1 <= raw_in;
            sync_s2 <= sync_s1;
            if (!deb_init) begin
                deb_val  <= sync_s2;
                deb_init <= 1'b1;
            end else begin
                for (di = 0; di < 6; di = di + 1) begin
                    if (sync_s2[di] == deb_val[di]) begin
                        deb_cnt[di] <= 17'd0;
                    end else if (deb_cnt[di] >= DEBOUNCE_CYCLES - 1) begin
                        deb_val[di] <= sync_s2[di];
                        deb_cnt[di] <= 17'd0;
                    end else begin
                        deb_cnt[di] <= deb_cnt[di] + 17'd1;
                    end
                end
            end
        end
    end

    // Control & status registers
    reg        dma_enable      = 1'b0;
    reg        dma_oneshot     = 1'b0;
    reg        soft_reset_req  = 1'b0;
    reg        soft_reset_pend = 1'b0;
    reg [3:0]  led_ctrl        = 4'h0;
    reg [31:0] clk_counter     = 32'd0;
    reg [31:0] ring_base_reg   = 32'h1C00_0000;
    reg [31:0] ring_mask_reg   = 32'h01FF_FF80;
    reg [6:0]  irq_en_reg      = 7'd0;
    reg [6:0]  irq_stat_reg    = 7'd0;
    reg [31:0] target_bursts   = 32'd64;
    reg [31:0] rate_div_reg    = 32'd0;

    // 64-bit IEEE-1588 PHC nanosecond accumulator (Q5.27 @ 65 MHz: 15.38461538 ns = 0x7B13B13B)
    localparam [31:0] DEFAULT_PTP_ADDEND = 32'h7B13_B13B;
    reg [63:0] ptp_ns          = 64'd0;
    reg [26:0] ptp_subns       = 27'd0;
    reg [31:0] ptp_addend      = DEFAULT_PTP_ADDEND;
    reg [31:0] ptp_hi_shadow   = 32'd0;
    reg [31:0] ptp_set_lo      = 32'd0;
    reg        ptp_load_req    = 1'b0;
    reg [31:0] ptp_load_hi     = 32'd0;

    wire [32:0] ptp_sum = {6'd0, ptp_subns} + {1'b0, ptp_addend};

    // S_AXI_HP0 64-bit burst engine state
    localparam [1:0] HP_IDLE    = 2'd0;
    localparam [1:0] HP_BURST   = 2'd1;
    localparam [1:0] HP_WAIT_B  = 2'd2;
    localparam [1:0] HP_PACE    = 2'd3;

    reg [1:0]  hp_state        = HP_IDLE;
    reg [3:0]  beat_idx        = 4'd0;
    reg [31:0] beat_seq        = 32'd0;
    reg [31:0] wr_offset       = 32'd0;
    reg [31:0] burst_count     = 32'd0;
    reg [31:0] stride_count    = 32'd0;
    reg [31:0] pace_cnt        = 32'd0;
    reg        dma_done        = 1'b0;
    reg [1:0]  last_bresp      = 2'b00;
    reg        bresp_err       = 1'b0;
    reg        ev_block_done   = 1'b0;
    reg        ev_dma_err      = 1'b0;

    wire [15:0] iq_i = 16'h5A00 + beat_seq[15:0];
    wire [15:0] iq_q = 16'hA500 ^ beat_seq[15:0];
    assign m_axi_wdata = {iq_i, iq_q, beat_seq};
    assign m_axi_wlast = (beat_idx == 4'd15);

    wire dma_busy = (hp_state != HP_IDLE) || (dma_enable && !(dma_oneshot && dma_done));
    assign leds   = {dma_done, bresp_err, dma_busy, led_ctrl[0]};

    // Hardware-enforced 32 MiB carveout clamp (bits [31:25] hardwired to 7'b0001_110 -> 0x1C00_0000..0x1DFF_FF80)
    wire [31:0] base_off  = ring_base_reg & 32'h01FF_F000;
    wire [31:0] safe_base = 32'h1C00_0000 | base_off;
    wire [31:0] safe_mask = ring_mask_reg & 32'h01FF_FF80;
    wire [31:0] clamped_awaddr = 32'h1C00_0000 | ((base_off + (wr_offset & safe_mask)) & 32'h01FF_FF80);

    always @(posedge aclk) begin
        ev_block_done <= 1'b0;
        ev_dma_err    <= 1'b0;
        if (soft_reset_req)
            soft_reset_pend <= 1'b1;

        if (!ctrl_aresetn || !hp0_aresetn) begin
            hp_state        <= HP_IDLE;
            soft_reset_pend <= 1'b0;
            m_axi_awvalid   <= 1'b0;
            m_axi_awaddr    <= 32'h1C00_0000;
            m_axi_wvalid    <= 1'b0;
            beat_idx        <= 4'd0;
            beat_seq        <= 32'd0;
            wr_offset       <= 32'd0;
            burst_count     <= 32'd0;
            stride_count    <= 32'd0;
            pace_cnt        <= 32'd0;
            dma_done        <= 1'b0;
            last_bresp      <= 2'b00;
            bresp_err       <= 1'b0;
        end else begin
            case (hp_state)
                HP_IDLE: begin
                    if (soft_reset_req || soft_reset_pend) begin
                        soft_reset_pend <= 1'b0;
                        beat_idx        <= 4'd0;
                        beat_seq        <= 32'd0;
                        wr_offset       <= 32'd0;
                        burst_count     <= 32'd0;
                        stride_count    <= 32'd0;
                        pace_cnt        <= 32'd0;
                        dma_done        <= 1'b0;
                        last_bresp      <= 2'b00;
                        bresp_err       <= 1'b0;
                    end else if (dma_enable && !(dma_oneshot && dma_done)) begin
                        m_axi_awaddr  <= clamped_awaddr;
                        m_axi_awvalid <= 1'b1;
                        m_axi_wvalid  <= 1'b1;
                        beat_idx      <= 4'd0;
                        hp_state      <= HP_BURST;
                    end
                end

                HP_BURST: begin
                    if (m_axi_awvalid && m_axi_awready)
                        m_axi_awvalid <= 1'b0;

                    if (m_axi_wvalid && m_axi_wready) begin
                        beat_seq <= beat_seq + 32'd1;
                        if (beat_idx == 4'd15) begin
                            m_axi_wvalid <= 1'b0;
                            hp_state     <= HP_WAIT_B;
                        end else begin
                            beat_idx <= beat_idx + 4'd1;
                        end
                    end
                end

                HP_WAIT_B: begin
                    if (m_axi_awvalid && m_axi_awready)
                        m_axi_awvalid <= 1'b0;

                    if (m_axi_bvalid && !m_axi_awvalid) begin
                        last_bresp  <= m_axi_bresp;
                        wr_offset   <= (wr_offset + 32'd128) & safe_mask;
                        burst_count <= burst_count + 32'd1;
                        if (m_axi_bresp != 2'b00) begin
                            bresp_err  <= 1'b1;
                            ev_dma_err <= 1'b1;
                        end

                        if (dma_oneshot && (burst_count + 32'd1 >= target_bursts)) begin
                            dma_done      <= 1'b1;
                            stride_count  <= 32'd0;
                            ev_block_done <= 1'b1;
                            hp_state      <= HP_IDLE;
                        end else begin
                            if (target_bursts <= 32'd1 || (stride_count + 32'd1 >= target_bursts)) begin
                                stride_count  <= 32'd0;
                                ev_block_done <= 1'b1;
                            end else begin
                                stride_count <= stride_count + 32'd1;
                            end

                            if (rate_div_reg != 32'd0) begin
                                pace_cnt <= rate_div_reg;
                                hp_state <= HP_PACE;
                            end else begin
                                hp_state <= HP_IDLE;
                            end
                        end
                    end
                end

                HP_PACE: begin
                    if (!dma_enable || pace_cnt <= 32'd1) begin
                        pace_cnt <= 32'd0;
                        hp_state <= HP_IDLE;
                    end else begin
                        pace_cnt <= pace_cnt - 32'd1;
                    end
                end
            endcase
        end
    end

    // M_AXI_GP0 AXI3 Slave write/read FSM + PHC update
    reg                  aw_captured = 1'b0;
    reg [ID_WIDTH-1:0]   aw_id_q     = {ID_WIDTH{1'b0}};
    reg [31:0]           aw_addr_q   = 32'd0;
    reg [1:0]            aw_burst_q  = 2'b01;

    reg                  r_active    = 1'b0;
    reg [3:0]            r_beats_rem = 4'd0;
    reg [31:0]           r_addr_q    = 32'd0;
    reg [1:0]            r_burst_q   = 2'b01;
    reg [3:0]            r_len_q     = 4'd0;

    wire [31:0] r_wrap_mask = {26'd0, r_len_q, 2'b00};

    function [31:0] apply_wstrb(
        input [31:0] cur_val,
        input [31:0] new_val,
        input [3:0]  strb
    );
        begin
            apply_wstrb[ 7: 0] = strb[0] ? new_val[ 7: 0] : cur_val[ 7: 0];
            apply_wstrb[15: 8] = strb[1] ? new_val[15: 8] : cur_val[15: 8];
            apply_wstrb[23:16] = strb[2] ? new_val[23:16] : cur_val[23:16];
            apply_wstrb[31:24] = strb[3] ? new_val[31:24] : cur_val[31:24];
        end
    endfunction

    function [31:0] read_reg_mux(input [3:0] word_idx);
        begin
            case (word_idx)
                4'h0: read_reg_mux = 32'h5344_5231; // "SDR1"
                4'h1: read_reg_mux = {24'd0, led_ctrl, 2'b00, dma_oneshot, dma_enable};
                4'h2: read_reg_mux = {16'd0, deb_val[5:2], 2'b00, deb_val[1:0],
                                      3'b000, bresp_err, last_bresp, dma_done, dma_busy};
                4'h3: read_reg_mux = clk_counter;
                4'h4: read_reg_mux = safe_base;
                4'h5: read_reg_mux = safe_mask;
                4'h6: read_reg_mux = {25'd0, irq_en_reg};
                4'h7: read_reg_mux = {25'd0, irq_stat_reg};
                4'h8: read_reg_mux = 32'd0;
                4'h9: read_reg_mux = target_bursts;
                4'hA: read_reg_mux = wr_offset;
                4'hB: read_reg_mux = burst_count;
                4'hC: read_reg_mux = rate_div_reg;
                4'hD: read_reg_mux = ptp_ns[31:0];
                4'hE: read_reg_mux = ptp_hi_shadow;
                4'hF: read_reg_mux = ptp_addend;
                default: read_reg_mux = 32'd0;
            endcase
        end
    endfunction

    wire [31:0] w_eff_addr = s_axi_awvalid && s_axi_awready ? s_axi_awaddr : aw_addr_q;
    wire [1:0]  w_eff_brst = s_axi_awvalid && s_axi_awready ? s_axi_awburst : aw_burst_q;
    wire        w_in_range = (w_eff_addr[31:12] == 20'h40000);
    wire        r_in_range = (s_axi_araddr[31:12] == 20'h40000);
    wire        r_nxt_ok   = (r_addr_q[31:12] == 20'h40000);

    wire [31:0] r_next_addr =
        (r_burst_q == 2'b00) ? r_addr_q :
        (r_burst_q == 2'b10) ? ((r_addr_q & ~r_wrap_mask) | ((r_addr_q + 32'd4) & r_wrap_mask)) :
                               (r_addr_q + 32'd4);

    reg [6:0] next_irq_stat;

    always @(posedge aclk) begin
        soft_reset_req <= 1'b0;
        ptp_load_req   <= 1'b0;

        if (!ctrl_aresetn) begin
            clk_counter    <= 32'd0;
            dma_enable     <= 1'b0;
            dma_oneshot    <= 1'b0;
            led_ctrl       <= 4'h0;
            ring_base_reg  <= 32'h1C00_0000;
            ring_mask_reg  <= 32'h01FF_FF80;
            irq_en_reg     <= 7'd0;
            irq_stat_reg   <= 7'd0;
            target_bursts  <= 32'd64;
            rate_div_reg   <= 32'd0;
            ptp_ns         <= 64'd0;
            ptp_subns      <= 27'd0;
            ptp_addend     <= DEFAULT_PTP_ADDEND;
            ptp_hi_shadow  <= 32'd0;
            ptp_set_lo     <= 32'd0;
            irq            <= 1'b0;

            aw_captured    <= 1'b0;
            s_axi_awready  <= 1'b1;
            s_axi_wready   <= 1'b0;
            s_axi_bvalid   <= 1'b0;
            s_axi_bresp    <= AXI_OKAY;
            s_axi_bid      <= {ID_WIDTH{1'b0}};

            r_active       <= 1'b0;
            s_axi_arready  <= 1'b1;
            s_axi_rvalid   <= 1'b0;
            s_axi_rlast    <= 1'b0;
            s_axi_rresp    <= AXI_OKAY;
            s_axi_rdata    <= 32'd0;
            s_axi_rid      <= {ID_WIDTH{1'b0}};
        end else begin
            clk_counter <= clk_counter + 32'd1;

            if (ptp_load_req) begin
                ptp_ns    <= {ptp_load_hi, ptp_set_lo};
                ptp_subns <= 27'd0;
            end else begin
                ptp_subns <= ptp_sum[26:0];
                ptp_ns    <= ptp_ns + {58'd0, ptp_sum[32:27]};
            end

            next_irq_stat = irq_stat_reg;

            if (s_axi_awvalid && s_axi_awready) begin
                aw_captured   <= 1'b1;
                aw_id_q       <= s_axi_awid;
                aw_addr_q     <= s_axi_awaddr;
                aw_burst_q    <= s_axi_awburst;
                s_axi_awready <= 1'b0;
                s_axi_wready  <= 1'b1;
            end

            if (s_axi_wvalid && s_axi_wready) begin
                if (w_in_range) begin
                    case (w_eff_addr[5:2])
                        4'h1: begin
                            if (s_axi_wstrb[0]) begin
                                dma_enable  <= s_axi_wdata[0];
                                dma_oneshot <= s_axi_wdata[1];
                                if (s_axi_wdata[2] && !s_axi_wdata[0])
                                    soft_reset_req <= 1'b1;
                                led_ctrl    <= s_axi_wdata[7:4];
                            end
                        end
                        4'h4: ring_base_reg <= apply_wstrb(ring_base_reg, s_axi_wdata, s_axi_wstrb);
                        4'h5: ring_mask_reg <= apply_wstrb(ring_mask_reg, s_axi_wdata, s_axi_wstrb);
                        4'h6: if (s_axi_wstrb[0]) irq_en_reg <= s_axi_wdata[6:0];
                        4'h7: if (s_axi_wstrb[0]) next_irq_stat = next_irq_stat & ~s_axi_wdata[6:0];
                        4'h8: if (s_axi_wstrb[0]) next_irq_stat = next_irq_stat | s_axi_wdata[6:0];
                        4'h9: target_bursts <= apply_wstrb(target_bursts, s_axi_wdata, s_axi_wstrb);
                        4'hC: rate_div_reg  <= apply_wstrb(rate_div_reg, s_axi_wdata, s_axi_wstrb);
                        4'hD: ptp_set_lo    <= apply_wstrb(ptp_set_lo, s_axi_wdata, s_axi_wstrb);
                        4'hE: begin
                            if (&s_axi_wstrb) begin
                                ptp_load_hi  <= s_axi_wdata;
                                ptp_load_req <= 1'b1;
                            end
                        end
                        4'hF: ptp_addend    <= apply_wstrb(ptp_addend, s_axi_wdata, s_axi_wstrb);
                        default: ;
                    endcase
                end

                if (w_eff_brst != 2'b00)
                    aw_addr_q <= w_eff_addr + 32'd4;

                if (s_axi_wlast) begin
                    s_axi_wready <= 1'b0;
                    aw_captured  <= 1'b0;
                    s_axi_bid    <= (s_axi_awvalid && s_axi_awready) ? s_axi_awid : aw_id_q;
                    s_axi_bresp  <= w_in_range ? AXI_OKAY : AXI_DECERR;
                    s_axi_bvalid <= 1'b1;
                end
            end

            if (s_axi_bvalid && s_axi_bready) begin
                s_axi_bvalid  <= 1'b0;
                s_axi_awready <= 1'b1;
            end

            next_irq_stat = next_irq_stat | {5'd0, ev_dma_err, ev_block_done};
            irq_stat_reg <= next_irq_stat;
            irq          <= |(next_irq_stat & irq_en_reg);

            // AXI3 Read channel (atomic latch of ptp_hi_shadow when reading 0x34)
            if (s_axi_arvalid && s_axi_arready) begin
                s_axi_arready <= 1'b0;
                s_axi_rid     <= s_axi_arid;
                s_axi_rdata   <= r_in_range ? read_reg_mux(s_axi_araddr[5:2]) : 32'd0;
                if (r_in_range && s_axi_araddr[5:2] == 4'hD)
                    ptp_hi_shadow <= ptp_ns[63:32];
                s_axi_rresp   <= r_in_range ? AXI_OKAY : AXI_DECERR;
                s_axi_rlast   <= (s_axi_arlen == 4'd0);
                s_axi_rvalid  <= 1'b1;
                r_len_q       <= s_axi_arlen;
                r_burst_q     <= s_axi_arburst;
                r_beats_rem   <= s_axi_arlen;
                r_addr_q      <= (s_axi_arburst == 2'b00) ? s_axi_araddr : (s_axi_araddr + 32'd4);
                r_active      <= (s_axi_arlen != 4'd0);
            end else if (s_axi_rvalid && s_axi_rready) begin
                if (r_active) begin
                    s_axi_rdata <= r_nxt_ok ? read_reg_mux(r_addr_q[5:2]) : 32'd0;
                    if (r_nxt_ok && r_addr_q[5:2] == 4'hD)
                        ptp_hi_shadow <= ptp_ns[63:32];
                    s_axi_rresp <= r_nxt_ok ? AXI_OKAY : AXI_DECERR;
                    s_axi_rlast <= (r_beats_rem == 4'd1);
                    r_addr_q    <= r_next_addr;
                    r_beats_rem <= r_beats_rem - 4'd1;
                    if (r_beats_rem == 4'd1)
                        r_active <= 1'b0;
                end else begin
                    s_axi_rvalid  <= 1'b0;
                    s_axi_rlast   <= 1'b0;
                    s_axi_arready <= 1'b1;
                end
            end
        end
    end
endmodule

`default_nettype wire
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/fpga/files/sdr_axi_ring_tb.v"
// SPDX-License-Identifier: MIT
`timescale 1ns/1ps
`default_nettype none

module sdr_axi_ring_tb;
    reg         aclk = 1'b0;
    reg         ctrl_aresetn = 1'b0;
    reg         hp0_aresetn  = 1'b0;

    always #7.692 aclk = ~aclk; // ~65 MHz

    // M_AXI_GP0 signals
    reg  [11:0] awid = 12'd0;
    reg  [31:0] awaddr = 32'd0;
    reg  [3:0]  awlen = 4'd0;
    reg  [1:0]  awburst = 2'b01;
    reg         awvalid = 1'b0;
    wire        awready;

    reg  [31:0] wdata = 32'd0;
    reg  [3:0]  wstrb = 4'hF;
    reg         wlast = 1'b0;
    reg         wvalid = 1'b0;
    wire        wready;

    wire [11:0] bid;
    wire [1:0]  bresp;
    wire        bvalid;
    reg         bready = 1'b1;

    reg  [11:0] arid = 12'd0;
    reg  [31:0] araddr = 32'd0;
    reg  [3:0]  arlen = 4'd0;
    reg  [1:0]  arburst = 2'b01;
    reg         arvalid = 1'b0;
    wire        arready;

    wire [11:0] rid;
    wire [31:0] rdata;
    wire [1:0]  rresp;
    wire        rlast;
    wire        rvalid;
    reg         rready = 1'b1;

    // S_AXI_HP0 64-bit signals + behavioral DDR3 slave model
    wire [5:0]  m_awid;
    wire [31:0] m_awaddr;
    wire [3:0]  m_awlen;
    wire [1:0]  m_awsize;
    wire [1:0]  m_awburst;
    wire [1:0]  m_awlock;
    wire [3:0]  m_awcache;
    wire [2:0]  m_awprot;
    wire [3:0]  m_awqos;
    wire        m_awvalid;
    reg         m_awready = 1'b1;

    wire [5:0]  m_wid;
    wire [63:0] m_wdata;
    wire [7:0]  m_wstrb;
    wire        m_wlast;
    wire        m_wvalid;
    reg         m_wready = 1'b1;

    reg  [5:0]  m_bid = 6'd0;
    reg  [1:0]  m_bresp = 2'b00;
    reg         m_bvalid = 1'b0;
    wire        m_bready;

    reg  [1:0]  sw = 2'b01;
    reg  [3:0]  btns = 4'b0010;
    wire [3:0]  leds;
    wire        irq;

    sdr_axi_ring #(
        .ID_WIDTH(12),
        .DEBOUNCE_CYCLES(4)
    ) dut (
        .aclk(aclk),
        .ctrl_aresetn(ctrl_aresetn),
        .hp0_aresetn(hp0_aresetn),
        .s_axi_awid(awid), .s_axi_awaddr(awaddr), .s_axi_awlen(awlen),
        .s_axi_awburst(awburst), .s_axi_awvalid(awvalid), .s_axi_awready(awready),
        .s_axi_wdata(wdata), .s_axi_wstrb(wstrb), .s_axi_wlast(wlast),
        .s_axi_wvalid(wvalid), .s_axi_wready(wready),
        .s_axi_bid(bid), .s_axi_bresp(bresp), .s_axi_bvalid(bvalid), .s_axi_bready(bready),
        .s_axi_arid(arid), .s_axi_araddr(araddr), .s_axi_arlen(arlen),
        .s_axi_arburst(arburst), .s_axi_arvalid(arvalid), .s_axi_arready(arready),
        .s_axi_rid(rid), .s_axi_rdata(rdata), .s_axi_rresp(rresp),
        .s_axi_rlast(rlast), .s_axi_rvalid(rvalid), .s_axi_rready(rready),
        .m_axi_awid(m_awid), .m_axi_awaddr(m_awaddr), .m_axi_awlen(m_awlen),
        .m_axi_awsize(m_awsize), .m_axi_awburst(m_awburst), .m_axi_awlock(m_awlock),
        .m_axi_awcache(m_awcache), .m_axi_awprot(m_awprot), .m_axi_awqos(m_awqos),
        .m_axi_awvalid(m_awvalid), .m_axi_awready(m_awready),
        .m_axi_wid(m_wid), .m_axi_wdata(m_wdata), .m_axi_wstrb(m_wstrb),
        .m_axi_wlast(m_wlast), .m_axi_wvalid(m_wvalid), .m_axi_wready(m_wready),
        .m_axi_bid(m_bid), .m_axi_bresp(m_bresp), .m_axi_bvalid(m_bvalid), .m_axi_bready(m_bready),
        .sw(sw), .btns(btns), .leds(leds), .irq(irq)
    );

    // Behavioral 4 KiB slice of DDR3 @ 0x1C00_0000
    reg [63:0] ddr_mem [0:511];
    reg [31:0] cur_awaddr = 32'd0;
    reg [3:0]  cur_beat   = 4'd0;

    wire [31:0] eff_awaddr = (m_awvalid && m_awready) ? m_awaddr : cur_awaddr;
    wire [3:0]  eff_beat   = (m_awvalid && m_awready) ? 4'd0     : cur_beat;

    always @(posedge aclk) begin
        if (m_bvalid && m_bready)
            m_bvalid <= 1'b0;

        if (m_awvalid && m_awready) begin
            if (m_awaddr < 32'h1C00_0000 || m_awaddr >= 32'h1E00_0000)
                $fatal(1, "S_AXI_HP0 address escaped 32 MiB carveout: %h", m_awaddr);
            if (m_awsize !== 2'b11 || m_awlen !== 4'd15)
                $fatal(1, "Unexpected AWSIZE=%b AWLEN=%0d", m_awsize, m_awlen);
            cur_awaddr <= m_awaddr;
            cur_beat   <= 4'd0;
        end

        if (m_wvalid && m_wready) begin
            ddr_mem[(((eff_awaddr - 32'h1C00_0000) >> 3) + eff_beat) & 9'h1FF] <= m_wdata;
            if (m_wlast) begin
                if (eff_beat !== 4'd15)
                    $fatal(1, "WLAST asserted on beat %0d instead of 15", eff_beat);
                m_bresp  <= 2'b00;
                m_bvalid <= 1'b1;
                cur_beat <= 4'd0;
            end else begin
                cur_beat <= eff_beat + 4'd1;
            end
        end
    end

    task axi_write(input [31:0] addr, input [31:0] data);
        begin
            @(posedge aclk);
            awid <= 12'h1; awaddr <= addr; awlen <= 4'd0; awburst <= 2'b01; awvalid <= 1'b1;
            wdata <= data; wstrb <= 4'hF; wlast <= 1'b1; wvalid <= 1'b1;
            while (!awready) @(posedge aclk);
            @(posedge aclk);
            awvalid <= 1'b0;
            while (!wready) @(posedge aclk);
            @(posedge aclk);
            wvalid <= 1'b0; wlast <= 1'b0;
            while (!bvalid) @(posedge aclk);
            @(posedge aclk);
        end
    endtask

    task axi_read(input [31:0] addr, output [31:0] data);
        begin
            @(posedge aclk);
            arid <= 12'h2; araddr <= addr; arlen <= 4'd0; arburst <= 2'b01; arvalid <= 1'b1;
            while (!arready) @(posedge aclk);
            @(posedge aclk);
            arvalid <= 1'b0;
            while (!rvalid) @(posedge aclk);
            data = rdata;
            @(posedge aclk);
        end
    endtask

    reg [31:0] v, t0, t1;
    integer i;
    initial begin
        repeat (5) @(posedge aclk);
        ctrl_aresetn <= 1'b1;
        hp0_aresetn  <= 1'b1;
        repeat (5) @(posedge aclk);

        // 1. Check ID_REG = "SDR1" (0x53445231)
        axi_read(32'h4000_0000, v);
        if (v !== 32'h5344_5231) $fatal(1, "Unexpected ID_REG: %h", v);

        // 2. Verify hardware address clamp rejects rogue RING_BASE outside 0x1C00_0000..0x1DFF_FFFF
        axi_write(32'h4000_0010, 32'h0010_0000);
        axi_read(32'h4000_0010, v);
        if (v !== 32'h1C10_0000) $fatal(1, "Hardware base clamp failed: %h", v);
        axi_write(32'h4000_0010, 32'h1C00_0000);
        axi_write(32'h4000_0014, 32'h0000_0180); // 512 B wrap (4 bursts) for wrap test

        // 3. Verify 64-bit PHC nanosecond clock advances ~15.38 ns/cycle
        axi_read(32'h4000_0034, t0);
        repeat (65) @(posedge aclk);
        axi_read(32'h4000_0034, t1);
        if ((t1 - t0) < 32'd980 || (t1 - t0) > 32'd1100)
            $fatal(1, "PHC 65-cycle delta out of range (~1000 ns): %0d", t1 - t0);

        // 4. Run ONE_SHOT transfer of 6 bursts (768 bytes, wraps 512 B ring -> wr_offset = 256)
        axi_write(32'h4000_0024, 32'd6);          // TARGET_BURSTS = 6
        axi_write(32'h4000_0018, 32'h0000_0001);  // IRQ_EN = BLOCK_DONE
        axi_write(32'h4000_0004, 32'h0000_0003);  // DMA_ENABLE | ONE_SHOT

        while (irq !== 1'b1) @(posedge aclk);

        axi_read(32'h4000_002C, v);
        if (v !== 32'd6) $fatal(1, "Expected BURST_COUNT=6, got %0d", v);
        axi_read(32'h4000_0028, v);
        if (v !== 32'd256) $fatal(1, "Expected wrapped WR_OFFSET=256, got %0d", v);

        // Verify wrapped beats 64..95 landed at ddr_mem[0..31] and beats 32..63 at ddr_mem[32..63]
        for (i = 0; i < 32; i = i + 1) begin
            if (ddr_mem[i] !== {16'(16'h5A00 + 64 + i), 16'(16'hA500 ^ (64 + i)), 32'(64 + i)})
                $fatal(1, "DDR ring wrap mismatch at word %0d: %h", i, ddr_mem[i]);
            if (ddr_mem[32 + i] !== {16'(16'h5A00 + 32 + i), 16'(16'hA500 ^ (32 + i)), 32'(32 + i)})
                $fatal(1, "DDR ring upper half mismatch at word %0d: %h", 32 + i, ddr_mem[32 + i]);
        end

        // Clear W1C IRQ -> irq must deassert
        axi_write(32'h4000_001C, 32'h0000_0001);
        repeat (2) @(posedge aclk);
        if (irq !== 1'b0) $fatal(1, "IRQ did not deassert after W1C");

        // 5. Verify high RING_BASE (0x1DFF_F000) + large mask NEVER escapes 0x1C00_0000..0x1DFF_FFFF
        axi_write(32'h4000_0004, 32'h0000_0004);  // SOFT_RESET in HP_IDLE
        axi_write(32'h4000_0010, 32'h1DFF_F000);  // 4 KiB below top of 32 MiB carveout
        axi_write(32'h4000_0014, 32'h01FF_FF80);  // Full 32 MiB mask -> crosses 0x1E00_0000 unless clamped!
        axi_write(32'h4000_0024, 32'd40);         // 40 * 128 B = 5120 B (> 4096 B, wraps at 0x1E00_0000 -> 0x1C00_0000!)
        axi_write(32'h4000_0004, 32'h0000_0003);  // DMA_ENABLE | ONE_SHOT
        while (irq !== 1'b1) @(posedge aclk);
        axi_write(32'h4000_001C, 32'h0000_0001);

        $display("PASS: sdr_axi_ring 64-bit S_AXI_HP0 DMA + hardware clamp + PHC + IRQ_F2P[1] verified");
        $finish;
    end
endmodule

`default_nettype wire
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/fpga/files/sdr_main.v"
// SPDX-License-Identifier: MIT
/*
 * Top-level OpenXC7 DIY SDR FPGA design for Digilent PYNQ-Z1:
 *   - Excludes ck_a[5:0] (Y11, Y12, W11, V11, T5, U10) and Bank 35 VAUX pairs
 *     so Arduino A0..A5 feed unshunted analog signals into PS-XADC (VAUX1/9/6/15/5/13)
 *   - Frees PMOD JA[7:0] and PMOD JB[7:0] for 12-bit 65 MSPS AD9226 parallel bus
 *   - Routes EMIO SPI0, I2C0, I2C1, UART1, CK_IO2..13, CK_IO26..42, CRYPTO_SDA
 *   - Clocks sdr_axi_ring from FCLKCLK[1] (65 MHz), drives S_AXI_HP0 (64-bit)
 *     and IRQF2P[1] (GIC SPI 30), and explicitly binds all 325 PS7 inputs.
 */
`default_nettype none

module sdr_main (
    input  wire [1:0]  sw,
    input  wire [3:0]  btns,
    output wire [3:0]  leds,
    input  wire        ck_uart_rx,
    output wire        ck_uart_tx,
    inout  wire [11:0] ck_io_low,
    inout  wire [16:0] ck_io_high,
    inout  wire        crypto_sda,
    inout  wire        ck_sck,
    inout  wire        ck_mosi,
    inout  wire        ck_miso,
    inout  wire        ck_ss,
    inout  wire        ck_scl,
    inout  wire        ck_sda,
    inout  wire        hdmi_tx_scl,
    inout  wire        hdmi_tx_sda
);
    wire [3:0] fclk_unbuf;
    wire [3:0] fclk_resetn;
    wire       sdr_clk;

    // FCLKCLK[1] = 65.000000 MHz (ARMPLL 1300 MHz / 20 configured by pynq-sdr-ring.ko)
    BUFG fclk1_bufg (
        .I(fclk_unbuf[1]),
        .O(sdr_clk)
    );

    wire        gp0_aresetn;
    wire [11:0] gp0_awid;
    wire [31:0] gp0_awaddr;
    wire [3:0]  gp0_awlen;
    wire [1:0]  gp0_awburst;
    wire        gp0_awvalid;
    wire        gp0_awready;

    wire [31:0] gp0_wdata;
    wire [3:0]  gp0_wstrb;
    wire        gp0_wlast;
    wire        gp0_wvalid;
    wire        gp0_wready;

    wire [11:0] gp0_bid;
    wire [1:0]  gp0_bresp;
    wire        gp0_bvalid;
    wire        gp0_bready;

    wire [11:0] gp0_arid;
    wire [31:0] gp0_araddr;
    wire [3:0]  gp0_arlen;
    wire [1:0]  gp0_arburst;
    wire        gp0_arvalid;
    wire        gp0_arready;

    wire [11:0] gp0_rid;
    wire [31:0] gp0_rdata;
    wire [1:0]  gp0_rresp;
    wire        gp0_rlast;
    wire        gp0_rvalid;
    wire        gp0_rready;

    wire        hp0_aresetn;
    wire [5:0]  hp0_awid;
    wire [31:0] hp0_awaddr;
    wire [3:0]  hp0_awlen;
    wire [1:0]  hp0_awsize;
    wire [1:0]  hp0_awburst;
    wire [1:0]  hp0_awlock;
    wire [3:0]  hp0_awcache;
    wire [2:0]  hp0_awprot;
    wire [3:0]  hp0_awqos;
    wire        hp0_awvalid;
    wire        hp0_awready;

    wire [5:0]  hp0_wid;
    wire [63:0] hp0_wdata;
    wire [7:0]  hp0_wstrb;
    wire        hp0_wlast;
    wire        hp0_wvalid;
    wire        hp0_wready;

    wire [5:0]  hp0_bid;
    wire [1:0]  hp0_bresp;
    wire        hp0_bvalid;
    wire        hp0_bready;

    wire        sdr_irq_f2p1;

    // Synchronize resets to sdr_clk (FCLK1 = 65 MHz)
    reg [1:0] ctrl_rstn_sync = 2'b00;
    wire raw_ctrl_rstn = fclk_resetn[1] & gp0_aresetn;
    always @(posedge sdr_clk or negedge raw_ctrl_rstn) begin
        if (!raw_ctrl_rstn)
            ctrl_rstn_sync <= 2'b00;
        else
            ctrl_rstn_sync <= {ctrl_rstn_sync[0], 1'b1};
    end

    reg [1:0] hp0_rstn_sync = 2'b00;
    wire raw_hp0_rstn = fclk_resetn[1] & hp0_aresetn;
    always @(posedge sdr_clk or negedge raw_hp0_rstn) begin
        if (!raw_hp0_rstn)
            hp0_rstn_sync <= 2'b00;
        else
            hp0_rstn_sync <= {hp0_rstn_sync[0], 1'b1};
    end

    sdr_axi_ring #(
        .ID_WIDTH(12),
        .DEBOUNCE_CYCLES(65000)
    ) u_sdr_axi_ring (
        .aclk(sdr_clk),
        .ctrl_aresetn(ctrl_rstn_sync[1]),
        .hp0_aresetn(hp0_rstn_sync[1]),

        .s_axi_awid(gp0_awid),
        .s_axi_awaddr(gp0_awaddr),
        .s_axi_awlen(gp0_awlen),
        .s_axi_awburst(gp0_awburst),
        .s_axi_awvalid(gp0_awvalid),
        .s_axi_awready(gp0_awready),

        .s_axi_wdata(gp0_wdata),
        .s_axi_wstrb(gp0_wstrb),
        .s_axi_wlast(gp0_wlast),
        .s_axi_wvalid(gp0_wvalid),
        .s_axi_wready(gp0_wready),

        .s_axi_bid(gp0_bid),
        .s_axi_bresp(gp0_bresp),
        .s_axi_bvalid(gp0_bvalid),
        .s_axi_bready(gp0_bready),

        .s_axi_arid(gp0_arid),
        .s_axi_araddr(gp0_araddr),
        .s_axi_arlen(gp0_arlen),
        .s_axi_arburst(gp0_arburst),
        .s_axi_arvalid(gp0_arvalid),
        .s_axi_arready(gp0_arready),

        .s_axi_rid(gp0_rid),
        .s_axi_rdata(gp0_rdata),
        .s_axi_rresp(gp0_rresp),
        .s_axi_rlast(gp0_rlast),
        .s_axi_rvalid(gp0_rvalid),
        .s_axi_rready(gp0_rready),

        .m_axi_awid(hp0_awid),
        .m_axi_awaddr(hp0_awaddr),
        .m_axi_awlen(hp0_awlen),
        .m_axi_awsize(hp0_awsize),
        .m_axi_awburst(hp0_awburst),
        .m_axi_awlock(hp0_awlock),
        .m_axi_awcache(hp0_awcache),
        .m_axi_awprot(hp0_awprot),
        .m_axi_awqos(hp0_awqos),
        .m_axi_awvalid(hp0_awvalid),
        .m_axi_awready(hp0_awready),

        .m_axi_wid(hp0_wid),
        .m_axi_wdata(hp0_wdata),
        .m_axi_wstrb(hp0_wstrb),
        .m_axi_wlast(hp0_wlast),
        .m_axi_wvalid(hp0_wvalid),
        .m_axi_wready(hp0_wready),

        .m_axi_bid(hp0_bid),
        .m_axi_bresp(hp0_bresp),
        .m_axi_bvalid(hp0_bvalid),
        .m_axi_bready(hp0_bready),

        .sw(sw),
        .btns(btns),
        .leds(leds),
        .irq(sdr_irq_f2p1)
    );

    /*
     * EMIO GPIO alignment preserving base DTS gpio-line-names indices:
     *   EMIO[15:0]  (JA0..7, JB0..7) : freed for AD9226 12-bit ADC bus (tied 0)
     *   EMIO[27:16] (CK_IO2..13)     : active IOBUFs
     *   EMIO[33:28] (CK_A0..5)       : freed so Bank 13 digital pads do NOT shunt Bank 35 VAUX!
     *   EMIO[50:34] (CK_IO26..42)    : active IOBUFs
     *   EMIO[51]    (CRYPTO_SDA)     : active IOBUF
     */
    wire [63:0] emio_gpio_o;
    wire [63:0] emio_gpio_tn;
    wire [11:0] emio_ck_low_i;
    wire [16:0] emio_ck_high_i;
    wire        emio_crypto_i;
    wire [63:0] emio_gpio_i = {
        12'b0,
        emio_crypto_i,
        emio_ck_high_i,
        6'b0,
        emio_ck_low_i,
        16'b0
    };

    genvar gi;
    generate
        for (gi = 0; gi < 12; gi = gi + 1) begin : gen_ck_low
            IOBUF u_iobuf_ck_low (
                .I(emio_gpio_o[16 + gi]),
                .O(emio_ck_low_i[gi]),
                .T(~emio_gpio_tn[16 + gi]),
                .IO(ck_io_low[gi])
            );
        end
        for (gi = 0; gi < 17; gi = gi + 1) begin : gen_ck_high
            IOBUF u_iobuf_ck_high (
                .I(emio_gpio_o[34 + gi]),
                .O(emio_ck_high_i[gi]),
                .T(~emio_gpio_tn[34 + gi]),
                .IO(ck_io_high[gi])
            );
        end
    endgenerate
    IOBUF u_iobuf_crypto (
        .I(emio_gpio_o[51]),
        .O(emio_crypto_i),
        .T(~emio_gpio_tn[51]),
        .IO(crypto_sda)
    );

    wire i2c0_sclo, i2c0_scltn, i2c0_scli;
    wire i2c0_sdao, i2c0_sdatn, i2c0_sdai;
    IOBUF u_iobuf_i2c0_scl (.I(i2c0_sclo), .O(i2c0_scli), .T(~i2c0_scltn), .IO(ck_scl));
    IOBUF u_iobuf_i2c0_sda (.I(i2c0_sdao), .O(i2c0_sdai), .T(~i2c0_sdatn), .IO(ck_sda));

    wire i2c1_sclo, i2c1_scltn, i2c1_scli;
    wire i2c1_sdao, i2c1_sdatn, i2c1_sdai;
    IOBUF u_iobuf_i2c1_scl (.I(i2c1_sclo), .O(i2c1_scli), .T(~i2c1_scltn), .IO(hdmi_tx_scl));
    IOBUF u_iobuf_i2c1_sda (.I(i2c1_sdao), .O(i2c1_sdai), .T(~i2c1_sdatn), .IO(hdmi_tx_sda));

    wire        spi0_sclko, spi0_sclktn, spi0_sclki;
    wire        spi0_mo,    spi0_motn,   spi0_si;
    wire        spi0_so,    spi0_stn,    spi0_mi;
    wire [2:0]  spi0_sson;
    wire        spi0_ssntn;
    wire        spi0_ss_unused;
    IOBUF u_iobuf_spi0_sck  (.I(spi0_sclko),   .O(spi0_sclki),     .T(~spi0_sclktn), .IO(ck_sck));
    IOBUF u_iobuf_spi0_mosi (.I(spi0_mo),      .O(spi0_si),        .T(~spi0_motn),   .IO(ck_mosi));
    IOBUF u_iobuf_spi0_miso (.I(spi0_so),      .O(spi0_mi),        .T(~spi0_stn),    .IO(ck_miso));
    IOBUF u_iobuf_spi0_ss0  (.I(spi0_sson[0]), .O(spi0_ss_unused), .T(~spi0_ssntn),  .IO(ck_ss));

    /*
     * Hard Zynq-7000 PS7 macro with all 325 inputs explicitly bound:
     *   - MAXIGP0 clocked by sdr_clk (FCLK1 = 65 MHz)
     *   - SAXIHP0 clocked by sdr_clk (FCLK1 = 65 MHz, 64-bit write bursts)
     *   - IRQF2P = {18'b0, sdr_irq_f2p1, 1'b0} -> IRQF2P[1] = GIC SPI 30 (ID 62)
     */
    (* keep *) PS7 ps7_i (
        .FCLKCLK(fclk_unbuf),
        .FCLKRESETN(fclk_resetn),

        // M_AXI_GP0
        .MAXIGP0ARESETN(gp0_aresetn),
        .MAXIGP0AWID(gp0_awid),
        .MAXIGP0AWADDR(gp0_awaddr),
        .MAXIGP0AWLEN(gp0_awlen),
        .MAXIGP0AWBURST(gp0_awburst),
        .MAXIGP0AWVALID(gp0_awvalid),
        .MAXIGP0WDATA(gp0_wdata),
        .MAXIGP0WSTRB(gp0_wstrb),
        .MAXIGP0WLAST(gp0_wlast),
        .MAXIGP0WVALID(gp0_wvalid),
        .MAXIGP0BREADY(gp0_bready),
        .MAXIGP0ARID(gp0_arid),
        .MAXIGP0ARADDR(gp0_araddr),
        .MAXIGP0ARLEN(gp0_arlen),
        .MAXIGP0ARBURST(gp0_arburst),
        .MAXIGP0ARVALID(gp0_arvalid),
        .MAXIGP0RREADY(gp0_rready),
        .MAXIGP0ACLK(sdr_clk),
        .MAXIGP0AWREADY(gp0_awready),
        .MAXIGP0WREADY(gp0_wready),
        .MAXIGP0BID(gp0_bid),
        .MAXIGP0BRESP(gp0_bresp),
        .MAXIGP0BVALID(gp0_bvalid),
        .MAXIGP0ARREADY(gp0_arready),
        .MAXIGP0RID(gp0_rid),
        .MAXIGP0RDATA(gp0_rdata),
        .MAXIGP0RRESP(gp0_rresp),
        .MAXIGP0RLAST(gp0_rlast),
        .MAXIGP0RVALID(gp0_rvalid),

        // S_AXI_HP0 (64-bit IQ ring DMA master -> PS DDR3 @ 0x1C00_0000)
        .SAXIHP0ACLK(sdr_clk),
        .SAXIHP0ARESETN(hp0_aresetn),
        .SAXIHP0AWID(hp0_awid),
        .SAXIHP0AWADDR(hp0_awaddr),
        .SAXIHP0AWLEN(hp0_awlen),
        .SAXIHP0AWSIZE(hp0_awsize),
        .SAXIHP0AWBURST(hp0_awburst),
        .SAXIHP0AWLOCK(hp0_awlock),
        .SAXIHP0AWCACHE(hp0_awcache),
        .SAXIHP0AWPROT(hp0_awprot),
        .SAXIHP0AWQOS(hp0_awqos),
        .SAXIHP0AWVALID(hp0_awvalid),
        .SAXIHP0AWREADY(hp0_awready),
        .SAXIHP0WID(hp0_wid),
        .SAXIHP0WDATA(hp0_wdata),
        .SAXIHP0WSTRB(hp0_wstrb),
        .SAXIHP0WLAST(hp0_wlast),
        .SAXIHP0WVALID(hp0_wvalid),
        .SAXIHP0WREADY(hp0_wready),
        .SAXIHP0BID(hp0_bid),
        .SAXIHP0BRESP(hp0_bresp),
        .SAXIHP0BVALID(hp0_bvalid),
        .SAXIHP0BREADY(hp0_bready),
        .SAXIHP0ARADDR(32'b0),
        .SAXIHP0ARBURST(2'b0),
        .SAXIHP0ARCACHE(4'b0),
        .SAXIHP0ARID(6'b0),
        .SAXIHP0ARLEN(4'b0),
        .SAXIHP0ARLOCK(2'b0),
        .SAXIHP0ARPROT(3'b0),
        .SAXIHP0ARQOS(4'b0),
        .SAXIHP0ARSIZE(2'b0),
        .SAXIHP0ARVALID(1'b0),
        .SAXIHP0RDISSUECAP1EN(1'b0),
        .SAXIHP0RREADY(1'b0),
        .SAXIHP0WRISSUECAP1EN(1'b0),

        // Explicit zero tie-offs on all remaining PS7 inputs (325/325 bound)
        .DDRARB(4'b0),
        .DMA0ACLK(1'b0),
        .DMA0DAREADY(1'b0),
        .DMA0DRLAST(1'b0),
        .DMA0DRTYPE(2'b0),
        .DMA0DRVALID(1'b0),
        .DMA1ACLK(1'b0),
        .DMA1DAREADY(1'b0),
        .DMA1DRLAST(1'b0),
        .DMA1DRTYPE(2'b0),
        .DMA1DRVALID(1'b0),
        .DMA2ACLK(1'b0),
        .DMA2DAREADY(1'b0),
        .DMA2DRLAST(1'b0),
        .DMA2DRTYPE(2'b0),
        .DMA2DRVALID(1'b0),
        .DMA3ACLK(1'b0),
        .DMA3DAREADY(1'b0),
        .DMA3DRLAST(1'b0),
        .DMA3DRTYPE(2'b0),
        .DMA3DRVALID(1'b0),
        .EMIOCAN0PHYRX(1'b0),
        .EMIOCAN1PHYRX(1'b0),
        .EMIOENET0EXTINTIN(1'b0),
        .EMIOENET0GMIICOL(1'b0),
        .EMIOENET0GMIICRS(1'b0),
        .EMIOENET0GMIIRXCLK(1'b0),
        .EMIOENET0GMIIRXD(8'b0),
        .EMIOENET0GMIIRXDV(1'b0),
        .EMIOENET0GMIIRXER(1'b0),
        .EMIOENET0GMIITXCLK(1'b0),
        .EMIOENET0MDIOI(1'b0),
        .EMIOENET1EXTINTIN(1'b0),
        .EMIOENET1GMIICOL(1'b0),
        .EMIOENET1GMIICRS(1'b0),
        .EMIOENET1GMIIRXCLK(1'b0),
        .EMIOENET1GMIIRXD(8'b0),
        .EMIOENET1GMIIRXDV(1'b0),
        .EMIOENET1GMIIRXER(1'b0),
        .EMIOENET1GMIITXCLK(1'b0),
        .EMIOENET1MDIOI(1'b0),
        .EMIOGPIOO(emio_gpio_o),
        .EMIOGPIOTN(emio_gpio_tn),
        .EMIOGPIOI(emio_gpio_i),
        .EMIOI2C0SCLO(i2c0_sclo),
        .EMIOI2C0SCLTN(i2c0_scltn),
        .EMIOI2C0SDAO(i2c0_sdao),
        .EMIOI2C0SDATN(i2c0_sdatn),
        .EMIOI2C0SCLI(i2c0_scli),
        .EMIOI2C0SDAI(i2c0_sdai),
        .EMIOI2C1SCLO(i2c1_sclo),
        .EMIOI2C1SCLTN(i2c1_scltn),
        .EMIOI2C1SDAO(i2c1_sdao),
        .EMIOI2C1SDATN(i2c1_sdatn),
        .EMIOI2C1SCLI(i2c1_scli),
        .EMIOI2C1SDAI(i2c1_sdai),
        .EMIOPJTAGTCK(1'b0),
        .EMIOPJTAGTDI(1'b0),
        .EMIOPJTAGTMS(1'b0),
        .EMIOSDIO0CDN(1'b0),
        .EMIOSDIO0CLKFB(1'b0),
        .EMIOSDIO0CMDI(1'b0),
        .EMIOSDIO0DATAI(4'b0),
        .EMIOSDIO0WP(1'b0),
        .EMIOSDIO1CDN(1'b0),
        .EMIOSDIO1CLKFB(1'b0),
        .EMIOSDIO1CMDI(1'b0),
        .EMIOSDIO1DATAI(4'b0),
        .EMIOSDIO1WP(1'b0),
        .EMIOSPI0MO(spi0_mo),
        .EMIOSPI0MOTN(spi0_motn),
        .EMIOSPI0SCLKO(spi0_sclko),
        .EMIOSPI0SCLKTN(spi0_sclktn),
        .EMIOSPI0SO(spi0_so),
        .EMIOSPI0STN(spi0_stn),
        .EMIOSPI0SSON(spi0_sson),
        .EMIOSPI0SSNTN(spi0_ssntn),
        .EMIOSPI0MI(spi0_mi),
        .EMIOSPI0SCLKI(spi0_sclki),
        .EMIOSPI0SI(spi0_si),
        .EMIOSPI0SSIN(1'b1),
        .EMIOSPI1MI(1'b0),
        .EMIOSPI1SCLKI(1'b0),
        .EMIOSPI1SI(1'b0),
        .EMIOSPI1SSIN(1'b1),
        .EMIOSRAMINTIN(1'b0),
        .EMIOTRACECLK(1'b0),
        .EMIOTTC0CLKI(3'b0),
        .EMIOTTC1CLKI(3'b0),
        .EMIOUART0CTSN(1'b0),
        .EMIOUART0DCDN(1'b0),
        .EMIOUART0DSRN(1'b0),
        .EMIOUART0RIN(1'b0),
        .EMIOUART0RX(1'b0),
        .EMIOUART1TX(ck_uart_tx),
        .EMIOUART1CTSN(1'b0),
        .EMIOUART1DCDN(1'b0),
        .EMIOUART1DSRN(1'b0),
        .EMIOUART1RIN(1'b0),
        .EMIOUART1RX(ck_uart_rx),
        .EMIOUSB0VBUSPWRFAULT(1'b0),
        .EMIOUSB1VBUSPWRFAULT(1'b0),
        .EMIOWDTCLKI(1'b0),
        .EVENTEVENTI(1'b0),
        .FCLKCLKTRIGN(4'b0),
        .FPGAIDLEN(1'b0),
        .FTMDTRACEINATID(4'b0),
        .FTMDTRACEINCLOCK(1'b0),
        .FTMDTRACEINDATA(32'b0),
        .FTMDTRACEINVALID(1'b0),
        .FTMTF2PDEBUG(32'b0),
        .FTMTF2PTRIG(4'b0),
        .FTMTP2FTRIGACK(4'b0),
        .IRQF2P({18'b0, sdr_irq_f2p1, 1'b0}),
        .MAXIGP1ACLK(1'b0),
        .MAXIGP1ARREADY(1'b0),
        .MAXIGP1AWREADY(1'b0),
        .MAXIGP1BID(12'b0),
        .MAXIGP1BRESP(2'b0),
        .MAXIGP1BVALID(1'b0),
        .MAXIGP1RDATA(32'b0),
        .MAXIGP1RID(12'b0),
        .MAXIGP1RLAST(1'b0),
        .MAXIGP1RRESP(2'b0),
        .MAXIGP1RVALID(1'b0),
        .MAXIGP1WREADY(1'b0),
        .SAXIACPACLK(1'b0),
        .SAXIACPARADDR(32'b0),
        .SAXIACPARBURST(2'b0),
        .SAXIACPARCACHE(4'b0),
        .SAXIACPARID(3'b0),
        .SAXIACPARLEN(4'b0),
        .SAXIACPARLOCK(2'b0),
        .SAXIACPARPROT(3'b0),
        .SAXIACPARQOS(4'b0),
        .SAXIACPARSIZE(2'b0),
        .SAXIACPARUSER(5'b0),
        .SAXIACPARVALID(1'b0),
        .SAXIACPAWADDR(32'b0),
        .SAXIACPAWBURST(2'b0),
        .SAXIACPAWCACHE(4'b0),
        .SAXIACPAWID(3'b0),
        .SAXIACPAWLEN(4'b0),
        .SAXIACPAWLOCK(2'b0),
        .SAXIACPAWPROT(3'b0),
        .SAXIACPAWQOS(4'b0),
        .SAXIACPAWSIZE(2'b0),
        .SAXIACPAWUSER(5'b0),
        .SAXIACPAWVALID(1'b0),
        .SAXIACPBREADY(1'b0),
        .SAXIACPRREADY(1'b0),
        .SAXIACPWDATA(64'b0),
        .SAXIACPWID(3'b0),
        .SAXIACPWLAST(1'b0),
        .SAXIACPWSTRB(8'b0),
        .SAXIACPWVALID(1'b0),
        .SAXIGP0ACLK(1'b0),
        .SAXIGP0ARADDR(32'b0),
        .SAXIGP0ARBURST(2'b0),
        .SAXIGP0ARCACHE(4'b0),
        .SAXIGP0ARID(6'b0),
        .SAXIGP0ARLEN(4'b0),
        .SAXIGP0ARLOCK(2'b0),
        .SAXIGP0ARPROT(3'b0),
        .SAXIGP0ARQOS(4'b0),
        .SAXIGP0ARSIZE(2'b0),
        .SAXIGP0ARVALID(1'b0),
        .SAXIGP0AWADDR(32'b0),
        .SAXIGP0AWBURST(2'b0),
        .SAXIGP0AWCACHE(4'b0),
        .SAXIGP0AWID(6'b0),
        .SAXIGP0AWLEN(4'b0),
        .SAXIGP0AWLOCK(2'b0),
        .SAXIGP0AWPROT(3'b0),
        .SAXIGP0AWQOS(4'b0),
        .SAXIGP0AWSIZE(2'b0),
        .SAXIGP0AWVALID(1'b0),
        .SAXIGP0BREADY(1'b0),
        .SAXIGP0RREADY(1'b0),
        .SAXIGP0WDATA(32'b0),
        .SAXIGP0WID(6'b0),
        .SAXIGP0WLAST(1'b0),
        .SAXIGP0WSTRB(4'b0),
        .SAXIGP0WVALID(1'b0),
        .SAXIGP1ACLK(1'b0),
        .SAXIGP1ARADDR(32'b0),
        .SAXIGP1ARBURST(2'b0),
        .SAXIGP1ARCACHE(4'b0),
        .SAXIGP1ARID(6'b0),
        .SAXIGP1ARLEN(4'b0),
        .SAXIGP1ARLOCK(2'b0),
        .SAXIGP1ARPROT(3'b0),
        .SAXIGP1ARQOS(4'b0),
        .SAXIGP1ARSIZE(2'b0),
        .SAXIGP1ARVALID(1'b0),
        .SAXIGP1AWADDR(32'b0),
        .SAXIGP1AWBURST(2'b0),
        .SAXIGP1AWCACHE(4'b0),
        .SAXIGP1AWID(6'b0),
        .SAXIGP1AWLEN(4'b0),
        .SAXIGP1AWLOCK(2'b0),
        .SAXIGP1AWPROT(3'b0),
        .SAXIGP1AWQOS(4'b0),
        .SAXIGP1AWSIZE(2'b0),
        .SAXIGP1AWVALID(1'b0),
        .SAXIGP1BREADY(1'b0),
        .SAXIGP1RREADY(1'b0),
        .SAXIGP1WDATA(32'b0),
        .SAXIGP1WID(6'b0),
        .SAXIGP1WLAST(1'b0),
        .SAXIGP1WSTRB(4'b0),
        .SAXIGP1WVALID(1'b0),
        .SAXIHP1ACLK(1'b0),
        .SAXIHP1ARADDR(32'b0),
        .SAXIHP1ARBURST(2'b0),
        .SAXIHP1ARCACHE(4'b0),
        .SAXIHP1ARID(6'b0),
        .SAXIHP1ARLEN(4'b0),
        .SAXIHP1ARLOCK(2'b0),
        .SAXIHP1ARPROT(3'b0),
        .SAXIHP1ARQOS(4'b0),
        .SAXIHP1ARSIZE(2'b0),
        .SAXIHP1ARVALID(1'b0),
        .SAXIHP1AWADDR(32'b0),
        .SAXIHP1AWBURST(2'b0),
        .SAXIHP1AWCACHE(4'b0),
        .SAXIHP1AWID(6'b0),
        .SAXIHP1AWLEN(4'b0),
        .SAXIHP1AWLOCK(2'b0),
        .SAXIHP1AWPROT(3'b0),
        .SAXIHP1AWQOS(4'b0),
        .SAXIHP1AWSIZE(2'b0),
        .SAXIHP1AWVALID(1'b0),
        .SAXIHP1BREADY(1'b0),
        .SAXIHP1RDISSUECAP1EN(1'b0),
        .SAXIHP1RREADY(1'b0),
        .SAXIHP1WDATA(64'b0),
        .SAXIHP1WID(6'b0),
        .SAXIHP1WLAST(1'b0),
        .SAXIHP1WRISSUECAP1EN(1'b0),
        .SAXIHP1WSTRB(8'b0),
        .SAXIHP1WVALID(1'b0),
        .SAXIHP2ACLK(1'b0),
        .SAXIHP2ARADDR(32'b0),
        .SAXIHP2ARBURST(2'b0),
        .SAXIHP2ARCACHE(4'b0),
        .SAXIHP2ARID(6'b0),
        .SAXIHP2ARLEN(4'b0),
        .SAXIHP2ARLOCK(2'b0),
        .SAXIHP2ARPROT(3'b0),
        .SAXIHP2ARQOS(4'b0),
        .SAXIHP2ARSIZE(2'b0),
        .SAXIHP2ARVALID(1'b0),
        .SAXIHP2AWADDR(32'b0),
        .SAXIHP2AWBURST(2'b0),
        .SAXIHP2AWCACHE(4'b0),
        .SAXIHP2AWID(6'b0),
        .SAXIHP2AWLEN(4'b0),
        .SAXIHP2AWLOCK(2'b0),
        .SAXIHP2AWPROT(3'b0),
        .SAXIHP2AWQOS(4'b0),
        .SAXIHP2AWSIZE(2'b0),
        .SAXIHP2AWVALID(1'b0),
        .SAXIHP2BREADY(1'b0),
        .SAXIHP2RDISSUECAP1EN(1'b0),
        .SAXIHP2RREADY(1'b0),
        .SAXIHP2WDATA(64'b0),
        .SAXIHP2WID(6'b0),
        .SAXIHP2WLAST(1'b0),
        .SAXIHP2WRISSUECAP1EN(1'b0),
        .SAXIHP2WSTRB(8'b0),
        .SAXIHP2WVALID(1'b0),
        .SAXIHP3ACLK(1'b0),
        .SAXIHP3ARADDR(32'b0),
        .SAXIHP3ARBURST(2'b0),
        .SAXIHP3ARCACHE(4'b0),
        .SAXIHP3ARID(6'b0),
        .SAXIHP3ARLEN(4'b0),
        .SAXIHP3ARLOCK(2'b0),
        .SAXIHP3ARPROT(3'b0),
        .SAXIHP3ARQOS(4'b0),
        .SAXIHP3ARSIZE(2'b0),
        .SAXIHP3ARVALID(1'b0),
        .SAXIHP3AWADDR(32'b0),
        .SAXIHP3AWBURST(2'b0),
        .SAXIHP3AWCACHE(4'b0),
        .SAXIHP3AWID(6'b0),
        .SAXIHP3AWLEN(4'b0),
        .SAXIHP3AWLOCK(2'b0),
        .SAXIHP3AWPROT(3'b0),
        .SAXIHP3AWQOS(4'b0),
        .SAXIHP3AWSIZE(2'b0),
        .SAXIHP3AWVALID(1'b0),
        .SAXIHP3BREADY(1'b0),
        .SAXIHP3RDISSUECAP1EN(1'b0),
        .SAXIHP3RREADY(1'b0),
        .SAXIHP3WDATA(64'b0),
        .SAXIHP3WID(6'b0),
        .SAXIHP3WLAST(1'b0),
        .SAXIHP3WRISSUECAP1EN(1'b0),
        .SAXIHP3WSTRB(8'b0),
        .SAXIHP3WVALID(1'b0)
    );
endmodule

`default_nettype wire
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/fpga/pynq-z1-axi-led-fpga_1.0.bb"
SUMMARY = "OpenXC7 RTL synthesis and deterministic zynq-fpga firmware for PYNQ-Z1"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"
COMPATIBLE_MACHINE = "^pynq-z1$"
PACKAGE_ARCH = "${MACHINE_ARCH}"
INHIBIT_DEFAULT_DEPS = "1"

python () {
    if d.getVar("BUILD_ARCH") != "x86_64":
        raise bb.parse.SkipRecipe("Pinned OpenXC7 Linux x86_64 binary archives require an x86_64 build host")
}

SRC_URI = " \
    https://github.com/FPGAwars/tools-openxc7/releases/download/2026-09-24/apio-openxc7-linux-x86-64-20260924.tgz;name=openxc7;subdir=tools/openxc7 \
    https://github.com/FPGAwars/tools-openxc7/releases/download/2026-09-24/apio-xilinx-chipdb-xc7z020clg400-20260924.bin.tgz;name=chipdb;subdir=tools/chipdb \
    https://github.com/FPGAwars/tools-oss-cad-suite/releases/download/2026-09-15/apio-oss-cad-suite-linux-x86-64-20260915.tgz;name=osscad;subdir=tools/oss-cad-suite \
    file://axi_led_ctrl.v;subdir=rtl \
    file://main.v;subdir=rtl \
    file://pynq-z1.xdc;subdir=rtl \
    file://axi_led_ctrl_tb.v;subdir=rtl \
    file://bit2zynqbin.py;subdir=rtl \
"
SRC_URI[openxc7.sha256sum] = "45849f8d282cc0220f8f0ba39c43a11236b4ea3aceb75575cdc2ac75b165393e"
SRC_URI[chipdb.sha256sum] = "cbe3cf3a4e26a6d4911c6b88468eccb1bb75d4e0e8a7059edcc578b9be95357b"
SRC_URI[osscad.sha256sum] = "538eb0636adea1682bdf1b3e709e2fc5e41deb7595c742f86b43137a55fbcb6d"

S = "${WORKDIR}/rtl"
B = "${WORKDIR}/build"
SOURCE_DATE_EPOCH = "${SOURCE_DATE_EPOCH_FALLBACK}"

inherit deploy

PYNQ_AXI_LED_CHIPDB_SHA256 = "36fdf6659c87fa0e5958e1f417181fc3658440d51fd60f4b43b094a86c0b9492"
PYNQ_AXI_LED_RAW_SHA256 = "eba75a0157a66a9910c8370927650d7644b39163fa75f43a66aadfd124c5d2f3"
PYNQ_AXI_LED_BIN_SHA256 = "2c0bf2017e9a30b2759c961863caf1a9ffc3c1062459ddbf8fd01bf5befa4457"

do_compile[dirs] = "${B}"
do_compile() {
    OPENXC7_DIR=$(dirname "$(dirname "$(find "${WORKDIR}/tools/openxc7" -path '*/bin/nextpnr-xilinx' | head -n 1)")")
    OSSCAD_DIR=$(dirname "$(dirname "$(find "${WORKDIR}/tools/oss-cad-suite" -path '*/bin/yosys' | head -n 1)")")
    CHIPDB_FILE=$(find "${WORKDIR}/tools/chipdb" -name 'xc7z020clg400.bin' | head -n 1)

    test -x "${OPENXC7_DIR}/bin/nextpnr-xilinx" || bbfatal "nextpnr-xilinx not found in unpacked openxc7"
    test -x "${OSSCAD_DIR}/bin/yosys" || bbfatal "yosys not found in unpacked oss-cad-suite"
    test -r "${CHIPDB_FILE}" || bbfatal "xc7z020clg400.bin not found in unpacked chipdb"
    echo "${PYNQ_AXI_LED_CHIPDB_SHA256}  ${CHIPDB_FILE}" | sha256sum -c -

    "${OSSCAD_DIR}/bin/iverilog" -g2012 -o "${B}/axi_led_ctrl_tb.out" \
        "${S}/axi_led_ctrl.v" "${S}/axi_led_ctrl_tb.v"
    "${OSSCAD_DIR}/bin/vvp" "${B}/axi_led_ctrl_tb.out"

    (
        cd "${S}"
        "${OSSCAD_DIR}/bin/yosys" \
            -p "synth_xilinx -arch xc7 -top main ; write_json ${B}/hardware.raw.json" \
            -q -DSYNTHESIZE axi_led_ctrl.v main.v
    )
    PYTHONDONTWRITEBYTECODE=1 python3 - "${B}/hardware.raw.json" "${B}/hardware.json" <<'PY'
import json, sys
def strip_src(obj):
    if isinstance(obj, dict):
        return {k: strip_src(v) for k, v in obj.items() if k != "src"}
    if isinstance(obj, list):
        return [strip_src(x) for x in obj]
    return obj
with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = strip_src(json.load(f))
with open(sys.argv[2], "w", encoding="utf-8") as f:
    json.dump(data, f)
PY
    rm -f "${B}/hardware.raw.json"

    "${OPENXC7_DIR}/bin/nextpnr-xilinx" \
        --seed 1 \
        --chipdb "${CHIPDB_FILE}" \
        --xdc "${S}/pynq-z1.xdc" \
        --json "${B}/hardware.json" \
        --fasm "${B}/hardware.fasm" \
        --report "${B}/hardware.pnr" \
        -q --freq 100
    "${OPENXC7_DIR}/bin/fasm2frames" \
        --part xc7z020clg400-1 \
        --db-root "${OPENXC7_DIR}/share/nextpnr/external/prjxray-db/zynq7" \
        "${B}/hardware.fasm" > "${B}/hardware.frames"
    "${OPENXC7_DIR}/bin/xc7frames2bit" \
        --part_file "${OPENXC7_DIR}/share/nextpnr/external/prjxray-db/zynq7/xc7z020clg400-1/part.yaml" \
        --part_name xc7z020clg400-1 \
        --frm_file "${B}/hardware.frames" \
        --output_file "${B}/hardware.bit"

    PYTHONDONTWRITEBYTECODE=1 python3 "${S}/bit2zynqbin.py" \
        "${B}/hardware.bit" \
        "${B}/pynq-z1-axi-led.bin" \
        "${PYNQ_AXI_LED_RAW_SHA256}" \
        "${PYNQ_AXI_LED_BIN_SHA256}"
}

do_install() {
    install -Dm 0644 ${B}/pynq-z1-axi-led.bin \
        ${D}${nonarch_base_libdir}/firmware/pynq-z1-axi-led.bin
}

do_deploy() {
    install -Dm 0644 ${B}/hardware.bit ${DEPLOYDIR}/pynq-z1-axi-led/fpga.bit
    install -Dm 0644 ${B}/hardware.pnr ${DEPLOYDIR}/pynq-z1-axi-led/hardware.pnr
}
addtask deploy after do_compile before do_build

FILES:${PN} = "${nonarch_base_libdir}/firmware/pynq-z1-axi-led.bin"
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/fpga/pynq-z1-sdr-fpga_1.0.bb"
SUMMARY = "OpenXC7 DIY SDR RTL synthesis and deterministic zynq-fpga firmware for PYNQ-Z1"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"
COMPATIBLE_MACHINE = "^pynq-z1$"
PACKAGE_ARCH = "${MACHINE_ARCH}"
INHIBIT_DEFAULT_DEPS = "1"

python () {
    if d.getVar("BUILD_ARCH") != "x86_64":
        raise bb.parse.SkipRecipe("Pinned OpenXC7 Linux x86_64 binary archives require an x86_64 build host")
}

SRC_URI = " \
    https://github.com/FPGAwars/tools-openxc7/releases/download/2026-09-24/apio-openxc7-linux-x86-64-20260924.tgz;name=openxc7;subdir=tools/openxc7 \
    https://github.com/FPGAwars/tools-openxc7/releases/download/2026-09-24/apio-xilinx-chipdb-xc7z020clg400-20260924.bin.tgz;name=chipdb;subdir=tools/chipdb \
    https://github.com/FPGAwars/tools-oss-cad-suite/releases/download/2026-09-15/apio-oss-cad-suite-linux-x86-64-20260915.tgz;name=osscad;subdir=tools/oss-cad-suite \
    file://sdr_axi_ring.v;subdir=rtl \
    file://sdr_main.v;subdir=rtl \
    file://pynq-z1-sdr.xdc;subdir=rtl \
    file://sdr_axi_ring_tb.v;subdir=rtl \
    file://enable_xadc_vaux_frames.py;subdir=rtl \
    file://bit2zynqbin.py;subdir=rtl \
"
SRC_URI[openxc7.sha256sum] = "45849f8d282cc0220f8f0ba39c43a11236b4ea3aceb75575cdc2ac75b165393e"
SRC_URI[chipdb.sha256sum] = "cbe3cf3a4e26a6d4911c6b88468eccb1bb75d4e0e8a7059edcc578b9be95357b"
SRC_URI[osscad.sha256sum] = "538eb0636adea1682bdf1b3e709e2fc5e41deb7595c742f86b43137a55fbcb6d"

S = "${WORKDIR}/rtl"
B = "${WORKDIR}/build"
SOURCE_DATE_EPOCH = "${SOURCE_DATE_EPOCH_FALLBACK}"

inherit deploy

PYNQ_SDR_CHIPDB_SHA256 = "36fdf6659c87fa0e5958e1f417181fc3658440d51fd60f4b43b094a86c0b9492"
PYNQ_SDR_RAW_SHA256 = "0b010c8b8ccaecfd97c3f39c457a3b848557cf00c75ea00c1b400e1b8edf1260"
PYNQ_SDR_BIN_SHA256 = "bfa993bd6f5f2603e76af2cc65845e651aabaa5534aa395e62c6e09089317bc1"

do_compile[dirs] = "${B}"
do_compile() {
    OPENXC7_DIR=$(dirname "$(dirname "$(find "${WORKDIR}/tools/openxc7" -path '*/bin/nextpnr-xilinx' | head -n 1)")")
    OSSCAD_DIR=$(dirname "$(dirname "$(find "${WORKDIR}/tools/oss-cad-suite" -path '*/bin/yosys' | head -n 1)")")
    CHIPDB_FILE=$(find "${WORKDIR}/tools/chipdb" -name 'xc7z020clg400.bin' | head -n 1)

    test -x "${OPENXC7_DIR}/bin/nextpnr-xilinx" || bbfatal "nextpnr-xilinx not found in unpacked openxc7"
    test -x "${OSSCAD_DIR}/bin/yosys" || bbfatal "yosys not found in unpacked oss-cad-suite"
    test -r "${CHIPDB_FILE}" || bbfatal "xc7z020clg400.bin not found in unpacked chipdb"
    echo "${PYNQ_SDR_CHIPDB_SHA256}  ${CHIPDB_FILE}" | sha256sum -c -

    "${OSSCAD_DIR}/bin/iverilog" -g2012 -o "${B}/sdr_axi_ring_tb.out" \
        "${S}/sdr_axi_ring.v" "${S}/sdr_axi_ring_tb.v"
    "${OSSCAD_DIR}/bin/vvp" "${B}/sdr_axi_ring_tb.out"

    (
        cd "${S}"
        "${OSSCAD_DIR}/bin/yosys" \
            -p "synth_xilinx -arch xc7 -top sdr_main ; write_json ${B}/hardware.raw.json" \
            -q -DSYNTHESIZE sdr_axi_ring.v sdr_main.v
    )
    PYTHONDONTWRITEBYTECODE=1 python3 - "${B}/hardware.raw.json" "${B}/hardware.json" <<'PY'
import json, sys
def strip_src(obj):
    if isinstance(obj, dict):
        return {k: strip_src(v) for k, v in obj.items() if k != "src"}
    if isinstance(obj, list):
        return [strip_src(x) for x in obj]
    return obj
with open(sys.argv[1], "r", encoding="utf-8") as f:
    data = strip_src(json.load(f))
with open(sys.argv[2], "w", encoding="utf-8") as f:
    json.dump(data, f)
PY
    rm -f "${B}/hardware.raw.json"

    "${OPENXC7_DIR}/bin/nextpnr-xilinx" \
        --seed 2 \
        --chipdb "${CHIPDB_FILE}" \
        --xdc "${S}/pynq-z1-sdr.xdc" \
        --json "${B}/hardware.json" \
        --fasm "${B}/hardware.fasm" \
        --report "${B}/hardware.pnr" \
        -q --freq 75
    "${OPENXC7_DIR}/bin/fasm2frames" \
        --part xc7z020clg400-1 \
        --db-root "${OPENXC7_DIR}/share/nextpnr/external/prjxray-db/zynq7" \
        "${B}/hardware.fasm" > "${B}/hardware.raw.frames"
    PYTHONDONTWRITEBYTECODE=1 python3 "${S}/enable_xadc_vaux_frames.py" \
        "${B}/hardware.raw.frames" "${B}/hardware.frames"
    rm -f "${B}/hardware.raw.frames"
    "${OPENXC7_DIR}/bin/xc7frames2bit" \
        --part_file "${OPENXC7_DIR}/share/nextpnr/external/prjxray-db/zynq7/xc7z020clg400-1/part.yaml" \
        --part_name xc7z020clg400-1 \
        --frm_file "${B}/hardware.frames" \
        --output_file "${B}/hardware.bit"

    PYTHONDONTWRITEBYTECODE=1 python3 "${S}/bit2zynqbin.py" \
        "${B}/hardware.bit" \
        "${B}/pynq-z1-sdr.bin" \
        "${PYNQ_SDR_RAW_SHA256}" \
        "${PYNQ_SDR_BIN_SHA256}"
}

do_install() {
    install -Dm 0644 ${B}/pynq-z1-sdr.bin \
        ${D}${nonarch_base_libdir}/firmware/pynq-z1-sdr.bin
}

do_deploy() {
    install -Dm 0644 ${B}/hardware.bit ${DEPLOYDIR}/pynq-z1-sdr/fpga.bit
    install -Dm 0644 ${B}/hardware.pnr ${DEPLOYDIR}/pynq-z1-sdr/hardware.pnr
}
addtask deploy after do_compile before do_build

FILES:${PN} = "${nonarch_base_libdir}/firmware/pynq-z1-sdr.bin"
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/images/files/image-signed.its"
/dts-v1/;

/ {
    description = "Signed PYNQ-Z1 mainline kernel FIT";
    #address-cells = <1>;

    images {
        kernel-0 {
            description = "Linux zImage";
            data = /incbin/("zImage");
            type = "kernel";
            arch = "arm";
            os = "linux";
            compression = "none";
            load = <0x00080000>;
            entry = <0x00080000>;
            hash-0 { algo = "sha256"; };
        };
        fdt-0 {
            description = "PYNQ-Z1 Slot A PS device tree";
            data = /incbin/("system-slota.dtb");
            type = "flat_dt";
            arch = "arm";
            compression = "none";
            hash-0 { algo = "sha256"; };
        };
        fdt-b-0 {
            description = "PYNQ-Z1 Slot B PS device tree";
            data = /incbin/("system-slotb.dtb");
            type = "flat_dt";
            arch = "arm";
            compression = "none";
            hash-0 { algo = "sha256"; };
        };
        fdt-axi-0 {
            description = "OpenXC7 M_AXI_GP0 peripheral DT overlay";
            data = /incbin/("pl-axi-ext.dtbo");
            type = "flat_dt";
            arch = "arm";
            compression = "none";
            hash-0 { algo = "sha256"; };
        };
    };
    configurations {
        default = "conf-1";
        conf-1 {
            description = "Signed Slot A PS-only boot configuration";
            kernel = "kernel-0";
            fdt = "fdt-0";
            signature-0 {
                algo = "sha256,rsa2048";
                key-name-hint = "pynq-fit";
                sign-images = "fdt", "kernel";
            };
        };
        conf-b {
            description = "Signed Slot B PS-only boot configuration";
            kernel = "kernel-0";
            fdt = "fdt-b-0";
            signature-0 {
                algo = "sha256,rsa2048";
                key-name-hint = "pynq-fit";
                sign-images = "fdt", "kernel";
            };
        };
        conf-axi {
            description = "Signed Slot A + OpenXC7 M_AXI_GP0 boot configuration";
            kernel = "kernel-0";
            fdt = "fdt-0", "fdt-axi-0";
            signature-0 {
                algo = "sha256,rsa2048";
                key-name-hint = "pynq-fit";
                sign-images = "fdt", "kernel";
            };
        };
    };
};
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/images/files/image.its"
/dts-v1/;

/ {
    description = "Experimental PYNQ-Z1 mainline kernel";
    #address-cells = <1>;

    images {
        kernel-0 {
            description = "Linux zImage";
            data = /incbin/("zImage");
            type = "kernel";
            arch = "arm";
            os = "linux";
            compression = "none";
            load = <0x00080000>;
            entry = <0x00080000>;
            hash-0 { algo = "sha256"; };
        };
        fdt-0 {
            description = "Experimental PYNQ-Z1 source device tree";
            data = /incbin/("system.dtb");
            type = "flat_dt";
            arch = "arm";
            compression = "none";
            hash-0 { algo = "sha256"; };
        };
        fdt-axi-0 {
            description = "OpenXC7 M_AXI_GP0 peripheral DT overlay";
            data = /incbin/("pl-axi-ext.dtbo");
            type = "flat_dt";
            arch = "arm";
            compression = "none";
            hash-0 { algo = "sha256"; };
        };
    };
    configurations {
        default = "conf-1";
        conf-1 {
            description = "PS-only boot configuration";
            kernel = "kernel-0";
            fdt = "fdt-0";
        };
        conf-axi {
            description = "PS + OpenXC7 M_AXI_GP0 boot configuration";
            kernel = "kernel-0";
            fdt = "fdt-0", "fdt-axi-0";
        };
    };
};
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/images/pynq-z1-fit-lab_1.0.bb"
SUMMARY = "Experimental FIT image for PYNQ-Z1"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"
COMPATIBLE_MACHINE = "^pynq-z1$"
PACKAGE_ARCH = "${MACHINE_ARCH}"

SRC_URI = "file://image.its"
S = "${WORKDIR}"
B = "${WORKDIR}/build"

DEPENDS = "u-boot-mkimage-native dtc-native"
inherit deploy

do_compile[depends] += "virtual/kernel:do_deploy pynq-z1-linux-dtb:do_deploy"
do_compile() {
    install -m 0644 ${DEPLOY_DIR_IMAGE}/zImage ${B}/zImage
    install -m 0644 ${DEPLOY_DIR_IMAGE}/devicetree/zynq-pynq-z1-ps-draft.dtb ${B}/system.dtb
    install -m 0644 ${DEPLOY_DIR_IMAGE}/devicetree/zynq-pynq-z1-axi-led-ext.dtbo ${B}/pl-axi-ext.dtbo
    install -m 0644 ${DEPLOY_DIR_IMAGE}/devicetree/zynq-pynq-z1-axi-led.dtbo ${B}/pl-axi-runtime.dtbo
    install -m 0644 ${WORKDIR}/image.its ${B}/image.its
    cd ${B}
    fdtoverlay -i system.dtb -o verify-axi-ext.dtb pl-axi-ext.dtbo
    fdtoverlay -i system.dtb -o verify-axi-runtime.dtb pl-axi-runtime.dtbo
    mkimage -f image.its image.ub
}

do_deploy() {
    install -Dm 0644 ${B}/image.ub ${DEPLOYDIR}/pynq-z1-fit-lab/image.ub
}
addtask deploy after do_compile before do_build
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/images/pynq-z1-fit-signed_1.0.bb"
SUMMARY = "RSA-2048 signed FIT image for PYNQ-Z1 Verified Boot release profile"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"
COMPATIBLE_MACHINE = "^pynq-z1$"
PACKAGE_ARCH = "${MACHINE_ARCH}"

SRC_URI = "file://image-signed.its"
S = "${WORKDIR}"
B = "${WORKDIR}/build"

DEPENDS = "u-boot-mkimage-native dtc-native openssl-native pynq-fit-keys-native"
inherit deploy

do_compile[depends] += "virtual/kernel:do_deploy pynq-z1-linux-dtb:do_deploy"
do_compile() {
    install -m 0644 ${DEPLOY_DIR_IMAGE}/zImage ${B}/zImage
    install -m 0644 ${DEPLOY_DIR_IMAGE}/devicetree/zynq-pynq-z1-ps-slota.dtb ${B}/system-slota.dtb
    install -m 0644 ${DEPLOY_DIR_IMAGE}/devicetree/zynq-pynq-z1-ps-slotb.dtb ${B}/system-slotb.dtb
    install -m 0644 ${DEPLOY_DIR_IMAGE}/devicetree/zynq-pynq-z1-axi-led-ext.dtbo ${B}/pl-axi-ext.dtbo
    install -m 0644 ${WORKDIR}/image-signed.its ${B}/image-signed.its
    cd ${B}
    fdtoverlay -i system-slota.dtb -o verify-axi-ext.dtb pl-axi-ext.dtbo
    mkimage -f image-signed.its -k "${STAGING_DATADIR_NATIVE}/pynq-fit-keys" -r image.ub
    fdtget -t bx image.ub /configurations/conf-1/signature-0 value | grep -q '[0-9a-f]' || \
        bbfatal "conf-1 RSA-2048 signature value missing in signed image.ub"
    fdtget -t bx image.ub /configurations/conf-b/signature-0 value | grep -q '[0-9a-f]' || \
        bbfatal "conf-b RSA-2048 signature value missing in signed image.ub"
    fdtget -t bx image.ub /configurations/conf-axi/signature-0 value | grep -q '[0-9a-f]' || \
        bbfatal "conf-axi RSA-2048 signature value missing in signed image.ub"
}

do_deploy() {
    install -Dm 0644 ${B}/image.ub ${DEPLOYDIR}/pynq-z1-fit-signed/image.ub
}
addtask deploy after do_compile before do_build
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/keys/pynq-fit-keys-native_1.0.bb"
SUMMARY = "Build-local RSA-2048 signing keypair and public-key DTSI for PYNQ-Z1 Verified Boot"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

inherit native

DEPENDS = "openssl-native u-boot-mkimage-native dtc-native"
S = "${WORKDIR}"
B = "${WORKDIR}/build"

PYNQ_FIT_KEY_DIR ?= ""
do_compile[file-checksums] += "${@'${PYNQ_FIT_KEY_DIR}/pynq-fit.key:True ${PYNQ_FIT_KEY_DIR}/pynq-fit.crt:True' if d.getVar('PYNQ_FIT_KEY_DIR') else ''}"

do_compile[dirs] = "${B}"
do_compile() {
    if [ -n "${PYNQ_FIT_KEY_DIR}" ]; then
        test -r "${PYNQ_FIT_KEY_DIR}/pynq-fit.key" || \
            bbfatal "Missing ${PYNQ_FIT_KEY_DIR}/pynq-fit.key"
        test -r "${PYNQ_FIT_KEY_DIR}/pynq-fit.crt" || \
            bbfatal "Missing ${PYNQ_FIT_KEY_DIR}/pynq-fit.crt"
        install -m 0600 "${PYNQ_FIT_KEY_DIR}/pynq-fit.key" "${B}/pynq-fit.key"
        install -m 0644 "${PYNQ_FIT_KEY_DIR}/pynq-fit.crt" "${B}/pynq-fit.crt"
    else
        openssl genpkey -algorithm RSA \
            -pkeyopt rsa_keygen_bits:2048 \
            -pkeyopt rsa_keygen_pubexp:65537 \
            -out "${B}/pynq-fit.key"
        chmod 0600 "${B}/pynq-fit.key"
        openssl req -batch -new -x509 \
            -key "${B}/pynq-fit.key" \
            -out "${B}/pynq-fit.crt" \
            -days 3650 \
            -subj "/CN=PYNQ-Z1 Local Build FIT Key/"
    fi

    printf '/dts-v1/;\n/ {\n};\n' | dtc -I dts -O dtb -o "${B}/pubkey.dtb"
    printf 'dummy' > "${B}/dummy.bin"
    printf '/dts-v1/;\n/ { model = "dummy"; };\n' | dtc -I dts -O dtb -o "${B}/dummy.dtb"
    cat > "${B}/probe.its" <<'ITS_EOF'
/dts-v1/;
/ {
    description = "Key extraction probe";
    #address-cells = <1>;
    images {
        kernel-0 {
            data = /incbin/("dummy.bin");
            type = "kernel";
            arch = "arm";
            os = "linux";
            compression = "none";
            load = <0x00080000>;
            entry = <0x00080000>;
            hash-0 { algo = "sha256"; };
        };
        fdt-0 {
            data = /incbin/("dummy.dtb");
            type = "flat_dt";
            arch = "arm";
            compression = "none";
            hash-0 { algo = "sha256"; };
        };
    };
    configurations {
        default = "conf-1";
        conf-1 {
            kernel = "kernel-0";
            fdt = "fdt-0";
            signature-0 {
                algo = "sha256,rsa2048";
                key-name-hint = "pynq-fit";
                sign-images = "fdt", "kernel";
            };
        };
    };
};
ITS_EOF
    (cd "${B}" && mkimage -f probe.its -K pubkey.dtb -k "${B}" -r probe.itb >/dev/null)
    test "$(fdtget "${B}/pubkey.dtb" /signature/key-pynq-fit required)" = "conf" || \
        bbfatal "Generated pubkey.dtb missing required = conf"
    dtc -I dtb -O dts "${B}/pubkey.dtb" | sed '/^\/dts-v1\/;/d' > "${B}/pubkey.dtsi"
}

do_install() {
    install -d -m 0700 "${D}${datadir}/pynq-fit-keys"
    install -m 0600 "${B}/pynq-fit.key" "${D}${datadir}/pynq-fit-keys/pynq-fit.key"
    install -m 0644 "${B}/pynq-fit.crt" "${D}${datadir}/pynq-fit-keys/pynq-fit.crt"
    install -m 0644 "${B}/pubkey.dtsi" "${D}${datadir}/pynq-fit-keys/pubkey.dtsi"
}
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/u-boot/files/gen_ps7_init_pynq_z1.py"
#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""
Open-source Zynq-7000 PS7 + 16-bit DDR3-1066 initializer generator for PYNQ-Z1.

Synthesizes U-Boot SPL's `ps7_init_gpl.c` directly from:
  - AMD/Xilinx UG585 Zynq-7000 SoC Technical Reference Manual (Ch. 2, 10, 25,
    and Appendix B SLCR / DDRC / DDRIOB / UART / GPIO register definitions);
  - JEDEC JESD79-3F DDR3-1066F timing parameters for Micron MT41K256M16 /
    MT41J256M16 RE-125 (256 Meg x 16 = 512 MiB, 15 row / 10 col / 3 bank bits);
  - Digilent PYNQ-Z1 schematic MIO pinout, 50 MHz PS_CLK crystal, and PCB +
    XC7Z020-CLG400 package flight-time delays.

No Vivado, HSI, or XSCT installation or pre-generated C tables are used.
"""

from __future__ import annotations

import argparse
import math
import sys

# AMD UG585 Table 25-6: PLL loop filter (PLL_CP, PLL_RES, LOCK_CNT) by FBDIV
UG585_PLL_TABLE = {
    20: (2, 12, 500),  # 0x001F42C0 (IO PLL:  50 MHz * 20 = 1000 MHz)
    21: (2, 12, 475),  # 0x001DB2C0 (DDR PLL: 50 MHz * 21 = 1050 MHz)
    26: (2, 12, 375),  # 0x001772C0 (ARM PLL: 50 MHz * 26 = 1300 MHz)
}

PYNQ_Z1_SPEC = {
    "ps_clk_mhz": 50.0,
    "arm_pll_fbdiv": 26,   # 1300 MHz -> CPU 650 MHz (divisor 2, 6:2:1)
    "ddr_pll_fbdiv": 21,   # 1050 MHz -> DDR 3x=525 MHz (div 2), 2x=350 MHz (div 3)
    "io_pll_fbdiv": 20,    # 1000 MHz
    "cpu_div": 2,
    "ddr_3x_div": 2,
    "ddr_2x_div": 3,
    "dci_div0": 52,        # 1050 / (52 * 2) = 10.096 MHz
    "dci_div1": 2,
    "gem0_div0": 8,        # 1000 / (8 * 1) = 125 MHz RGMII
    "gem0_div1": 1,
    "lqspi_div": 5,        # 1000 / 5 = 200 MHz
    "sdio_div": 20,        # 1000 / 20 = 50 MHz
    "uart_div": 10,        # 1000 / 10 = 100 MHz
    "pcap_div": 5,         # 1000 / 5 = 200 MHz
    # PYNQ-Z1 PL fabric clocks FCLK0..3: 100, 142.86, 200, 166.67 MHz
    "fclk_divs": [(5, 2), (7, 1), (5, 1), (3, 2)],
    "uart0_baud": 115200,
    "uart0_bdiv": 6,       # 100 MHz / (124 * (6 + 1)) = 115207.37 Bd (+0.006%)
    # DDR3-1066F (MT41J256M16 RE-125 / MT41K256M16, 4 Gb = 256M x 16)
    "ddr": {
        "bus_width_bits": 16,
        "row_bits": 15,
        "col_bits": 10,
        "bank_bits": 3,
        "cl": 7,
        "cwl": 6,
        "bl": 8,
        "t_rcd_ck": 7,
        "t_rp_ck": 7,
        "t_rc_ns": 48.91,
        "t_ras_min_ns": 35.0,
        "t_faw_ns": 40.0,
        "t_rfc_ns": 300.0,
        "t_rrd_ns": 10.0,
        "t_wr_ns": 15.0,
        "t_refi_ns": 7800.0,
        "t_zqcs_interval_ns": 100_000_000.0,
        "t_rst_ns": 200_000.0,
        "t_cke_pre_ns": 700_000.0,
        # Digilent PYNQ-Z1 PCB trace lengths (mm) & XC7Z020-CLG400 package delays (ps)
        "ps_per_mm": 160.0 / 25.4,
        "clk_pcb_mm": [25.8, 25.8, 0.0, 0.0],
        "clk_pkg_ps": [80.4535, 80.4535, 80.4535, 80.4535],
        "dqs_pcb_mm": [15.6, 18.8, 0.0, 0.0],
        "dqs_pkg_ps": [105.056, 66.904, 89.1715, 113.63],
        "dq_pcb_mm": [16.5, 18.0, 0.0, 0.0],
        "dq_pkg_ps": [98.503, 68.5855, 90.295, 103.977],
    },
}


def mw(addr: int, mask: int, val: int) -> str:
    return f"EMIT_MASKWRITE(0x{addr:08X}, 0x{mask:08X}U, 0x{val:08X}U)"


def wr(addr: int, val: int) -> str:
    return f"EMIT_WRITE(0x{addr:08X}, 0x{val:08X}U)"


def mp(addr: int, mask: int) -> str:
    return f"EMIT_MASKPOLL(0x{addr:08X}, 0x{mask:08X}U)"


def md(addr: int, delay_ms: int) -> str:
    return f"EMIT_MASKDELAY(0x{addr:08X}, 0x{delay_ms:08X}U)"


def mio_reg_val(io_1v8: bool, pullup: bool, fast: bool, hstl_rcvr: bool,
                l3: int, l2: int, l1: int, l0: int, tri: bool) -> int:
    # UG585 SLCR.MIO_PIN_xx:
    # [13] DISABLE_RCVR, [12] PULLUP, [11:9] IO_TYPE (LVCMOS33=0b011, LVCMOS18=0b001,
    # HSTL=0b100), [8] SPEED, [7:5] L3_SEL, [4:3] L2_SEL, [2] L1_SEL, [1] L0_SEL, [0] TRI
    if hstl_rcvr:
        io_type = 0b001     # LVCMOS18 / HSTL class on Bank 1 RGMII RX
        disable_rcvr = 0    # differential/HSTL input receiver active -> bit13=0
    else:
        io_type = 0b001 if io_1v8 else 0b011
        disable_rcvr = 0
    # Note: on Zynq-7000 LVCMOS33=0b011 (0x600), LVCMOS18=0b001 (0x200)
    return (
        (disable_rcvr << 13)
        | ((1 if pullup else 0) << 12)
        | (io_type << 9)
        | ((1 if fast else 0) << 8)
        | ((l3 & 0x7) << 5)
        | ((l2 & 0x3) << 3)
        | ((l1 & 0x1) << 2)
        | ((l0 & 0x1) << 1)
        | (1 if tri else 0)
    )


def build_mio_table(si_ver: int) -> list[str]:
    ops = [wr(0xF8000008, 0x0000DF0D)]
    # DDRIOB_ADDR0/1 (0xB40, 0xB44), DATA0/1 (0xB48, 0xB4C), DIFF0/1 (0xB50, 0xB54), CLOCK (0xB58)
    # 16-bit DDR3 uses byte lanes 0..1 (DATA0=0x0672, DIFF0=0x0674) and disables lanes 2..3 (0x0800)
    ops += [
        mw(0xF8000B40, 0x00000FFF, 0x00000600),
        mw(0xF8000B44, 0x00000FFF, 0x00000600),
        mw(0xF8000B48, 0x00000FFF, 0x00000672),
        mw(0xF8000B4C, 0x00000FFF, 0x00000800),
        mw(0xF8000B50, 0x00000FFF, 0x00000674),
        mw(0xF8000B54, 0x00000FFF, 0x00000800),
        mw(0xF8000B58, 0x00000FFF, 0x00000600),
        wr(0xF8000B5C, 0x0018C61C),
        wr(0xF8000B60, 0x00F9861C),
        wr(0xF8000B64, 0x00F9861C),
        wr(0xF8000B68, 0x00F9861C),
        mw(0xF8000B6C, 0x000073FF if si_ver == 1 else 0x00007FFF, 0x00000220),
        mw(0xF8000B70, 0x00000001 if si_ver == 3 else 0x00000021,
           0x00000001 if si_ver == 3 else 0x00000021),
        mw(0xF8000B70, 0x00000021, 0x00000020),
        mw(0xF8000B70, 0x07FEFFFF if si_ver == 3 else 0x07FFFFFF, 0x00000823),
    ]

    # PYNQ-Z1 MIO 0..53 pin muxing per schematic & UG585 SLCR.MIO_PIN_00..53:
    # Bank 0 (MIO 0..15) = LVCMOS 3.3V; Bank 1 (MIO 16..53) = LVCMOS 1.8V
    for pin in range(54):
        b1 = pin >= 16
        mask = 0x00003FFF
        if pin == 0:                         # GPIO[0]
            val = mio_reg_val(b1, True, False, False, 0, 0, 0, 0, False)
        elif pin == 1:                       # QSPI0_SS_B (L0=1, pullup=1)
            val = mio_reg_val(b1, True, False, False, 0, 0, 0, 1, False)
        elif 2 <= pin <= 6 or pin == 8:      # QSPI0_IO[0..3], SCLK, FBCLK (pullup=0)
            val = mio_reg_val(b1, False, False, False, 0, 0, 0, 1, False)
        elif pin in (7, 9, 10, 11, 12, 13):  # GPIO[7], ENET_RST(9), GPIO[10..13]
            val = mio_reg_val(b1, pin != 7, False, False, 0, 0, 0, 0, False)
        elif pin == 14:                      # UART0_RX (L3=7, TRI=1)
            val = mio_reg_val(b1, True, False, False, 7, 0, 0, 0, True)
        elif pin == 15:                      # UART0_TX (L3=7, TRI=0)
            val = mio_reg_val(b1, True, False, False, 7, 0, 0, 0, False)
        elif 16 <= pin <= 21:                # GEM0 RGMII TX_CLK, TXD[0..3], TX_CTL (L0=1)
            val = mio_reg_val(b1, True, False, False, 0, 0, 0, 1, False)
        elif 22 <= pin <= 27:                # GEM0 RGMII RX_CLK, RXD[0..3], RX_CTL (L0=1, TRI=1)
            val = mio_reg_val(b1, True, False, False, 0, 0, 0, 1, True)
        elif 28 <= pin <= 39:                # USB0 ULPI (L1=1; DIR=29, NXT=31, CLK=36 are inputs TRI=1)
            tri = pin in (29, 31, 36)
            val = mio_reg_val(b1, True, False, False, 0, 0, 1, 0, tri)
        elif 40 <= pin <= 45:                # SD0 CLK, CMD, DATA[0..3] (L3=4)
            val = mio_reg_val(b1, True, False, False, 4, 0, 0, 0, False)
        elif pin == 46:                      # GPIO[46] USB0_RST
            val = mio_reg_val(b1, True, False, False, 0, 0, 0, 0, False)
        elif pin == 47:                      # GPIO/SD0_CD input (TRI=1; mask preserves [7:1])
            mask = 0x00003F01
            val = mio_reg_val(b1, True, False, False, 0, 0, 0, 0, True)
        elif 48 <= pin <= 51:                # GPIO[48..51]
            val = mio_reg_val(b1, True, False, False, 0, 0, 0, 0, False)
        elif pin == 52:                      # GEM0 MDC (L3=4, TRI=0)
            val = mio_reg_val(b1, True, False, False, 4, 0, 0, 0, False)
        else:                                # pin 53: GEM0 MDIO (L3=4, TRI=0)
            val = mio_reg_val(b1, True, False, False, 4, 0, 0, 0, False)
        ops.append(mw(0xF8000700 + 4 * pin, mask, val))

    # SLCR.SD0_WP_CD_SEL (0xF8000830): SDIO0_CD = MIO 47 (0x2F << 16), WP = dummy 55 (0x37)
    ops.append(mw(0xF8000830, 0x003F003F, (47 << 16) | 55))
    ops.append(wr(0xF8000004, 0x0000767B))
    ops.append("EMIT_EXIT()")
    return ops


def emit_single_pll(cfg_addr: int, ctrl_addr: int, lock_bit: int, fbdiv: int) -> list[str]:
    cp, res, lock_cnt = UG585_PLL_TABLE[fbdiv]
    cfg_val = (lock_cnt << 12) | (cp << 8) | (res << 4)
    return [
        mw(cfg_addr, 0x003FFFF0, cfg_val),
        mw(ctrl_addr, 0x0007F000, fbdiv << 12),
        mw(ctrl_addr, 0x00000010, 0x00000010),  # PLL_BYPASS_FORCE = 1
        mw(ctrl_addr, 0x00000001, 0x00000001),  # PLL_RESET = 1
        mw(ctrl_addr, 0x00000001, 0x00000000),  # PLL_RESET = 0
        mp(0xF800010C, lock_bit),               # wait for PLL_STATUS lock
        mw(ctrl_addr, 0x00000010, 0x00000000),  # PLL_BYPASS_FORCE = 0
    ]


def build_pll_table(spec: dict) -> list[str]:
    ops = [wr(0xF8000008, 0x0000DF0D)]
    ops += emit_single_pll(0xF8000110, 0xF8000100, 0x1, spec["arm_pll_fbdiv"])
    # ARM_CLK_CTRL: all CPU clocks active (0x1F << 24), SRCSEL=ARM_PLL(0), DIVISOR=2
    ops.append(mw(0xF8000120, 0x1F003F30, (0x1F << 24) | (spec["cpu_div"] << 8)))
    ops += emit_single_pll(0xF8000114, 0xF8000104, 0x2, spec["ddr_pll_fbdiv"])
    # DDR_CLK_CTRL: 2XCLK_DIV(31:26)=3, 3XCLK_DIV(25:20)=2, 2XCLKACT(1)=1, 3XCLKACT(0)=1
    ddr_clk_val = (spec["ddr_2x_div"] << 26) | (spec["ddr_3x_div"] << 20) | 0x3
    ops.append(mw(0xF8000124, 0xFFF00003, ddr_clk_val))
    ops += emit_single_pll(0xF8000118, 0xF8000108, 0x4, spec["io_pll_fbdiv"])
    ops.append(wr(0xF8000004, 0x0000767B))
    ops.append("EMIT_EXIT()")
    return ops


def build_clock_table(spec: dict) -> list[str]:
    ops = [
        wr(0xF8000008, 0x0000DF0D),
        mw(0xF8000128, 0x03F03F01, (spec["dci_div1"] << 20) | (spec["dci_div0"] << 8) | 1),
        mw(0xF8000138, 0x00000011, 0x00000001),  # GEM0_RCLK_CTRL
        mw(0xF8000140, 0x03F03F71, (spec["gem0_div1"] << 20) | (spec["gem0_div0"] << 8) | 1),
        mw(0xF800014C, 0x00003F31, (spec["lqspi_div"] << 8) | 1),
        mw(0xF8000150, 0x00003F33, (spec["sdio_div"] << 8) | 1),
        mw(0xF8000154, 0x00003F33, (spec["uart_div"] << 8) | 1),
        mw(0xF8000168, 0x00003F31, (spec["pcap_div"] << 8) | 1),
    ]
    for idx, (div0, div1) in enumerate(spec["fclk_divs"]):
        ops.append(mw(0xF8000170 + 0x10 * idx, 0x03F03F30, (div1 << 20) | (div0 << 8)))
    # CLK_621_TRUE = 1; APER_CLK_CTRL enables DMA, USB0, USB1(clk), GEM0, SDIO0, UART0, GPIO, LQSPI, SMC
    aper_val = (
        (1 << 0) | (1 << 2) | (1 << 3) | (1 << 6) | (1 << 10)
        | (1 << 18) | (1 << 19) | (1 << 20) | (1 << 22) | (1 << 23) | (1 << 24)
    )
    ops += [
        mw(0xF80001C4, 0x00000001, 0x00000001),
        mw(0xF800012C, 0x01FFCCCD, aper_val),
        wr(0xF8000004, 0x0000767B),
        "EMIT_EXIT()",
    ]
    return ops


def build_ddr_table(spec: dict, si_ver: int) -> list[str]:
    d = spec["ddr"]
    ddr_mhz = spec["ps_clk_mhz"] * spec["ddr_pll_fbdiv"] / spec["ddr_3x_div"]
    tck = 1000.0 / ddr_mhz  # 1.9047619 ns at 525 MHz

    # JEDEC cycle counts derived from ns & tCK
    t_rfc_nom_x32 = int(d["t_refi_ns"] / (32.0 * tck))           # 0x7F
    t_rc = math.ceil(d["t_rc_ns"] / tck)                         # 0x1A
    t_rfc_min = math.ceil(d["t_rfc_ns"] / tck)                   # 0x9E
    t_wr = math.ceil(d["t_wr_ns"] / tck)                         # 8
    wr2pre = d["cwl"] + (d["bl"] // 2) + t_wr                    # 18 (0x12)
    t_faw = math.ceil(d["t_faw_ns"] / tck)                       # 21 (0x15)
    t_ras_min = math.ceil(d["t_ras_min_ns"] / tck)               # 19 (0x13)
    t_ras_max = int((9.0 * d["t_refi_ns"]) / (1024.0 * tck))     # 35 (0x23)
    t_rrd = max(4, math.ceil(d["t_rrd_ns"] / tck))               # 6
    wl = d["cwl"] - 1                                            # 5
    rl = d["cl"]                                                 # 7
    rd2wr = rl + (d["bl"] // 2) + 2 - wl - 1                     # 7
    wr2rd = d["cwl"] + (d["bl"] // 2) + max(4, math.ceil(7.5 / tck))  # 14 (0xE)
    pre_cke_x1024 = math.ceil(d["t_cke_pre_ns"] / (1024.0 * tck))     # 0x167
    zq_short_x1024 = int(d["t_zqcs_interval_ns"] / (1024.0 * tck))    # 0xC845
    dram_rstn_x1024 = math.ceil(d["t_rst_ns"] / (1024.0 * tck))       # 0x67

    # Mode registers: MR0 (CL=7 -> 3<<4, DLL_RST=1<<8, WR=8 -> 4<<9 => 0x0930), EMR1=0x0004, EMR2=0x0008
    mr0 = ((t_wr - 4) << 9) | (1 << 8) | ((d["cl"] - 4) << 4)
    emr1 = 0x0004
    emr2 = (d["cwl"] - 5) << 3

    # 16-bit bus width: data_bus_width = 1 ([3:2]=0x4), rdwr_idle_gap = 1 ([13:7]=0x80)
    bus_width_code = 1 if d["bus_width_bits"] == 16 else 0
    ddrc_ctrl_locked = (1 << 7) | (bus_width_code << 2)

    # Row address map: 15 row bits (row_b0..b14 = 5, unused row_b15 = 0xF -> 0x0F555555)
    row_map = 0
    for nib in range(7):
        max_row_idx = [0, 1, 11, 12, 13, 14, 15][nib]
        row_map |= (0x5 if max_row_idx < d["row_bits"] else 0xF) << (4 * nib)

    # PCB + CLG400 package propagation delays -> UG585 Ch. 10.6.4 PHY slave ratio seeds
    wrlvl_gatelvl = []
    wr_dqs_ratios = []
    fifo_we_ratios = []
    wr_data_ratios = []
    for lane in range(4):
        t_clk_ps = d["clk_pkg_ps"][lane] + d["clk_pcb_mm"][lane] * d["ps_per_mm"]
        t_dqs_ps = d["dqs_pkg_ps"][lane] + d["dqs_pcb_mm"][lane] * d["ps_per_mm"]
        t_dq_ps = d["dq_pkg_ps"][lane] + d["dq_pcb_mm"][lane] * d["ps_per_mm"]
        bd_ns = round((t_clk_ps + t_dq_ps) / 2000.0, 3)
        d2c_ns = round((t_clk_ps - t_dqs_ps) / 1000.0, 3)

        # Write DQS slave ratio (half-cycle 0x80 + truncated DQS-to-CLK offset in 1/256 tCK)
        wr_dqs = 0x80 + int(d2c_ns * 256.0 / tck) # 0x85, 0x87, 0x7F, 0x7C
        wr_data = wr_dqs + 0x40                   # +90 deg DQ shift: 0xC5, 0xC7, 0xBF, 0xBC
        wrlvl = max(0, wr_dqs - 0x80)             # 0x05, 0x07, 0x00, 0x00
        rt_units = round(2.0 * bd_ns * 256.0 / tck)
        gatelvl = 95 + rt_units                   # 0x9B, 0x98, 0x76, 0x78
        fifo_we = 180 + rt_units                  # 0xF0, 0xED, 0xCB, 0xCD

        wrlvl_gatelvl.append((gatelvl << 10) | wrlvl)
        wr_dqs_ratios.append(wr_dqs)
        fifo_we_ratios.append(fifo_we)
        wr_data_ratios.append(wr_data)

    ops = [
        mw(0xF8006000, 0x0001FFFF, ddrc_ctrl_locked),
        mw(0xF8006004, 0x0007FFFF if si_ver == 3 else 0x1FFFFFFF,
           (0x00001000 if si_ver == 3 else 0x00081000) | t_rfc_nom_x32),
        mw(0xF8006008, 0x03FFFFFF, 0x03C0780F),
        mw(0xF800600C, 0x03FFFFFF, 0x02001001),
        mw(0xF8006010, 0x03FFFFFF, 0x00014001),
        mw(0xF8006014, 0x001FFFFF, (0x10 << 14) | (t_rfc_min << 6) | t_rc),
        mw(0xF8006018, 0xF7FFFFFF,
           (4 << 28) | (t_ras_min << 22) | (t_ras_max << 16) | (t_faw << 10) | (6 << 5) | wr2pre),
        wr(0xF800601C, (d["t_rcd_ck"] << 28) | (4 << 23) | (4 << 15) | (wr2rd << 10) | (rd2wr << 5) | wl),
        mw(0xF8006020, 0x7FDFFFFC if si_ver == 3 else 0xFFFFFFFC,
           (1 << 29) | (rl << 24) | ((0 if si_ver == 3 else 1) << 21) | (8 << 16)
           | (d["t_rp_ck"] << 12) | (2 << 8) | (t_rrd << 5) | (4 << 2)),
        mw(0xF8006024, 0x0FFFFFC3 if si_ver == 3 else 0x0FFFFFFF,
           0x00000000 if si_ver == 3 else 0x0000003C),
        mw(0xF8006028, 0x00003FFF, 0x00002007),
        wr(0xF800602C, emr2),
        wr(0xF8006030, (emr1 << 16) | mr0),
        mw(0xF8006034, 0x13FF3FFF, (1 << 16) | (pre_cke_x1024 << 4) | 4),
        mw(0xF8006038, 0x00000003 if si_ver == 3 else 0x00001FC3, 0x00000000),
        mw(0xF800603C, 0x000FFFFF, 0x00000666),
        wr(0xF8006040, 0xFFFF0000),
        mw(0xF8006044, 0x0FFFFFFF, row_map),
        mw(0xF8006048, 0x0003F03F if si_ver == 3 else 0x3FFFFFFF,
           0x0003C008 if si_ver == 3 else 0x0003C248),
        mw(0xF8006050, 0xFF0F8FFF, 0x77010800),
        mw(0xF8006058, 0x00010000 if si_ver == 3 else 0x0001FFFF,
           0x00000000 if si_ver == 3 else 0x00000101),
        mw(0xF800605C, 0x0000FFFF, 0x00005003),
        mw(0xF8006060, 0x000017FF, 0x0000003E),
        mw(0xF8006064, 0x00021FE0, 0x00020000),
        mw(0xF8006068, 0x03FFFFFF, 0x00284141),
        mw(0xF800606C, 0x0000FFFF, 0x00001610),
    ]
    if si_ver >= 2:
        ops += [
            mw(0xF8006078, 0x03FFFFFF, 0x00466111),
            mw(0xF800607C, 0x000FFFFF, 0x00032222),
        ]
    if si_ver < 3:
        ops.append(mw(0xF80060A0, 0x00FFFFFF, 0x00008000))
    ops += [
        wr(0xF80060A4, 0x10200802),
        mw(0xF80060A8, 0x0FFFFFFF, (dram_rstn_x1024 << 20) | zq_short_x1024),
        mw(0xF80060AC, 0x000001FF, 0x000001FE),
        mw(0xF80060B0, 0x1FFFFFFF, 0x1CFFFFFF),
        mw(0xF80060B4, 0x00000200 if si_ver == 3 else 0x000007FF, 0x00000200),
        mw(0xF80060B8, 0x01FFFFFF, 0x00200066),
        mw(0xF80060C4, 0x00000003, 0x00000000),
        mw(0xF80060C8, 0x000000FF, 0x00000000),
        mw(0xF80060DC, 0x00000001, 0x00000000),
        mw(0xF80060F0, 0x0000FFFF, 0x00000000),
        mw(0xF80060F4, 0x0000000F, 0x00000008),
        mw(0xF8006114, 0x000000FF, 0x00000000),
    ]
    slice_mask = 0x7FFFFFCF if si_ver == 3 else 0x7FFFFFFF
    for lane in range(4):
        in_use = 1 if (lane < (d["bus_width_bits"] // 8)) else 0
        ops.append(mw(0xF8006118 + 4 * lane, slice_mask, 0x40000000 | in_use))
    for lane in range(4):
        ops.append(mw(0xF800612C + 4 * lane, 0x000FFFFF, wrlvl_gatelvl[lane]))
    for lane in range(4):
        ops.append(mw(0xF8006140 + 4 * lane, 0x000FFFFF, 0x00000035))
    for lane in range(4):
        ops.append(mw(0xF8006154 + 4 * lane, 0x000FFFFF, wr_dqs_ratios[lane]))
    for lane in range(4):
        ops.append(mw(0xF8006168 + 4 * lane, 0x001FFFFF, fifo_we_ratios[lane]))
    for lane in range(4):
        ops.append(mw(0xF800617C + 4 * lane, 0x000FFFFF, wr_data_ratios[lane]))
    if si_ver == 3:
        ops.append(mw(0xF8006190, 0x6FFFFEFE, 0x00040080))
    else:
        ops.append(wr(0xF8006190, 0x10040080))
    ops += [
        mw(0xF8006194, 0x000FFFFF, 0x0001FC82),
        wr(0xF8006204, 0x00000000),
    ]
    wr_port_mask = 0x000703FF if si_ver == 3 else 0x000F03FF
    wr_port_val = 0x000003FF if si_ver == 3 else 0x000803FF
    for port in range(4):
        ops.append(mw(0xF8006208 + 4 * port, wr_port_mask, wr_port_val))
    for port in range(4):
        ops.append(mw(0xF8006218 + 4 * port, 0x000F03FF, 0x000003FF))
    ops += [
        mw(0xF80062A8, 0x00000FF5 if si_ver == 3 else 0x00000FF7, 0x00000000),
        wr(0xF80062AC, 0x00000000),
        mw(0xF80062B0, 0x003FFFFF, 0x00005125),
        mw(0xF80062B4, 0x0003FFFF, 0x000012A6),
        mp(0xF8000B74, 0x00002000),                     # poll DDRIOB.DCI_STATUS[13] DONE
        mw(0xF8006000, 0x0001FFFF, ddrc_ctrl_locked | 1),  # release DDRC soft_rstb
        mp(0xF8006054, 0x00000007),                     # poll DDRC.MODE_STS_REG operating
        "EMIT_EXIT()",
    ]
    return ops


def build_peripherals_table(spec: dict, si_ver: int) -> list[str]:
    uart_clk_hz = (spec["ps_clk_mhz"] * spec["io_pll_fbdiv"] * 1_000_000.0) / spec["uart_div"]
    bdiv = spec["uart0_bdiv"]
    cd = int(round(uart_clk_hz / (spec["uart0_baud"] * (bdiv + 1))))  # 124 (0x7C)

    # Active-low 1 ms reset pulses on USB0_RST (MIO 46 -> Bank1 bit 14 = 0x4000)
    # and ENET0_RST (MIO 9 -> Bank0 bit 9 = 0x0200)
    b1_bit = 1 << (46 - 32)
    b1_mask_data_hi = ((~b1_bit & 0xFFFF) << 16) | b1_bit   # 0xBFFF4000
    b1_mask_data_lo = ((~b1_bit & 0xFFFF) << 16) | 0        # 0xBFFF0000
    b0_bit = 1 << 9
    b0_mask_data_hi = ((~b0_bit & 0xFFFF) << 16) | b0_bit   # 0xFDFF0200
    b0_mask_data_lo = ((~b0_bit & 0xFFFF) << 16) | 0        # 0xFDFF0000

    return [
        wr(0xF8000008, 0x0000DF0D),
        mw(0xF8000B48, 0x00000180, 0x00000180),
        mw(0xF8000B4C, 0x00000180, 0x00000000),
        mw(0xF8000B50, 0x00000180, 0x00000180),
        mw(0xF8000B54, 0x00000180, 0x00000000),
        wr(0xF8000004, 0x0000767B),
        mw(0xE0000034, 0x000000FF, bdiv),
        mw(0xE0000018, 0x0000FFFF, cd),
        mw(0xE0000000, 0x000001FF, 0x00000017),
        mw(0xE0000004, 0x000003FF if si_ver == 3 else 0x00000FFF, 0x00000020),
        mw(0xE000D000, 0x00080000, 0x00080000),
        mw(0xF8007000, 0x20000000, 0x00000000),
        mw(0xE000A244, 0x003FFFFF, b1_bit),
        wr(0xE000A008, b1_mask_data_hi),
        mw(0xE000A248, 0x003FFFFF, b1_bit),
        wr(0xE000A008, b1_mask_data_lo),
        md(0xF8F00200, 1),
        wr(0xE000A008, b1_mask_data_hi),
        mw(0xE000A204, 0x003FFFFF, b0_bit),
        wr(0xE000A000, b0_mask_data_hi),
        mw(0xE000A208, 0x003FFFFF, b0_bit),
        wr(0xE000A000, b0_mask_data_lo),
        md(0xF8F00200, 1),
        wr(0xE000A000, b0_mask_data_hi),
        "EMIT_EXIT()",
    ]


def build_post_config_table() -> list[str]:
    return [
        wr(0xF8000008, 0x0000DF0D),
        mw(0xF8000900, 0x0000000F, 0x0000000F),
        wr(0xF8000240, 0x00000000),
        wr(0xF8000004, 0x0000767B),
        "EMIT_EXIT()",
    ]


def generate_c_source(spec: dict) -> str:
    blocks = []
    for si_ver, suffix in [(1, "1_0"), (2, "2_0"), (3, "3_0")]:
        sections = [
            (f"ps7_mio_init_data_{suffix}", build_mio_table(si_ver)),
            (f"ps7_pll_init_data_{suffix}", build_pll_table(spec)),
            (f"ps7_clock_init_data_{suffix}", build_clock_table(spec)),
            (f"ps7_ddr_init_data_{suffix}", build_ddr_table(spec, si_ver)),
            (f"ps7_peripherals_init_data_{suffix}", build_peripherals_table(spec, si_ver)),
            (f"ps7_post_config_{suffix}", build_post_config_table()),
        ]
        for name, ops in sections:
            body = "\n".join(f"\t{op}," for op in ops)
            blocks.append(f"static unsigned long {name}[] = {{\n{body}\n}};")

    tables_c = "\n\n".join(blocks)
    return f"""// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * Digilent PYNQ-Z1 (XC7Z020-1CLG400C) Zynq-7000 PS7 + 16-bit DDR3-1066 SPL init.
 *
 * Generated deterministically by gen_ps7_init_pynq_z1.py from AMD UG585 register
 * equations, Micron MT41K256M16 / MT41J256M16 RE-125 JEDEC timings, and PYNQ-Z1
 * schematic / PCB flight-time parameters without Vivado or HSI.
 */

#include <asm/arch/ps7_init_gpl.h>

{tables_c}

int ps7_post_config(void)
{{
	unsigned long si_ver = ps7GetSiliconVersion();

	if (si_ver == PCW_SILICON_VERSION_1)
		return ps7_config(ps7_post_config_1_0);
	if (si_ver == PCW_SILICON_VERSION_2)
		return ps7_config(ps7_post_config_2_0);
	return ps7_config(ps7_post_config_3_0);
}}

static int ps7_init_version(unsigned long *mio, unsigned long *pll,
			    unsigned long *clock, unsigned long *ddr,
			    unsigned long *peripherals)
{{
	int ret;

	ret = ps7_config(mio);
	if (ret != PS7_INIT_SUCCESS)
		return ret;
	ret = ps7_config(pll);
	if (ret != PS7_INIT_SUCCESS)
		return ret;
	ret = ps7_config(clock);
	if (ret != PS7_INIT_SUCCESS)
		return ret;
	ret = ps7_config(ddr);
	if (ret != PS7_INIT_SUCCESS)
		return ret;
	return ps7_config(peripherals);
}}

int ps7_init(void)
{{
	unsigned long si_ver = ps7GetSiliconVersion();

	if (si_ver == PCW_SILICON_VERSION_1)
		return ps7_init_version(ps7_mio_init_data_1_0,
					ps7_pll_init_data_1_0,
					ps7_clock_init_data_1_0,
					ps7_ddr_init_data_1_0,
					ps7_peripherals_init_data_1_0);
	if (si_ver == PCW_SILICON_VERSION_2)
		return ps7_init_version(ps7_mio_init_data_2_0,
					ps7_pll_init_data_2_0,
					ps7_clock_init_data_2_0,
					ps7_ddr_init_data_2_0,
					ps7_peripherals_init_data_2_0);
	return ps7_init_version(ps7_mio_init_data_3_0,
				ps7_pll_init_data_3_0,
				ps7_clock_init_data_3_0,
				ps7_ddr_init_data_3_0,
				ps7_peripherals_init_data_3_0);
}}
"""


def run_self_test(spec: dict) -> None:
    import re
    for si_ver in (1, 2, 3):
        ddr = build_ddr_table(spec, si_ver)
        assert ddr[0] == "EMIT_MASKWRITE(0xF8006000, 0x0001FFFFU, 0x00000084U)", ddr[0]
        assert ddr[-3] == "EMIT_MASKWRITE(0xF8006000, 0x0001FFFFU, 0x00000085U)", ddr[-3]
        assert ddr[-2] == "EMIT_MASKPOLL(0xF8006054, 0x00000007U)", ddr[-2]
        clk = build_clock_table(spec)
        # Verify PYNQ-Z1 FCLK0..3: 100 MHz, 142.86 MHz, 200 MHz, 166.67 MHz
        assert "EMIT_MASKWRITE(0xF8000170, 0x03F03F30U, 0x00200500U)" in clk
        assert "EMIT_MASKWRITE(0xF8000180, 0x03F03F30U, 0x00100700U)" in clk
        assert "EMIT_MASKWRITE(0xF8000190, 0x03F03F30U, 0x00100500U)" in clk
        assert "EMIT_MASKWRITE(0xF80001A0, 0x03F03F30U, 0x00200300U)" in clk
        for tbl in (build_mio_table(si_ver), build_pll_table(spec), clk, ddr,
                    build_peripherals_table(spec, si_ver), build_post_config_table()):
            assert tbl[-1] == "EMIT_EXIT()"
            slcr_unlocked = False
            for op in tbl[:-1]:
                m = re.match(r"EMIT_\w+\(0x([0-9A-F]{8})", op)
                assert m, op
                addr = int(m.group(1), 16)
                assert (addr & 0x3) == 0 and addr >= 0xE0000000, op
                if addr == 0xF8000008:
                    slcr_unlocked = True
                elif addr == 0xF8000004:
                    assert slcr_unlocked, "SLCR lock without unlock"
                    slcr_unlocked = False
            assert not slcr_unlocked, "Unclosed SLCR unlock"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("-o", "--output", help="Output path for ps7_init_gpl.c")
    parser.add_argument("--self-test", action="store_true", help="Run invariant self-tests")
    args = parser.parse_args()

    run_self_test(PYNQ_Z1_SPEC)
    c_src = generate_c_source(PYNQ_Z1_SPEC)
    if args.output:
        with open(args.output, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(c_src)
    elif not args.self_test:
        sys.stdout.write(c_src)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
PYNQ_EOF
  chmod +x "$LAYER/recipes-bsp/u-boot/files/gen_ps7_init_pynq_z1.py"

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/u-boot/files/pynq-z1-spl-release.cfg"
CONFIG_LOCALVERSION="-pynq-z1-spl-release"
CONFIG_BOOTDELAY=-2
CONFIG_AUTOBOOT_KEYED=y
# CONFIG_AUTOBOOT_KEYED_CTRLC is not set
# CONFIG_DISTRO_DEFAULTS is not set
# CONFIG_LEGACY_IMAGE_FORMAT is not set
# CONFIG_CMD_BOOTZ is not set
CONFIG_HUSH_PARSER=y
CONFIG_CMD_BOOTM=y
CONFIG_CMD_IMPORTENV=y
CONFIG_CMD_MEMORY=y
CONFIG_CMD_MMC=y
CONFIG_CMD_FAT=y
CONFIG_CMD_ITEST=y
CONFIG_CMD_SETEXPR=y
CONFIG_FIT_SIGNATURE=y
CONFIG_RSA=y
CONFIG_BOOTCOMMAND="setenv fdt_high 0x0f000000; setenv bootargs; setenv board_ethaddr; setenv active_slot a; setenv try_slot; if fatload mmc 0:1 0x03100000 uEnv.txt; then if env import -t -r 0x03100000 ${filesize} board_ethaddr active_slot try_slot; then if test x${board_ethaddr} != x; then env set -f ethaddr ${board_ethaddr}; fi; fi; fi; mw.l 0xf8000008 0xdf0d; mw.l 0xf8000240 0xf; mw.l 0xf8000900 0x0; mw.l 0xf8000900 0xa; setexpr rstate *0xf8000258 '&' 0xf0000000; setexpr rlow *0xf8000258 '&' 0x0fffffff; if test x${try_slot} = xa -o x${try_slot} = xb; then if itest 0x${rstate} != 0xa0000000; then setexpr rnew 0x${rlow} '|' 0xa0000000; mw.l 0xf8000258 0x${rnew}; mw.l 0xf8000004 0x767b; if test x${try_slot} = xb; then if fatload mmc 0:1 0x10000000 image_b.ub; then bootm 0x10000000#conf-b; fi; else if fatload mmc 0:1 0x10000000 image_a.ub; then bootm 0x10000000#conf-1; fi; fi; echo Trial slot ${try_slot} failed - falling back to active_slot ${active_slot}; mw.l 0xf8000008 0xdf0d; else echo Previous trial ${try_slot} rebooted before commit - falling back to ${active_slot}; fi; fi; mw.l 0xf8000258 0x${rlow}; mw.l 0xf8000004 0x767b; if test x${active_slot} = xb; then if fatload mmc 0:1 0x10000000 image_b.ub; then bootm 0x10000000#conf-b; fi; if fatload mmc 0:1 0x10000000 image_a.ub; then bootm 0x10000000#conf-1; fi; else if fatload mmc 0:1 0x10000000 image_a.ub; then bootm 0x10000000#conf-1; fi; if fatload mmc 0:1 0x10000000 image.ub; then bootm 0x10000000#conf-1; fi; fi; echo FIT verification or boot failed - resetting; reset"
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/u-boot/files/pynq-z1-spl.cfg"
CONFIG_DEFAULT_DEVICE_TREE="zynq-pynq-z1-lab"
CONFIG_OF_LIST="zynq-pynq-z1-lab"
# CONFIG_OF_BOARD is not set
CONFIG_SPL=y
CONFIG_SPL_REMAKE_ELF=y
CONFIG_BOOTDELAY=2
CONFIG_LOCALVERSION="-pynq-z1-spl-lab"
CONFIG_ENV_IS_NOWHERE=y
# CONFIG_ENV_IS_IN_FAT is not set
# CONFIG_ENV_IS_IN_NAND is not set
# CONFIG_ENV_IS_IN_SPI_FLASH is not set
# CONFIG_SPI_STACKED_PARALLEL is not set
# CONFIG_ZYNQ_QSPI is not set
# CONFIG_ZYNQ_SPI is not set
# CONFIG_SPL_SPI_LOAD is not set
# CONFIG_SPL_DM_SPI_FLASH is not set
# CONFIG_SPL_SPI_FLASH_SUPPORT is not set
# CONFIG_DM_SPI_FLASH is not set
# CONFIG_SPI_FLASH is not set
# CONFIG_SPI_MEM is not set
# CONFIG_SPL_DM_SPI is not set
# CONFIG_SPL_SPI is not set
# CONFIG_DM_SPI is not set
# CONFIG_SPI is not set
# CONFIG_CMD_SAVEENV is not set
# CONFIG_CMD_FLASH is not set
# CONFIG_CMD_SF is not set
# CONFIG_CMD_SF_TEST is not set
# CONFIG_CMD_NAND is not set
# CONFIG_CMD_NAND_LOCK_UNLOCK is not set
# CONFIG_CMD_MTD is not set
# CONFIG_CMD_MTDPARTS is not set
# CONFIG_CMD_UBI is not set
# CONFIG_CMD_DFU is not set
# CONFIG_CMD_EXT4_WRITE is not set
# CONFIG_MMC_WRITE is not set
# CONFIG_FAT_WRITE is not set
CONFIG_EFI_VARIABLE_NO_STORE=y
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/u-boot/files/pynq-z1-uboot.cfg"
CONFIG_DEFAULT_DEVICE_TREE="zynq-pynq-z1-lab"
CONFIG_OF_LIST="zynq-pynq-z1-lab"
# CONFIG_OF_BOARD is not set
# CONFIG_SPL is not set
CONFIG_BOOTDELAY=-1
CONFIG_BOOTCOMMAND=""
CONFIG_LOCALVERSION="-pynq-z1-lab"
CONFIG_ENV_IS_NOWHERE=y
# CONFIG_ENV_IS_IN_FAT is not set
# CONFIG_ENV_IS_IN_NAND is not set
# CONFIG_ENV_IS_IN_SPI_FLASH is not set
# CONFIG_CMD_SAVEENV is not set
# CONFIG_CMD_FLASH is not set
# CONFIG_CMD_SF is not set
# CONFIG_CMD_SF_TEST is not set
# CONFIG_CMD_NAND is not set
# CONFIG_CMD_NAND_LOCK_UNLOCK is not set
# CONFIG_CMD_MTD is not set
# CONFIG_CMD_MTDPARTS is not set
# CONFIG_CMD_UBI is not set
# CONFIG_CMD_DFU is not set
# CONFIG_CMD_EXT4_WRITE is not set
# CONFIG_MMC_WRITE is not set
# CONFIG_FAT_WRITE is not set
CONFIG_EFI_VARIABLE_NO_STORE=y
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/u-boot/files/zynq-pynq-z1-lab.dts"
// SPDX-License-Identifier: GPL-2.0-only
/dts-v1/;

#include "zynq-7000.dtsi"

/ {
	model = "Digilent PYNQ-Z1 (U-Boot lab)";
	compatible = "digilent,pynq-z1", "xlnx,zynq-7000";

	aliases {
		ethernet0 = &gem0;
		mmc0 = &sdhci0;
		serial0 = &uart0;
	};

	memory@0 {
		device_type = "memory";
		reg = <0x00000000 0x20000000>;
	};

	chosen {
		stdout-path = "serial0:115200n8";
	};
};

&clkc {
	ps-clk-frequency = <50000000>;
};

&uart0 {
	bootph-all;
	status = "okay";
};

&sdhci0 {
	bootph-all;
	status = "okay";
};

&gem0 {
	status = "okay";
	phy-mode = "rgmii-id";
	phy-handle = <&ethernet_phy>;

	ethernet_phy: ethernet-phy@0 {
		reg = <0>;
	};
};
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/u-boot/pynq-u-boot-lab_2026.01.bb"
require recipes-bsp/u-boot/u-boot-xlnx_2026.01-xilinx-v2026.1.bb

SUMMARY = "Experimental U-Boot for PYNQ-Z1, loaded after PS initialization"
COMPATIBLE_MACHINE = "^pynq-z1$"
PROVIDES = "${PN}"

FILESEXTRAPATHS:prepend := "${THISDIR}/files:"
SRC_URI += "file://pynq-z1-uboot.cfg file://zynq-pynq-z1-lab.dts"

UBOOT_MACHINE = "xilinx_zynq_virt_defconfig"
UBOOT_INITIAL_ENV = ""
UBOOTELF_NODTB_BINARY = ""
UBOOT_NODTB_BINARY = ""
UBOOT_DTB_BINARY = ""
UBOOT_SIGN_ENABLE = "0"
UBOOT_FITIMAGE_ENABLE = "0"
SPL_SIGN_ENABLE = "0"

do_prepare_pynq_uboot() {
    install -m 0644 ${WORKDIR}/zynq-pynq-z1-lab.dts ${S}/arch/arm/dts/
    grep -qxF 'dtb-$(CONFIG_ARCH_ZYNQ) += zynq-pynq-z1-lab.dtb' ${S}/arch/arm/dts/Makefile || \
        printf '\ndtb-$(CONFIG_ARCH_ZYNQ) += zynq-pynq-z1-lab.dtb\n' >> ${S}/arch/arm/dts/Makefile
}
addtask prepare_pynq_uboot after do_patch before do_configure

do_deploy() {
    install -d ${DEPLOYDIR}/pynq-z1-uboot-lab
    install -m 0644 ${B}/u-boot.bin ${DEPLOYDIR}/pynq-z1-uboot-lab/
    install -m 0644 ${B}/u-boot.dtb ${DEPLOYDIR}/pynq-z1-uboot-lab/
    install -m 0644 ${B}/u-boot.elf ${DEPLOYDIR}/pynq-z1-uboot-lab/
}
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/u-boot/pynq-u-boot-spl-lab_2026.01.bb"
require recipes-bsp/u-boot/u-boot-xlnx_2026.01-xilinx-v2026.1.bb

SUMMARY = "Experimental U-Boot SPL and U-Boot for PYNQ-Z1"
LICENSE = "GPL-2.0-or-later"
COMPATIBLE_MACHINE = "^pynq-z1$"
PROVIDES = "${PN}"

FILESEXTRAPATHS:prepend := "${THISDIR}/files:"
SRC_URI += "file://pynq-z1-spl.cfg \
    file://zynq-pynq-z1-lab.dts \
    file://gen_ps7_init_pynq_z1.py"

UBOOT_MACHINE = "xilinx_zynq_virt_defconfig"
SPL_BINARY = ""
UBOOT_INITIAL_ENV = ""
UBOOTELF_NODTB_BINARY = ""
UBOOT_NODTB_BINARY = ""
UBOOT_DTB_BINARY = ""
UBOOT_SIGN_ENABLE = "0"
UBOOT_FITIMAGE_ENABLE = "0"
SPL_SIGN_ENABLE = "0"

do_prepare_pynq_spl() {
    install -m 0644 ${WORKDIR}/zynq-pynq-z1-lab.dts ${S}/arch/arm/dts/
    grep -qxF 'dtb-$(CONFIG_ARCH_ZYNQ) += zynq-pynq-z1-lab.dtb' ${S}/arch/arm/dts/Makefile || \
        printf '\ndtb-$(CONFIG_ARCH_ZYNQ) += zynq-pynq-z1-lab.dtb\n' >> ${S}/arch/arm/dts/Makefile
    install -d ${S}/board/xilinx/zynq/zynq-pynq-z1-lab
    PYTHONDONTWRITEBYTECODE=1 python3 ${WORKDIR}/gen_ps7_init_pynq_z1.py --self-test \
        -o ${S}/board/xilinx/zynq/zynq-pynq-z1-lab/ps7_init_gpl.c
}
addtask prepare_pynq_spl after do_patch before do_configure

do_compile:append() {
    grep -A1 '^ *\.text\.ps7_init$' ${B}/spl/u-boot-spl.map | \
        grep -q 'zynq-pynq-z1-lab/ps7_init_gpl\.o' || \
        bbfatal "PYNQ-Z1 SPL did not link ps7_init from zynq-pynq-z1-lab/ps7_init_gpl.o"
    ! grep -q '^CONFIG_ZYNQ_QSPI=y' ${B}/.config || \
        bbfatal "ZYNQ_QSPI remained enabled in PYNQ-Z1 SPL config"
    test -f ${B}/spl/boot.bin || bbfatal "PYNQ-Z1 SPL did not produce spl/boot.bin"
    test -f ${B}/spl/u-boot-spl.elf || bbfatal "PYNQ-Z1 SPL did not produce spl/u-boot-spl.elf"
    test -f ${B}/u-boot.img || bbfatal "PYNQ-Z1 SPL build did not produce u-boot.img"
}

do_deploy() {
    install -d ${DEPLOYDIR}/pynq-z1-spl-lab
    install -m 0644 ${B}/spl/boot.bin ${DEPLOYDIR}/pynq-z1-spl-lab/
    install -m 0644 ${B}/spl/u-boot-spl.elf ${DEPLOYDIR}/pynq-z1-spl-lab/
    install -m 0644 ${B}/spl/u-boot-spl.bin ${DEPLOYDIR}/pynq-z1-spl-lab/
    install -m 0644 ${B}/spl/u-boot-spl.dtb ${DEPLOYDIR}/pynq-z1-spl-lab/
    install -m 0644 ${B}/u-boot.img ${DEPLOYDIR}/pynq-z1-spl-lab/
    install -m 0644 ${B}/u-boot.bin ${DEPLOYDIR}/pynq-z1-spl-lab/
    install -m 0644 ${B}/u-boot.dtb ${DEPLOYDIR}/pynq-z1-spl-lab/
    install -m 0644 ${B}/u-boot.elf ${DEPLOYDIR}/pynq-z1-spl-lab/
}
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-bsp/u-boot/pynq-u-boot-spl-release_2026.01.bb"
require recipes-bsp/u-boot/u-boot-xlnx_2026.01-xilinx-v2026.1.bb

SUMMARY = "Hardened U-Boot SPL and Verified Boot U-Boot for PYNQ-Z1 release profile"
LICENSE = "GPL-2.0-or-later"
COMPATIBLE_MACHINE = "^pynq-z1$"
PROVIDES = "${PN}"

DEPENDS += "pynq-fit-keys-native dtc-native u-boot-mkimage-native"

FILESEXTRAPATHS:prepend := "${THISDIR}/files:"
SRC_URI += "file://pynq-z1-spl.cfg \
    file://pynq-z1-spl-release.cfg \
    file://zynq-pynq-z1-lab.dts \
    file://gen_ps7_init_pynq_z1.py"

UBOOT_MACHINE = "xilinx_zynq_virt_defconfig"
SPL_BINARY = ""
UBOOT_INITIAL_ENV = ""
UBOOTELF_NODTB_BINARY = ""
UBOOT_NODTB_BINARY = ""
UBOOT_DTB_BINARY = ""
UBOOT_SIGN_ENABLE = "0"
UBOOT_FITIMAGE_ENABLE = "0"
SPL_SIGN_ENABLE = "0"

do_prepare_pynq_spl[depends] += "pynq-fit-keys-native:do_populate_sysroot"
do_prepare_pynq_spl() {
    install -m 0644 ${WORKDIR}/zynq-pynq-z1-lab.dts ${S}/arch/arm/dts/zynq-pynq-z1-lab.dts
    cat ${STAGING_DATADIR_NATIVE}/pynq-fit-keys/pubkey.dtsi >> ${S}/arch/arm/dts/zynq-pynq-z1-lab.dts
    grep -qxF 'dtb-$(CONFIG_ARCH_ZYNQ) += zynq-pynq-z1-lab.dtb' ${S}/arch/arm/dts/Makefile || \
        printf '\ndtb-$(CONFIG_ARCH_ZYNQ) += zynq-pynq-z1-lab.dtb\n' >> ${S}/arch/arm/dts/Makefile
    install -d ${S}/board/xilinx/zynq/zynq-pynq-z1-lab
    PYTHONDONTWRITEBYTECODE=1 python3 ${WORKDIR}/gen_ps7_init_pynq_z1.py --self-test \
        -o ${S}/board/xilinx/zynq/zynq-pynq-z1-lab/ps7_init_gpl.c
}
addtask prepare_pynq_spl after do_patch before do_configure

do_compile:append() {
    grep -A1 '^ *\.text\.ps7_init$' ${B}/spl/u-boot-spl.map | \
        grep -q 'zynq-pynq-z1-lab/ps7_init_gpl\.o' || \
        bbfatal "PYNQ-Z1 SPL did not link ps7_init from zynq-pynq-z1-lab/ps7_init_gpl.o"
    ! grep -q '^CONFIG_ZYNQ_QSPI=y' ${B}/.config || \
        bbfatal "ZYNQ_QSPI remained enabled in PYNQ-Z1 release SPL config"
    grep -qx 'CONFIG_BOOTDELAY=-2' ${B}/.config || \
        bbfatal "CONFIG_BOOTDELAY=-2 was not enabled in release U-Boot"
    grep -qx 'CONFIG_FIT_SIGNATURE=y' ${B}/.config || \
        bbfatal "CONFIG_FIT_SIGNATURE=y was not enabled in release U-Boot"
    ! grep -q '^CONFIG_LEGACY_IMAGE_FORMAT=y' ${B}/.config || \
        bbfatal "CONFIG_LEGACY_IMAGE_FORMAT remained enabled in release U-Boot"
    dumpimage -T flat_dt -p 1 -o ${B}/verify-uboot-fdt.dtb ${B}/u-boot.img
    test "$(fdtget ${B}/verify-uboot-fdt.dtb /signature/key-pynq-fit required)" = "conf" || \
        bbfatal "u-boot.img control FDT missing /signature/key-pynq-fit required=conf"
}

do_deploy() {
    install -d ${DEPLOYDIR}/pynq-z1-spl-release
    install -m 0644 ${B}/spl/boot.bin ${DEPLOYDIR}/pynq-z1-spl-release/
    install -m 0644 ${B}/spl/u-boot-spl.elf ${DEPLOYDIR}/pynq-z1-spl-release/
    install -m 0644 ${B}/spl/u-boot-spl.bin ${DEPLOYDIR}/pynq-z1-spl-release/
    install -m 0644 ${B}/spl/u-boot-spl.dtb ${DEPLOYDIR}/pynq-z1-spl-release/
    install -m 0644 ${B}/u-boot.img ${DEPLOYDIR}/pynq-z1-spl-release/
    install -m 0644 ${B}/u-boot.bin ${DEPLOYDIR}/pynq-z1-spl-release/
    install -m 0644 ${B}/u-boot.dtb ${DEPLOYDIR}/pynq-z1-spl-release/
    install -m 0644 ${B}/u-boot.elf ${DEPLOYDIR}/pynq-z1-spl-release/
}
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-core/busybox/busybox_%.bbappend"
FILESEXTRAPATHS:prepend := "${THISDIR}/files:"

SRC_URI:append:class-target:pynq-z1 = " file://pynq-ntpd.cfg"
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-core/busybox/files/pynq-ntpd.cfg"
CONFIG_NTPD=y
# CONFIG_FEATURE_NTPD_SERVER is not set
# CONFIG_FEATURE_NTPD_CONF is not set
# CONFIG_FEATURE_NTP_AUTH is not set
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-core/images/pynq-z1-ab-release-image.bb"
require recipes-core/images/pynq-z1-release-image.bb

SUMMARY = "Hardened A/B dual-slot PYNQ-Z1 Verified-Boot release image with persistent data partition"

WKS_FILE = "pynq-z1-ab-sd.wks"
IMAGE_BOOT_FILES = "pynq-z1-spl-release/boot.bin;BOOT.BIN \
    pynq-z1-spl-release/u-boot.img;u-boot.img \
    pynq-z1-fit-signed/image.ub;image_a.ub \
    pynq-z1-fit-signed/image.ub;image_b.ub"
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-core/images/pynq-z1-integrated-image.bb"
require recipes-core/images/pynq-z1-mainline-image.bb

SUMMARY = "Experimental PYNQ-Z1 image with generated boot script and FIT"

IMAGE_FSTYPES += "wic"
IMAGE_BOOT_FILES = "pynq-mainline/BOOT.BIN;BOOT.BIN \
    pynq-z1-boot-script/boot.scr;boot.scr pynq-z1-fit-lab/image.ub;image.ub"
do_image_wic[depends] += "pynq-z1-boot-script:do_deploy pynq-z1-fit-lab:do_deploy"
do_image_wic[file-checksums] = "${DEPLOY_DIR_IMAGE}/pynq-mainline/BOOT.BIN:True"
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-core/images/pynq-z1-mainline-image.bb"
SUMMARY = "Experimental PYNQ-Z1 image with an upstream Linux kernel"
LICENSE = "MIT"

require recipes-core/images/core-image-minimal.bb

IMAGE_FSTYPES = "ext4 tar.gz"
IMAGE_FEATURES += "ssh-server-dropbear"

IMAGE_ROOTFS_SIZE = "65536"
IMAGE_ROOTFS_EXTRA_SPACE = "16384"
WKS_FILE = "pynq-z1-sd.wks"

IMAGE_INSTALL:append = " os-release chrony chronyc"

IMAGE_BOOT_FILES = "pynq-mainline/BOOT.BIN;BOOT.BIN \
    pynq-mainline/boot.scr;boot.scr pynq-mainline/image.ub;image.ub"
do_image_wic[file-checksums] = "${DEPLOY_DIR_IMAGE}/pynq-mainline/BOOT.BIN:True \
    ${DEPLOY_DIR_IMAGE}/pynq-mainline/boot.scr:True \
    ${DEPLOY_DIR_IMAGE}/pynq-mainline/image.ub:True"
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-core/images/pynq-z1-release-image.bb"
require recipes-core/images/pynq-z1-mainline-image.bb

SUMMARY = "Hardened PYNQ-Z1 image without debug-tweaks, with custom SPL, DT overlays and sysctl policy"

IMAGE_FEATURES:remove = "debug-tweaks empty-root-password allow-empty-password allow-root-login serial-autologin-root post-install-logging"

IMAGE_INSTALL:append = " \
    pynq-axi-check-sysfs pynq-axi-led pynq-z1-axi-led-fpga \
    pynq-sdr-ring pynq-z1-sdr-fpga pynq-z1-linux-dtb pynq-hardening \
    pynq-ab-update sudo memtester \
    libiio libiio-iiod libiio-tests linuxptp libgpiod-tools \
    i2c-tools spidev-test ethtool rt-tests \
"

IMAGE_FSTYPES += "wic"
IMAGE_BOOT_FILES = "pynq-z1-spl-release/boot.bin;BOOT.BIN \
    pynq-z1-spl-release/u-boot.img;u-boot.img \
    pynq-z1-fit-signed/image.ub;image.ub"
do_image_wic[depends] += "pynq-u-boot-spl-release:do_deploy \
    pynq-z1-fit-signed:do_deploy"
do_image_wic[file-checksums] = ""

inherit extrausers

EXTRA_USERS_PARAMS = "\
    groupadd -g 1000 pynq; \
    useradd -u 1000 -g 1000 -m -s /bin/sh -p '*' pynq; \
    usermod -p '*' root; \
"

PYNQ_RELEASE_SSH_PUBKEY_FILE ?= ""
do_rootfs[file-checksums] += "${@'${PYNQ_RELEASE_SSH_PUBKEY_FILE}:True' if d.getVar('PYNQ_RELEASE_SSH_PUBKEY_FILE') else ''}"

pynq_configure_release_security() {
    printf '# Disallow root and password logins; allow SSH public-key auth only\nDROPBEAR_EXTRA_ARGS="-w -s -g"\n' \
        > "${IMAGE_ROOTFS}${sysconfdir}/default/dropbear"
    chmod 0700 "${IMAGE_ROOTFS}/home/pynq"

    if [ -n "${PYNQ_RELEASE_SSH_PUBKEY_FILE}" ]; then
        test -r "${PYNQ_RELEASE_SSH_PUBKEY_FILE}" || \
            bbfatal "Unreadable PYNQ_RELEASE_SSH_PUBKEY_FILE: ${PYNQ_RELEASE_SSH_PUBKEY_FILE}"
        op_ids=$(awk -F: '$1 == "pynq" { print $3 ":" $4 }' "${IMAGE_ROOTFS}${sysconfdir}/passwd")
        test -n "$op_ids" || bbfatal "Missing pynq user in /etc/passwd"
        install -d -m 0700 "${IMAGE_ROOTFS}/home/pynq/.ssh"
        install -m 0600 "${PYNQ_RELEASE_SSH_PUBKEY_FILE}" \
            "${IMAGE_ROOTFS}/home/pynq/.ssh/authorized_keys"
        chown -R "$op_ids" "${IMAGE_ROOTFS}/home/pynq/.ssh"
    fi

    if grep -qE '^[^:]*::' "${IMAGE_ROOTFS}${sysconfdir}/passwd"; then
        bbfatal "Empty password field found in /etc/passwd"
    fi
    if [ -e "${IMAGE_ROOTFS}${sysconfdir}/shadow" ]; then
        if grep -qE '^[^:]*::' "${IMAGE_ROOTFS}${sysconfdir}/shadow"; then
            bbfatal "Empty password field found in /etc/shadow"
        fi
        grep -q '^root:\*:' "${IMAGE_ROOTFS}${sysconfdir}/shadow" || \
            bbfatal "root password is not locked with '*' in /etc/shadow"
        grep -q '^pynq:\*:' "${IMAGE_ROOTFS}${sysconfdir}/shadow" || \
            bbfatal "pynq password is not locked with '*' in /etc/shadow"
    fi
    grep -qx 'DROPBEAR_EXTRA_ARGS="-w -s -g"' "${IMAGE_ROOTFS}${sysconfdir}/default/dropbear" || \
        bbfatal "Unexpected /etc/default/dropbear configuration"
    test ! -e "${IMAGE_ROOTFS}${bindir}/pynq-axi-check" || \
        bbfatal "/dev/mem bench tool pynq-axi-check must not be in release image"
    test -x "${IMAGE_ROOTFS}${bindir}/pynq-axi-sysfs-check" || \
        bbfatal "Missing pynq-axi-sysfs-check in release image"
    test -x "${IMAGE_ROOTFS}${bindir}/pynq-sdr-check" || \
        bbfatal "Missing pynq-sdr-check in release image"
    if find "${IMAGE_ROOTFS}${bindir}" "${IMAGE_ROOTFS}${libdir}" -maxdepth 2 -name 'python3*' 2>/dev/null | grep -q .; then
        bbfatal "python3 must not be present in release SDR rootfs"
    fi
}

ROOTFS_POSTPROCESS_COMMAND:append = "; pynq_configure_release_security;"
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-core/images/pynq-z1-spl-image.bb"
require recipes-core/images/pynq-z1-mainline-image.bb

SUMMARY = "Experimental PYNQ-Z1 image with custom SPL, U-Boot, boot script and FIT"

IMAGE_INSTALL:append = " \
    pynq-axi-check pynq-axi-led pynq-z1-axi-led-fpga \
    pynq-sdr-ring pynq-z1-sdr-fpga pynq-z1-linux-dtb pynq-hardening \
    libiio libiio-iiod libiio-tests linuxptp libgpiod-tools \
    i2c-tools spidev-test ethtool rt-tests \
"
IMAGE_FSTYPES += "wic"
IMAGE_BOOT_FILES = "pynq-z1-spl-lab/boot.bin;BOOT.BIN \
    pynq-z1-spl-lab/u-boot.img;u-boot.img \
    pynq-z1-boot-script/boot.scr;boot.scr \
    pynq-z1-fit-lab/image.ub;image.ub"
do_image_wic[depends] += "pynq-u-boot-spl-lab:do_deploy \
    pynq-z1-boot-script:do_deploy pynq-z1-fit-lab:do_deploy"
do_image_wic[file-checksums] = ""

pynq_assert_no_python_spl() {
    if find "${IMAGE_ROOTFS}${bindir}" "${IMAGE_ROOTFS}${libdir}" -maxdepth 2 -name 'python3*' 2>/dev/null | grep -q .; then
        bbfatal "python3 must not be present in target SDR rootfs"
    fi
}
ROOTFS_POSTPROCESS_COMMAND:append = "; pynq_assert_no_python_spl;"
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-core/pynq-ab-update/files/pynq-ab-update.c"
// SPDX-License-Identifier: MIT
/*
 * Atomic A/B slot manager and updater for PYNQ-Z1 SD Verified Boot.
 *
 * Subcommands:
 *   pynq-ab-update status
 *   pynq-ab-update install <rootfs.ext4> <signed-image.ub>
 *   pynq-ab-update commit
 *   pynq-ab-update rollback
 */
#define _GNU_SOURCE
#include <errno.h>
#include <fcntl.h>
#include <linux/fs.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
#include <sys/mount.h>
#include <sys/stat.h>
#include <unistd.h>

#define BOOT_DEV   "/dev/mmcblk0p1"
#define SLOTA_DEV  "/dev/mmcblk0p2"
#define SLOTB_DEV  "/dev/mmcblk0p3"
#define BOOT_MNT   "/run/pynq-ab-boot"
#define CHUNK_SZ   (1024 * 1024)

struct uenv_state {
    char ethaddr[64];
    char active_slot;
    char try_slot;
};

static char detect_booted_slot(void)
{
    char cmdline[1024];
    int fd = open("/proc/cmdline", O_RDONLY | O_CLOEXEC);
    if (fd < 0) {
        perror("open /proc/cmdline");
        exit(1);
    }
    ssize_t n = read(fd, cmdline, sizeof(cmdline) - 1);
    close(fd);
    if (n <= 0) {
        fprintf(stderr, "Empty /proc/cmdline\n");
        exit(1);
    }
    cmdline[n] = '\0';
    if (strstr(cmdline, "root=/dev/mmcblk0p2") != NULL)
        return 'a';
    if (strstr(cmdline, "root=/dev/mmcblk0p3") != NULL)
        return 'b';
    fprintf(stderr, "Unsupported root= in /proc/cmdline: %s", cmdline);
    exit(1);
}

static void parse_uenv(const char *path, struct uenv_state *st)
{
    memset(st, 0, sizeof(*st));
    st->active_slot = 'a';
    st->try_slot = '\0';

    FILE *fp = fopen(path, "re");
    if (!fp)
        return;

    char line[256];
    while (fgets(line, sizeof(line), fp) != NULL) {
        size_t len = strcspn(line, "\r\n");
        line[len] = '\0';
        if (strncmp(line, "board_ethaddr=", 14) == 0) {
            snprintf(st->ethaddr, sizeof(st->ethaddr), "%s", line + 14);
        } else if (strncmp(line, "active_slot=", 12) == 0) {
            if (line[12] == 'a' || line[12] == 'b')
                st->active_slot = line[12];
        } else if (strncmp(line, "try_slot=", 9) == 0) {
            if (line[9] == 'a' || line[9] == 'b')
                st->try_slot = line[9];
        }
    }
    fclose(fp);
}

static void write_uenv_atomic(const char *mnt_dir, const struct uenv_state *st)
{
    char tmp_path[256], dst_path[256], buf[256];
    snprintf(tmp_path, sizeof(tmp_path), "%s/uEnv.txt.tmp", mnt_dir);
    snprintf(dst_path, sizeof(dst_path), "%s/uEnv.txt", mnt_dir);

    int n = 0;
    if (st->ethaddr[0] != '\0')
        n += snprintf(buf + n, sizeof(buf) - (size_t)n, "board_ethaddr=%s\n", st->ethaddr);
    n += snprintf(buf + n, sizeof(buf) - (size_t)n, "active_slot=%c\n", st->active_slot);
    if (st->try_slot == 'a' || st->try_slot == 'b')
        n += snprintf(buf + n, sizeof(buf) - (size_t)n, "try_slot=%c\n", st->try_slot);

    int fd = open(tmp_path, O_WRONLY | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
    if (fd < 0) {
        perror("open uEnv.txt.tmp");
        exit(1);
    }
    if (write(fd, buf, (size_t)n) != n || fsync(fd) != 0) {
        perror("write/fsync uEnv.txt.tmp");
        close(fd);
        exit(1);
    }
    close(fd);

    if (rename(tmp_path, dst_path) != 0) {
        perror("rename uEnv.txt");
        exit(1);
    }
    int dfd = open(mnt_dir, O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (dfd >= 0) {
        fsync(dfd);
        close(dfd);
    }
}

static void mount_boot(int rw)
{
    if (mkdir(BOOT_MNT, 0700) != 0 && errno != EEXIST) {
        perror("mkdir " BOOT_MNT);
        exit(1);
    }

    FILE *fp = fopen("/proc/mounts", "re");
    if (fp) {
        char dev[128], mnt[256], fstype[64], opts[256];
        while (fscanf(fp, "%127s %255s %63s %255s %*d %*d", dev, mnt, fstype, opts) == 4) {
            if (strcmp(dev, BOOT_DEV) == 0) {
                fclose(fp);
                if (rw && strncmp(opts, "ro,", 3) == 0) {
                    if (mount(BOOT_DEV, mnt, NULL, MS_REMOUNT, NULL) != 0) {
                        perror("remount rw " BOOT_DEV);
                        exit(1);
                    }
                }
                if (mount(mnt, BOOT_MNT, NULL, MS_BIND, NULL) != 0) {
                    perror("bind mount " BOOT_MNT);
                    exit(1);
                }
                return;
            }
        }
        fclose(fp);
    }

    unsigned long flags = MS_NOEXEC | MS_NOSUID | MS_NODEV | (rw ? 0UL : MS_RDONLY);
    if (mount(BOOT_DEV, BOOT_MNT, "vfat", flags, NULL) != 0) {
        perror("mount " BOOT_DEV);
        exit(1);
    }
}

static void umount_boot(void)
{
    sync();
    if (umount(BOOT_MNT) != 0) {
        perror("umount " BOOT_MNT);
        exit(1);
    }
}

static void validate_ext4_and_fit(int ext4_fd, uint64_t ext4_sz, int fit_fd, uint64_t fit_sz, uint64_t part_sz)
{
    uint8_t sb[2];
    if (ext4_sz < 2048 || ext4_sz > part_sz) {
        fprintf(stderr, "Invalid ext4 size %llu (partition %llu)\n",
                (unsigned long long)ext4_sz, (unsigned long long)part_sz);
        exit(1);
    }
    if (pread(ext4_fd, sb, 2, 0x438) != 2 || sb[0] != 0x53 || sb[1] != 0xEF) {
        fprintf(stderr, "Input rootfs image is missing ext4 magic (0xEF53)\n");
        exit(1);
    }

    if (fit_sz < 4096 || fit_sz > (32ULL * 1024ULL * 1024ULL)) {
        fprintf(stderr, "Invalid FIT image size %llu\n", (unsigned long long)fit_sz);
        exit(1);
    }
    uint8_t *fit_buf = malloc((size_t)fit_sz);
    if (!fit_buf) {
        perror("malloc fit_buf");
        exit(1);
    }
    if (pread(fit_fd, fit_buf, (size_t)fit_sz, 0) != (ssize_t)fit_sz) {
        perror("pread fit");
        free(fit_buf);
        exit(1);
    }
    if (fit_buf[0] != 0xD0 || fit_buf[1] != 0x0D || fit_buf[2] != 0xFE || fit_buf[3] != 0xED) {
        fprintf(stderr, "Input FIT image is missing FDT magic (0xD00DFEED)\n");
        free(fit_buf);
        exit(1);
    }
    if (memmem(fit_buf, (size_t)fit_sz, "sha256,rsa2048", 14) == NULL) {
        fprintf(stderr, "Refusing unsigned FIT image (missing sha256,rsa2048 signature)\n");
        free(fit_buf);
        exit(1);
    }
    free(fit_buf);
}

static void copy_and_verify_stream(int src_fd, uint64_t sz, int dst_fd, int is_blk, const char *label)
{
    uint8_t *buf_a = malloc(CHUNK_SZ);
    uint8_t *buf_b = malloc(CHUNK_SZ);
    if (!buf_a || !buf_b) {
        perror("malloc");
        exit(1);
    }

    uint64_t off = 0;
    while (off < sz) {
        size_t chunk = (sz - off > CHUNK_SZ) ? CHUNK_SZ : (size_t)(sz - off);
        if (pread(src_fd, buf_a, chunk, (off_t)off) != (ssize_t)chunk) {
            perror("pread src");
            exit(1);
        }
        if (pwrite(dst_fd, buf_a, chunk, (off_t)off) != (ssize_t)chunk) {
            perror("pwrite dst");
            exit(1);
        }
        off += chunk;
    }
    if (fsync(dst_fd) != 0) {
        perror("fsync dst");
        exit(1);
    }
    if (is_blk) {
        (void)ioctl(dst_fd, BLKFLSBUF, 0);
    }
    (void)posix_fadvise(dst_fd, 0, 0, POSIX_FADV_DONTNEED);

    off = 0;
    while (off < sz) {
        size_t chunk = (sz - off > CHUNK_SZ) ? CHUNK_SZ : (size_t)(sz - off);
        if (pread(src_fd, buf_a, chunk, (off_t)off) != (ssize_t)chunk ||
            pread(dst_fd, buf_b, chunk, (off_t)off) != (ssize_t)chunk) {
            perror("pread verify");
            exit(1);
        }
        if (memcmp(buf_a, buf_b, chunk) != 0) {
            fprintf(stderr, "Read-back verification mismatch on %s at offset %llu!\n",
                    label, (unsigned long long)off);
            exit(1);
        }
        off += chunk;
    }
    free(buf_a);
    free(buf_b);
}

static int slot_target_is_bootable(const char *blk_dev, const char *fit_path)
{
    uint8_t sb[2];
    int pfd = open(blk_dev, O_RDONLY | O_CLOEXEC);
    if (pfd < 0)
        return 0;
    int ok_ext4 = (pread(pfd, sb, 2, 0x438) == 2 && sb[0] == 0x53 && sb[1] == 0xEF);
    close(pfd);
    if (!ok_ext4)
        return 0;

    uint8_t hdr[4];
    int ffd = open(fit_path, O_RDONLY | O_CLOEXEC);
    if (ffd < 0)
        return 0;
    int ok_fit = (pread(ffd, hdr, 4, 0) == 4 &&
                  hdr[0] == 0xD0 && hdr[1] == 0x0D && hdr[2] == 0xFE && hdr[3] == 0xED);
    close(ffd);
    return ok_fit;
}

int main(int argc, char **argv)
{
    if (geteuid() != 0) {
        fprintf(stderr, "pynq-ab-update must run as root (via sudo)\n");
        return 1;
    }
    if (argc < 2) {
        fprintf(stderr, "Usage: %s {status|install <rootfs.ext4> <image.ub>|commit|rollback}\n", argv[0]);
        return 2;
    }

    char booted = detect_booted_slot();
    char inactive = (booted == 'a') ? 'b' : 'a';
    const char *inactive_dev = (inactive == 'b') ? SLOTB_DEV : SLOTA_DEV;

    if (strcmp(argv[1], "status") == 0) {
        struct uenv_state st;
        mount_boot(0);
        parse_uenv(BOOT_MNT "/uEnv.txt", &st);
        umount_boot();
        printf("booted_slot=%c inactive_slot=%c active_slot=%c try_slot=%s\n",
               booted, inactive, st.active_slot,
               st.try_slot ? (st.try_slot == 'a' ? "a" : "b") : "none");
        return 0;
    }

    if (strcmp(argv[1], "install") == 0) {
        if (argc != 4) {
            fprintf(stderr, "Usage: %s install <rootfs.ext4> <signed-image.ub>\n", argv[0]);
            return 2;
        }
        int efd = open(argv[2], O_RDONLY | O_CLOEXEC);
        int ffd = open(argv[3], O_RDONLY | O_CLOEXEC);
        if (efd < 0 || ffd < 0) {
            perror("open update inputs");
            return 1;
        }
        struct stat est, fst;
        if (fstat(efd, &est) != 0 || fstat(ffd, &fst) != 0 ||
            !S_ISREG(est.st_mode) || !S_ISREG(fst.st_mode)) {
            fprintf(stderr, "Update inputs must be regular files\n");
            return 1;
        }

        mount_boot(0);
        struct uenv_state pre_st;
        parse_uenv(BOOT_MNT "/uEnv.txt", &pre_st);
        umount_boot();
        if (pre_st.try_slot != '\0' || pre_st.active_slot != booted) {
            fprintf(stderr, "Refusing install while try_slot=%c or active_slot=%c != booted_slot=%c (run commit or rollback first)\n",
                    pre_st.try_slot ? pre_st.try_slot : '-', pre_st.active_slot, booted);
            return 1;
        }

        int pfd = open(inactive_dev, O_RDWR | O_CLOEXEC);
        if (pfd < 0) {
            perror(inactive_dev);
            return 1;
        }
        uint64_t part_sz = 0;
        if (ioctl(pfd, BLKGETSIZE64, &part_sz) != 0) {
            perror("BLKGETSIZE64");
            return 1;
        }

        validate_ext4_and_fit(efd, (uint64_t)est.st_size, ffd, (uint64_t)fst.st_size, part_sz);
        copy_and_verify_stream(efd, (uint64_t)est.st_size, pfd, 1, inactive_dev);
        close(pfd);
        close(efd);

        mount_boot(1);
        struct uenv_state st;
        parse_uenv(BOOT_MNT "/uEnv.txt", &st);

        char fit_tmp[256], fit_dst[256];
        snprintf(fit_tmp, sizeof(fit_tmp), "%s/image_%c.ub.tmp", BOOT_MNT, inactive);
        snprintf(fit_dst, sizeof(fit_dst), "%s/image_%c.ub", BOOT_MNT, inactive);
        int bfd = open(fit_tmp, O_RDWR | O_CREAT | O_TRUNC | O_CLOEXEC, 0644);
        if (bfd < 0) {
            perror(fit_tmp);
            umount_boot();
            return 1;
        }
        copy_and_verify_stream(ffd, (uint64_t)fst.st_size, bfd, 0, fit_tmp);
        close(bfd);
        close(ffd);
        if (rename(fit_tmp, fit_dst) != 0) {
            perror("rename FIT");
            umount_boot();
            return 1;
        }

        st.active_slot = booted;
        st.try_slot = inactive;
        write_uenv_atomic(BOOT_MNT, &st);
        umount_boot();
        printf("Staged verified update into slot %c (%s + image_%c.ub); reboot to trial-boot\n",
               inactive, inactive_dev, inactive);
        return 0;
    }

    if (strcmp(argv[1], "commit") == 0) {
        mount_boot(1);
        struct uenv_state st;
        parse_uenv(BOOT_MNT "/uEnv.txt", &st);
        if (st.try_slot != '\0' && st.try_slot != booted) {
            umount_boot();
            fprintf(stderr, "Cannot commit: booted_slot=%c does not match pending try_slot=%c\n",
                    booted, st.try_slot);
            return 1;
        }
        st.active_slot = booted;
        st.try_slot = '\0';
        write_uenv_atomic(BOOT_MNT, &st);
        umount_boot();
        printf("Committed slot %c as active_slot\n", booted);
        return 0;
    }

    if (strcmp(argv[1], "rollback") == 0) {
        mount_boot(1);
        struct uenv_state st;
        parse_uenv(BOOT_MNT "/uEnv.txt", &st);
        if (st.try_slot != '\0' && booted == st.active_slot) {
            char cleared = st.try_slot;
            st.try_slot = '\0';
            write_uenv_atomic(BOOT_MNT, &st);
            umount_boot();
            printf("Cleared failed pending try_slot=%c; keeping active_slot=%c\n", cleared, booted);
            return 0;
        }
        char target_fit[256];
        snprintf(target_fit, sizeof(target_fit), "%s/image_%c.ub", BOOT_MNT, inactive);
        if (!slot_target_is_bootable(inactive_dev, target_fit)) {
            umount_boot();
            fprintf(stderr, "Refusing rollback: target slot %c (%s / image_%c.ub) is not provisioned\n",
                    inactive, inactive_dev, inactive);
            return 1;
        }
        st.active_slot = inactive;
        st.try_slot = '\0';
        write_uenv_atomic(BOOT_MNT, &st);
        umount_boot();
        printf("Set active_slot=%c for rollback on next reboot\n", inactive);
        return 0;
    }

    fprintf(stderr, "Unknown subcommand: %s\n", argv[1]);
    return 2;
}
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-core/pynq-ab-update/pynq-ab-update_1.0.bb"
SUMMARY = "Atomic A/B slot manager and Verified-Boot updater for PYNQ-Z1"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

SRC_URI = "file://pynq-ab-update.c"
S = "${WORKDIR}"

do_compile() {
    ${CC} ${CFLAGS} ${LDFLAGS} -O2 -Wall -Wextra \
        ${WORKDIR}/pynq-ab-update.c -o ${B}/pynq-ab-update
}

do_install() {
    install -Dm 0755 ${B}/pynq-ab-update ${D}${sbindir}/pynq-ab-update
}
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-core/pynq-axi-check/files/pynq-axi-check.c"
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
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-core/pynq-axi-check/files/pynq-axi-sysfs-check.c"
// SPDX-License-Identifier: MIT
/*
 * Userspace verification tool for the PYNQ-Z1 OpenXC7 M_AXI_GP0 kernel driver.
 * Uses only sysfs, Linux LED class, and /proc/iomem (no /dev/mem access).
 */
#include <fcntl.h>
#include <linux/gpio.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/ioctl.h>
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
    /* Restore software LED control with all LEDs cleanly off */
    write_text(DEV_DIR "/led_hw_mode", "0x0");
    set_leds_mask(0x0U);
    printf("Linux LEDs / inputs: mask=0xA->0x%X, mask=0x5->0x%X, hw_mode=0x%X->0x0, sw=0x%X, btns=0x%X\n",
           l_a, l_b, hw_m, sw, btn);
    if (l_a != 0xAU || l_b != 0x5U || hw_m != 0xFU) {
        fprintf(stderr, "LED class verification failed\n");
        return 1;
    }

    /* Verify RGB PWM LEDs LD4 & LD5 (0..255 duty) and restore to 0 */
    write_text("/sys/class/leds/pynq-z1:red:ld4/brightness", "128");
    write_text("/sys/class/leds/pynq-z1:blue:ld5/brightness", "200");
    uint32_t ld4_r = read_u32("/sys/class/leds/pynq-z1:red:ld4/brightness");
    uint32_t ld5_b = read_u32("/sys/class/leds/pynq-z1:blue:ld5/brightness");
    write_text("/sys/class/leds/pynq-z1:red:ld4/brightness", "0");
    write_text("/sys/class/leds/pynq-z1:blue:ld5/brightness", "0");
    printf("RGB PWM LEDs       : ld4_r=%u/255, ld5_b=%u/255 (restored to 0)\n", ld4_r, ld5_b);
    if (ld4_r != 128U || ld5_b != 200U) {
        fprintf(stderr, "RGB PWM LED verification failed\n");
        return 1;
    }

    /* Verify Audio tone divider (muted) and live 2.50 MHz PDM Microphone frame capture */
    write_text(DEV_DIR "/audio_freq_hz", "440");
    uint32_t aud_hz = read_u32(DEV_DIR "/audio_freq_hz");
    write_text(DEV_DIR "/audio_freq_hz", "0");
    write_text(DEV_DIR "/mic_enable", "1");
    usleep(8000);
    char pdm_buf[64];
    read_text(DEV_DIR "/mic_pdm_density", pdm_buf, sizeof(pdm_buf));
    write_text(DEV_DIR "/mic_enable", "0");
    unsigned int pdm_ones = 0, pdm_seq = 0;
    if (sscanf(pdm_buf, "%u/4096 (seq=%u)", &pdm_ones, &pdm_seq) != 2 || pdm_seq == 0 || pdm_ones > 4096U) {
        fprintf(stderr, "PDM microphone verification failed: '%s'\n", pdm_buf);
        return 1;
    }
    printf("Audio PWM / PDM Mic: tone=%u Hz (muted), mic_pdm=%s\n", aud_hz, pdm_buf);
    if (aud_hz < 438U || aud_hz > 442U) {
        fprintf(stderr, "Audio frequency divider mismatch: %u\n", aud_hz);
        return 1;
    }

    /* Verify Zynq XADC die temperature & DDR3 rail and PS/EMIO peripheral nodes */
    if (access("/sys/bus/iio/devices/iio:device0/in_temp0_raw", R_OK) == 0) {
        char raw_s[32], off_s[32], scl_s[32], ddr_raw_s[32], ddr_scl_s[32];
        read_text("/sys/bus/iio/devices/iio:device0/in_temp0_raw", raw_s, sizeof(raw_s));
        read_text("/sys/bus/iio/devices/iio:device0/in_temp0_offset", off_s, sizeof(off_s));
        read_text("/sys/bus/iio/devices/iio:device0/in_temp0_scale", scl_s, sizeof(scl_s));
        read_text("/sys/bus/iio/devices/iio:device0/in_voltage5_vccoddr_raw", ddr_raw_s, sizeof(ddr_raw_s));
        read_text("/sys/bus/iio/devices/iio:device0/in_voltage5_vccoddr_scale", ddr_scl_s, sizeof(ddr_scl_s));
        double temp_c = ((strtod(raw_s, NULL) + strtod(off_s, NULL)) * strtod(scl_s, NULL)) / 1000.0;
        double vddr_v = (strtod(ddr_raw_s, NULL) * strtod(ddr_scl_s, NULL)) / 1000.0;
        printf("Zynq XADC telemetry: die_temp=%.1f C, VCCODDR=%.3f V\n", temp_c, vddr_v);
    }

    int gfd = open("/dev/gpiochip0", O_RDONLY);
    if (gfd >= 0) {
        struct gpiochip_info cinfo;
        struct gpio_v2_line_info linfo;
        memset(&cinfo, 0, sizeof(cinfo));
        memset(&linfo, 0, sizeof(linfo));
        linfo.offset = 54; /* EMIO[0] = PMOD JA0 */
        if (ioctl(gfd, GPIO_GET_CHIPINFO_IOCTL, &cinfo) == 0 &&
            ioctl(gfd, GPIO_V2_GET_LINEINFO_IOCTL, &linfo) == 0) {
            printf("PS/EMIO buses      : gpiochip0=%u lines (line54='%s'), usb1=%s, wdt=%s, i2c0=%s, i2c1=%s, spi0=%s, ttyPS1=%s\n",
                   cinfo.lines, linfo.name,
                   access("/sys/bus/usb/devices/usb1", F_OK) == 0 ? "ok" : "n/a",
                   access("/dev/watchdog0", F_OK) == 0 ? "ok" : "n/a",
                   access("/dev/i2c-0", F_OK) == 0 ? "ok" : "n/a",
                   access("/dev/i2c-1", F_OK) == 0 ? "ok" : "n/a",
                   access("/dev/spidev0.0", F_OK) == 0 ? "ok" : "n/a",
                   access("/dev/ttyPS1", F_OK) == 0 ? "ok" : "n/a");
        }
        close(gfd);
    }

    read_text(PROC_IRQ, buf, sizeof(buf));
    if (strstr(buf, "40000000.axi-led-ctrl") == NULL) {
        fprintf(stderr, "Missing 40000000.axi-led-ctrl registration in /proc/interrupts\n");
        return 1;
    }

    /* Isolate bit 6 (software self-test) during trigger so concurrent BTN/SW bounce cannot race last_events */
    write_text(DEV_DIR "/irq_enable", "0x40");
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
    /* Enable all 7 interrupt sources (SW0..1, BTN0..3, SW_TRIG) after self-test */
    write_text(DEV_DIR "/irq_enable", "0x7f");
    printf("PL->PS IRQ_F2P     : irq_count %u -> %u, last_events=0x%02X, poll=POLLPRI\n",
           c_before, c_after, last_ev);
    if (c_after < c_before + 1U || (last_ev & 0x40U) == 0U) {
        fprintf(stderr, "PL->PS IRQ_F2P count/event mismatch\n");
        return 1;
    }

    printf("PASS: Kernel driver + DT overlay + IRQ_F2P verified via sysfs/LED class (no /dev/mem)!\n");
    return 0;
}
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-core/pynq-axi-check/files/pynq-sdr-check.c"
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
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-core/pynq-axi-check/pynq-axi-check_1.0.bb"
SUMMARY = "Diagnostic tools for PYNQ-Z1 OpenXC7 M_AXI_GP0 and DIY SDR S_AXI_HP0 peripherals"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

FILESEXTRAPATHS:prepend := "${THISDIR}/files:${THISDIR}/../../recipes-kernel/pynq-sdr-ring/files:"

SRC_URI = "file://pynq-axi-check.c \
    file://pynq-axi-sysfs-check.c \
    file://pynq-sdr-check.c \
    file://pynq_sdr_ring_uapi.h"
S = "${WORKDIR}"
SOURCE_DATE_EPOCH = "${SOURCE_DATE_EPOCH_FALLBACK}"

do_compile() {
    ${CC} ${CFLAGS} ${LDFLAGS} -O2 -Wall -Wextra \
        ${WORKDIR}/pynq-axi-check.c -o ${B}/pynq-axi-check
    ${CC} ${CFLAGS} ${LDFLAGS} -O2 -Wall -Wextra \
        ${WORKDIR}/pynq-axi-sysfs-check.c -o ${B}/pynq-axi-sysfs-check
    ${CC} ${CFLAGS} ${LDFLAGS} -I${WORKDIR} -O2 -Wall -Wextra \
        ${WORKDIR}/pynq-sdr-check.c -o ${B}/pynq-sdr-check
}

PACKAGES =+ "${PN}-sysfs"
FILES:${PN}-sysfs = "${bindir}/pynq-axi-sysfs-check ${bindir}/pynq-sdr-check"
RDEPENDS:${PN} += "${PN}-sysfs"

do_install() {
    install -Dm 0755 ${B}/pynq-axi-check ${D}${bindir}/pynq-axi-check
    install -Dm 0755 ${B}/pynq-axi-sysfs-check ${D}${bindir}/pynq-axi-sysfs-check
    install -Dm 0755 ${B}/pynq-sdr-check ${D}${bindir}/pynq-sdr-check
}
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-core/pynq-hardening/files/90-pynq-hardening.conf"
# Kernel and IPv4 hardening defaults for PYNQ-Z1 release profile
kernel.dmesg_restrict = 1
kernel.kptr_restrict = 2
net.ipv4.conf.all.rp_filter = 1
net.ipv4.conf.default.rp_filter = 1
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-core/pynq-hardening/files/pynq-operator.sudoers"
Defaults env_reset
Defaults secure_path="/usr/sbin:/usr/bin:/sbin:/bin"
pynq ALL=(root) NOPASSWD: /usr/sbin/pynq-ab-update, /sbin/modprobe pynq-fpga-ovl, /sbin/modprobe pynq-fpga-ovl dtbo=pynq-z1-axi-led.dtbo, /sbin/modprobe pynq-fpga-ovl dtbo=pynq-z1-sdr.dtbo, /sbin/rmmod pynq-fpga-ovl, /sbin/rmmod pynq-axi-led, /sbin/rmmod pynq-sdr-ring, /sbin/reboot
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-core/pynq-hardening/files/pynq-sysctl"
#!/bin/sh
### BEGIN INIT INFO
# Provides:          pynq-sysctl
# Required-Start:    mountvirtfs
# Required-Stop:
# Default-Start:     S
# Default-Stop:
# Short-Description: Apply PYNQ-Z1 kernel and network hardening sysctls
### END INIT INFO

CONF="/etc/sysctl.d/90-pynq-hardening.conf"

case "$1" in
    start|restart|reload)
        test -r "$CONF" || exit 1
        /sbin/sysctl -q -p "$CONF"
        ;;
    stop)
        exit 0
        ;;
    *)
        echo "Usage: $0 {start|stop|restart|reload}" >&2
        exit 1
        ;;
esac
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-core/pynq-hardening/pynq-hardening_1.0.bb"
SUMMARY = "SysVinit kernel and network sysctl hardening for PYNQ-Z1 release profile"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

SRC_URI = "file://90-pynq-hardening.conf \
    file://pynq-sysctl \
    file://pynq-operator.sudoers"

S = "${WORKDIR}"

inherit update-rc.d

INITSCRIPT_NAME = "pynq-sysctl"
INITSCRIPT_PARAMS = "start 38 S ."

CONFFILES:${PN} = "${sysconfdir}/sysctl.d/90-pynq-hardening.conf \
    ${sysconfdir}/sudoers.d/pynq-operator"

do_install() {
    install -Dm 0644 ${WORKDIR}/90-pynq-hardening.conf \
        ${D}${sysconfdir}/sysctl.d/90-pynq-hardening.conf
    install -Dm 0755 ${WORKDIR}/pynq-sysctl \
        ${D}${sysconfdir}/init.d/pynq-sysctl
    install -d -m 0750 ${D}${sysconfdir}/sudoers.d
    install -m 0440 ${WORKDIR}/pynq-operator.sudoers \
        ${D}${sysconfdir}/sudoers.d/pynq-operator
}
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-core/pynq-ntpd/files/pynq-ntpd"
#!/bin/sh

### BEGIN INIT INFO
# Provides:          pynq-ntpd
# Required-Start:    $network
# Required-Stop:
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: Start the PYNQ-Z1 NTP client
### END INIT INFO

DAEMON=${DAEMON:-/usr/sbin/ntpd}
PIDFILE=${PIDFILE:-/run/pynq-ntpd.pid}
DEFAULTS=${DEFAULTS:-/etc/default/pynq-ntpd}

case "$1" in
    start)
        test -x "$DAEMON" || exit 1
        test -r "$DEFAULTS" || exit 1
        # shellcheck source=/dev/null
        . "$DEFAULTS"
        test -n "$NTPD_SERVERS" || exit 1
        set -f
        set -- -n
        for server in $NTPD_SERVERS; do
            set -- "$@" -p "$server"
        done
        start-stop-daemon -S -q -o -b -m -p "$PIDFILE" -x "$DAEMON" -- "$@"
        ;;
    stop)
        start-stop-daemon -K -q -o -p "$PIDFILE" -x "$DAEMON" || exit $?
        rm -f "$PIDFILE"
        ;;
    restart)
        "$0" stop && "$0" start
        ;;
    *)
        echo "Usage: $0 {start|stop|restart}" >&2
        exit 1
        ;;
esac
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-core/pynq-ntpd/files/pynq-ntpd.default"
NTPD_SERVERS="0.pool.ntp.org 1.pool.ntp.org 2.pool.ntp.org 3.pool.ntp.org"
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-core/pynq-ntpd/pynq-ntpd_1.0.bb"
SUMMARY = "NTP client startup for PYNQ-Z1"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

SRC_URI = "file://pynq-ntpd \
           file://pynq-ntpd.default"

S = "${WORKDIR}"

inherit update-rc.d

INITSCRIPT_NAME = "pynq-ntpd"
INITSCRIPT_PARAMS = "start 60 2 3 4 5 . stop 20 0 1 6 ."

RDEPENDS:${PN} = "busybox"
CONFFILES:${PN} = "${sysconfdir}/default/pynq-ntpd"

do_install() {
    install -d ${D}${sysconfdir}/init.d ${D}${sysconfdir}/default
    install -m 0755 ${WORKDIR}/pynq-ntpd ${D}${sysconfdir}/init.d/pynq-ntpd
    install -m 0644 ${WORKDIR}/pynq-ntpd.default ${D}${sysconfdir}/default/pynq-ntpd
}
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-core/util-linux/files/0001-lsfd-parenthesize-bsearch-key.patch"
From: PYNQ-Z1 Yocto layer
Subject: [PATCH] lsfd: parenthesize compound literal in bsearch call

The trailing comma in the compound literal is interpreted as a macro
argument separator when the host libc defines bsearch as a macro. Group the
literal so that the call also compiles with glibc 2.43.

Upstream-Status: Pending

--- a/misc-utils/lsfd.c
+++ b/misc-utils/lsfd.c
@@ -1569,7 +1569,7 @@ static void mark_poll_fds_as_multiplexed(pid_t pid, struct proc *proc,
 		struct file *file = list_entry(f, struct file, files);
 		if (is_opened_file(file) && !file->multiplexed) {
 			int fd = file->association;
-			if (bsearch(&(struct pollfd){.fd = fd,}, local.iov_base,
+			if (bsearch(&((struct pollfd){.fd = fd,}), local.iov_base,
 				    nfds, sizeof(struct pollfd), pollfdcmp))
 				file->multiplexed = 1;
 		}
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-core/util-linux/util-linux_2.40.4.bbappend"
FILESEXTRAPATHS:prepend := "${THISDIR}/files:"

SRC_URI:append:class-native = "${@'' if 'pynqz1' in d.getVar('BBFILE_COLLECTIONS').split() else ' file://0001-lsfd-parenthesize-bsearch-key.patch'}"
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-devtools/bootgen/bootgen_2026.1.bbappend"
FILESEXTRAPATHS:prepend := "${THISDIR}/files:"

SRC_URI:append:class-native = "${@'' if 'pynqz1' in d.getVar('BBFILE_COLLECTIONS').split() else ' file://0001-cdo-load-cast-raw-data-to-char-pointer.patch'}"
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-devtools/bootgen/files/0001-cdo-load-cast-raw-data-to-char-pointer.patch"
From: PYNQ-Z1 Yocto layer
Subject: [PATCH] cdo-load: convert raw word buffer to byte pointer

The buffer loader uses a char pointer to read the decoded raw data. Convert
the uint32_t pointer explicitly so that the assignment compiles with GCC 15.

Upstream-Status: Pending

--- a/utils/src/cdo-load.c
+++ b/utils/src/cdo-load.c
@@ -137,7 +137,7 @@ CdoSequence * cdoseq_load_cdo_from_buffer(char * data, size_t size) {
     if (data == NULL) goto done;
     raw = cdoraw_decode(data, size);
     if (raw != NULL) {
-        data = raw->data;
+        data = (char *)raw->data;
         size = raw->size;
     }
     if (is_cdo_data(data, size)) {
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-kernel/linux/files/0001-iio-adc-xilinx-xadc-expose-vaux-extend-names.patch"
From 0000000000000000000000000000000000000000 Mon Sep 17 00:00:00 2001
From: Mykola Fedchyk <nick@fedchik.org.ua>
Date: Tue, 8 Dec 2026 07:55:00 +0200
Subject: [PATCH] iio: adc: xilinx-xadc: expose vauxN names and fix
 simultaneous-mode idle mask

SPDX-License-Identifier: GPL-2.0-only

1. Populate chan->channel and chan->extend_name ("vpvn" / "vaux0".."vaux15")
   for DT xlnx,channels nodes so sysfs and iiod expose in_voltage*_vauxN_raw.
2. Fold upper VAUX bits in xadc_postdisable() for simultaneous mode so
   unpaired upper channels (such as VAUX15 on PYNQ-Z1) are scanned.

Upstream-Status: Inappropriate [BSP hardware integration fix]
Signed-off-by: Mykola Fedchyk <nick@fedchik.org.ua>
---
--- a/drivers/iio/adc/xilinx-xadc-core.c
+++ b/drivers/iio/adc/xilinx-xadc-core.c
@@ -9,6 +9,12 @@
  *  - XADC hardmacro: Xilinx UG480
  *  - ZYNQ XADC interface: Xilinx UG585
  *  - AXI XADC interface: Xilinx PG019
+ *
+ * Modified 2026-12-08 by Mykola Fedchyk <nick@fedchik.org.ua>:
+ *  - Expose canonical extend_name ("vpvn", "vaux0".."vaux15") and channel
+ *    indices for Device Tree xlnx,channels nodes in sysfs and iiod.
+ *  - Fold upper VAUX scan-mask bits into lower bits in xadc_postdisable()
+ *    when XADC_CONF1_SEQ_SIMULTANEOUS is active.
  */
 
 #include <linux/clk.h>
@@ -829,6 +835,9 @@
 	 * mode for dual external mux configurations, continuous otherwise.
 	 */
 	seq_mode = xadc_get_seq_mode(xadc, scan_mask);
+	if (seq_mode == XADC_CONF1_SEQ_SIMULTANEOUS)
+		scan_mask = (scan_mask & 0xffffUL) |
+			    (((scan_mask >> 8) | scan_mask) & 0xff0000UL);
 
 	/* Enable all channels and calibration */
 	ret = xadc_write_adc_reg(xadc, XADC_REG_SEQ(0), scan_mask & 0xffff);
@@ -1274,11 +1283,21 @@
 			chan->scan_type.sign = 's';
 
 		if (reg == 0) {
+			chan->channel = 8;
 			chan->scan_index = 11;
 			chan->address = XADC_REG_VPVN;
+			chan->extend_name = "vpvn";
 		} else {
+			chan->channel = 8 + reg;
 			chan->scan_index = 15 + reg;
 			chan->address = XADC_REG_VAUX(reg - 1);
+			chan->extend_name = devm_kasprintf(dev, GFP_KERNEL,
+							   "vaux%u", reg - 1);
+			if (!chan->extend_name) {
+				fwnode_handle_put(child);
+				fwnode_handle_put(chan_node);
+				return -ENOMEM;
+			}
 		}
 		num_channels++;
 		chan++;
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-kernel/linux/files/pynq-fpga.cfg"
CONFIG_FPGA=y
CONFIG_FPGA_MGR_ZYNQ_FPGA=y
CONFIG_FPGA_BRIDGE=y
CONFIG_FPGA_REGION=y
CONFIG_OF_FPGA_REGION=y
CONFIG_OF_OVERLAY=y
CONFIG_STRICT_DEVMEM=y
CONFIG_IO_STRICT_DEVMEM=y
CONFIG_EXPERT=y
CONFIG_PREEMPT_RT=y
CONFIG_HIGH_RES_TIMERS=y
CONFIG_IIO=y
CONFIG_XILINX_XADC=y
CONFIG_IIO_BUFFER=y
CONFIG_IIO_KFIFO_BUF=y
CONFIG_IIO_TRIGGERED_BUFFER=y
CONFIG_SPI_SPIDEV=y
CONFIG_I2C_CHARDEV=y
CONFIG_GPIO_CDEV=y
CONFIG_PTP_1588_CLOCK=y
CONFIG_PPS=y
CONFIG_PPS_CLIENT_GPIO=y
CONFIG_CADENCE_WATCHDOG=y
CONFIG_USB_HID=y
CONFIG_HID_GENERIC=y
CONFIG_USB_ACM=y
CONFIG_USB_SERIAL=y
CONFIG_USB_SERIAL_FTDI_SIO=y
CONFIG_USB_SERIAL_CP210X=y
CONFIG_USB_SERIAL_CH341=y
CONFIG_USB_SERIAL_PL2303=y
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-kernel/linux/linux-pynq-mainline_7.3.7.bb"
SUMMARY = "Upstream stable Linux for PYNQ-Z1 experiments"
LICENSE = "GPL-2.0-only"
LIC_FILES_CHKSUM = "file://COPYING;md5=6bc538ed5bd9a7fc9398086aedcd7e46"

FILESEXTRAPATHS:prepend := "${THISDIR}/files:"
SRC_URI = "https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-${PV}.tar.xz \
    file://0001-iio-adc-xilinx-xadc-expose-vaux-extend-names.patch \
    file://pynq-fpga.cfg"
SRC_URI[sha256sum] = "c4cbb90c12f90d59e49320b9ab0b5e7b7de0c15dd56ede5bc0c81ba16b30e59d"
LINUX_VERSION = "${PV}"
COMPATIBLE_MACHINE = "^pynq-z1$"

inherit kernel

S = "${WORKDIR}/linux-${PV}"
DEPENDS += "openssl-native util-linux-native pigz-native"
EXTRA_OEMAKE += 'KGZIP="pigz -p 1"'
KERNEL_IMAGETYPE = "zImage"
KERNEL_DEVICETREE = ""
KERNEL_CONFIG_COMMAND = "oe_runmake -C ${S} O=${B} multi_v7_defconfig"

do_configure:append() {
    ${S}/scripts/kconfig/merge_config.sh -m -O ${B} ${B}/.config ${WORKDIR}/pynq-fpga.cfg
    oe_runmake -C ${S} O=${B} olddefconfig
    for sym in \
        CONFIG_FPGA_MGR_ZYNQ_FPGA \
        CONFIG_OF_FPGA_REGION \
        CONFIG_OF_OVERLAY \
        CONFIG_STRICT_DEVMEM \
        CONFIG_IO_STRICT_DEVMEM \
        CONFIG_EXPERT \
        CONFIG_PREEMPT_RT \
        CONFIG_HIGH_RES_TIMERS \
        CONFIG_IIO \
        CONFIG_XILINX_XADC \
        CONFIG_IIO_BUFFER \
        CONFIG_IIO_KFIFO_BUF \
        CONFIG_IIO_TRIGGERED_BUFFER \
        CONFIG_SPI_SPIDEV \
        CONFIG_I2C_CHARDEV \
        CONFIG_GPIO_CDEV \
        CONFIG_PTP_1588_CLOCK \
        CONFIG_PPS \
        CONFIG_PPS_CLIENT_GPIO
    do
        grep -q "^${sym}=y" ${B}/.config || \
            bbfatal "${sym} was not enabled in final kernel .config"
    done
}
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-kernel/pynq-axi-led/files/Makefile"
obj-m := pynq-axi-led.o pynq-fpga-ovl.o
pynq-axi-led-y := pynq_axi_led.o
pynq-fpga-ovl-y := pynq_fpga_ovl.o

SRC := $(shell pwd)

all:
	$(MAKE) -C $(KERNEL_SRC) M=$(SRC) modules

modules_install:
	$(MAKE) -C $(KERNEL_SRC) M=$(SRC) modules_install

clean:
	rm -f *.o *~ core .depend .*.cmd *.ko *.mod *.mod.c
	rm -f Module.markers Module.symvers modules.order
	rm -rf .tmp_versions Modules.symvers
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-kernel/pynq-axi-led/files/pynq_axi_led.c"
// SPDX-License-Identifier: GPL-2.0-only
/*
 * Platform driver for the PYNQ-Z1 OpenXC7 M_AXI_GP0 register peripheral.
 */

#include <linux/clk.h>
#include <linux/device.h>
#include <linux/interrupt.h>
#include <linux/io.h>
#include <linux/kernel.h>
#include <linux/leds.h>
#include <linux/mod_devicetable.h>
#include <linux/module.h>
#include <linux/platform_device.h>
#include <linux/spinlock.h>
#include <linux/sysfs.h>

#define PYNQ_AXI_REG_ID         0x00U
#define PYNQ_AXI_REG_CTRL       0x04U
#define PYNQ_AXI_REG_STATUS     0x08U
#define PYNQ_AXI_REG_COUNT      0x0CU
#define PYNQ_AXI_REG_SCRATCH    0x10U
#define PYNQ_AXI_REG_IRQ_EN     0x14U
#define PYNQ_AXI_REG_IRQ_STAT   0x18U
#define PYNQ_AXI_REG_IRQ_TRIG   0x1CU
#define PYNQ_AXI_REG_RGB4       0x20U
#define PYNQ_AXI_REG_RGB5       0x24U
#define PYNQ_AXI_REG_AUDIO_CTRL 0x28U
#define PYNQ_AXI_REG_PDM_MIC    0x2CU

#define PYNQ_AXI_ID_EXPECTED    0x50594E31U
#define PYNQ_AXI_NUM_LEDS       4
#define PYNQ_AXI_NUM_RGB_CHANS  6
#define PYNQ_AXI_IRQ_ALL        0x7fU
#define PYNQ_AXI_AUD_BASE_HZ    1562500U

struct pynq_axi_led_chan {
	struct led_classdev cdev;
	struct pynq_axi_led_priv *priv;
	unsigned int idx;
	u32 reg_off;
	unsigned int shift;
	bool is_pwm;
	char name[32];
};

struct pynq_axi_led_priv {
	struct device *dev;
	void __iomem *base;
	struct clk *clk;
	raw_spinlock_t lock;
	int irq;
	u32 id_val;
	u64 irq_count;
	u32 last_irq_events;
	struct pynq_axi_led_chan leds[PYNQ_AXI_NUM_LEDS + PYNQ_AXI_NUM_RGB_CHANS];
};

static void pynq_axi_led_brightness_set(struct led_classdev *led_cdev,
					enum led_brightness value)
{
	struct pynq_axi_led_chan *chan =
		container_of(led_cdev, struct pynq_axi_led_chan, cdev);
	struct pynq_axi_led_priv *priv = chan->priv;
	unsigned long flags;
	u32 reg_val;

	raw_spin_lock_irqsave(&priv->lock, flags);
	if (chan->is_pwm) {
		u32 duty = min_t(u32, (u32)value, 255U);

		reg_val = readl(priv->base + chan->reg_off);
		reg_val &= ~(0xffU << chan->shift);
		reg_val |= duty << chan->shift;
		writel(reg_val, priv->base + chan->reg_off);
	} else {
		u32 bit = BIT(chan->idx);
		u32 ovr = BIT(chan->idx + 4);

		reg_val = readl(priv->base + PYNQ_AXI_REG_CTRL);
		reg_val |= ovr;
		if (value != LED_OFF)
			reg_val |= bit;
		else
			reg_val &= ~bit;
		writel(reg_val, priv->base + PYNQ_AXI_REG_CTRL);
	}
	raw_spin_unlock_irqrestore(&priv->lock, flags);
}

static enum led_brightness
pynq_axi_led_brightness_get(struct led_classdev *led_cdev)
{
	struct pynq_axi_led_chan *chan =
		container_of(led_cdev, struct pynq_axi_led_chan, cdev);

	if (chan->is_pwm) {
		u32 reg_val = readl(chan->priv->base + chan->reg_off);

		return (enum led_brightness)((reg_val >> chan->shift) & 0xffU);
	}

	return (readl(chan->priv->base + PYNQ_AXI_REG_STATUS) & BIT(chan->idx))
		? LED_ON : LED_OFF;
}

static ssize_t device_id_show(struct device *dev, struct device_attribute *attr,
			      char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	u32 id = priv->id_val;

	return sysfs_emit(buf, "0x%08x (%c%c%c%c)\n", id,
			  (id >> 24) & 0xff, (id >> 16) & 0xff,
			  (id >> 8) & 0xff, id & 0xff);
}
static DEVICE_ATTR_RO(device_id);

static ssize_t fclk_hz_show(struct device *dev, struct device_attribute *attr,
			    char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);

	return sysfs_emit(buf, "%lu\n", clk_get_rate(priv->clk));
}
static DEVICE_ATTR_RO(fclk_hz);

static ssize_t cycle_count_show(struct device *dev,
				struct device_attribute *attr, char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);

	return sysfs_emit(buf, "%u\n", readl(priv->base + PYNQ_AXI_REG_COUNT));
}
static DEVICE_ATTR_RO(cycle_count);

static ssize_t led_state_show(struct device *dev, struct device_attribute *attr,
			      char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);

	return sysfs_emit(buf, "0x%x\n",
			  readl(priv->base + PYNQ_AXI_REG_STATUS) & 0xfU);
}
static DEVICE_ATTR_RO(led_state);

static ssize_t switches_show(struct device *dev, struct device_attribute *attr,
			     char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	u32 st = readl(priv->base + PYNQ_AXI_REG_STATUS);

	return sysfs_emit(buf, "0x%x\n", (st >> 4) & 0x3U);
}
static DEVICE_ATTR_RO(switches);

static ssize_t buttons_show(struct device *dev, struct device_attribute *attr,
			    char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	u32 st = readl(priv->base + PYNQ_AXI_REG_STATUS);

	return sysfs_emit(buf, "0x%x\n", (st >> 6) & 0xfU);
}
static DEVICE_ATTR_RO(buttons);

static ssize_t led_hw_mode_show(struct device *dev,
				struct device_attribute *attr, char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	u32 ctrl = readl(priv->base + PYNQ_AXI_REG_CTRL);

	return sysfs_emit(buf, "0x%x\n", (~(ctrl >> 4)) & 0xfU);
}

static ssize_t led_hw_mode_store(struct device *dev,
				 struct device_attribute *attr,
				 const char *buf, size_t count)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	unsigned long flags;
	u32 hw_mask, ctrl;
	int ret;

	ret = kstrtou32(buf, 0, &hw_mask);
	if (ret)
		return ret;
	if (hw_mask > 0xfU)
		return -EINVAL;

	raw_spin_lock_irqsave(&priv->lock, flags);
	ctrl = readl(priv->base + PYNQ_AXI_REG_CTRL);
	ctrl &= ~0xf0U;
	ctrl |= ((~hw_mask) & 0xfU) << 4;
	writel(ctrl, priv->base + PYNQ_AXI_REG_CTRL);
	raw_spin_unlock_irqrestore(&priv->lock, flags);

	return count;
}
static DEVICE_ATTR_RW(led_hw_mode);

static ssize_t scratch_show(struct device *dev, struct device_attribute *attr,
			    char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);

	return sysfs_emit(buf, "0x%08x\n",
			  readl(priv->base + PYNQ_AXI_REG_SCRATCH));
}

static ssize_t scratch_store(struct device *dev, struct device_attribute *attr,
			     const char *buf, size_t count)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	u32 val;
	int ret;

	ret = kstrtou32(buf, 0, &val);
	if (ret)
		return ret;
	writel(val, priv->base + PYNQ_AXI_REG_SCRATCH);
	return count;
}
static DEVICE_ATTR_RW(scratch);

static ssize_t irq_count_show(struct device *dev, struct device_attribute *attr,
			      char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	unsigned long flags;
	u64 cnt;

	raw_spin_lock_irqsave(&priv->lock, flags);
	cnt = priv->irq_count;
	raw_spin_unlock_irqrestore(&priv->lock, flags);

	return sysfs_emit(buf, "%llu\n", cnt);
}
static DEVICE_ATTR_RO(irq_count);

static ssize_t irq_last_events_show(struct device *dev,
				    struct device_attribute *attr, char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	unsigned long flags;
	u32 ev;

	raw_spin_lock_irqsave(&priv->lock, flags);
	ev = priv->last_irq_events;
	raw_spin_unlock_irqrestore(&priv->lock, flags);

	return sysfs_emit(buf, "0x%02x\n", ev);
}
static DEVICE_ATTR_RO(irq_last_events);

static ssize_t irq_enable_show(struct device *dev,
			       struct device_attribute *attr, char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);

	return sysfs_emit(buf, "0x%02x\n",
			  readl(priv->base + PYNQ_AXI_REG_IRQ_EN) & PYNQ_AXI_IRQ_ALL);
}

static ssize_t irq_enable_store(struct device *dev,
				struct device_attribute *attr,
				const char *buf, size_t count)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	unsigned long flags;
	u32 val;
	int ret;

	ret = kstrtou32(buf, 0, &val);
	if (ret)
		return ret;
	if (val > PYNQ_AXI_IRQ_ALL)
		return -EINVAL;

	raw_spin_lock_irqsave(&priv->lock, flags);
	writel(val, priv->base + PYNQ_AXI_REG_IRQ_EN);
	raw_spin_unlock_irqrestore(&priv->lock, flags);
	return count;
}
static DEVICE_ATTR_RW(irq_enable);

static ssize_t irq_trigger_store(struct device *dev,
				 struct device_attribute *attr,
				 const char *buf, size_t count)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	unsigned long flags;
	u32 val;
	int ret;

	ret = kstrtou32(buf, 0, &val);
	if (ret)
		return ret;
	if (val == 0 || val > PYNQ_AXI_IRQ_ALL)
		return -EINVAL;

	raw_spin_lock_irqsave(&priv->lock, flags);
	writel(val, priv->base + PYNQ_AXI_REG_IRQ_TRIG);
	raw_spin_unlock_irqrestore(&priv->lock, flags);
	return count;
}
static DEVICE_ATTR_WO(irq_trigger);

static ssize_t audio_enable_show(struct device *dev,
				 struct device_attribute *attr, char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);

	return sysfs_emit(buf, "%u\n",
			  readl(priv->base + PYNQ_AXI_REG_AUDIO_CTRL) & 0x1U);
}

static ssize_t audio_enable_store(struct device *dev,
				  struct device_attribute *attr,
				  const char *buf, size_t count)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	unsigned long flags;
	bool en;
	u32 val;
	int ret;

	ret = kstrtobool(buf, &en);
	if (ret)
		return ret;

	raw_spin_lock_irqsave(&priv->lock, flags);
	val = readl(priv->base + PYNQ_AXI_REG_AUDIO_CTRL);
	if (en)
		val |= BIT(0);
	else
		val &= ~BIT(0);
	writel(val, priv->base + PYNQ_AXI_REG_AUDIO_CTRL);
	raw_spin_unlock_irqrestore(&priv->lock, flags);
	return count;
}
static DEVICE_ATTR_RW(audio_enable);

static ssize_t audio_freq_hz_show(struct device *dev,
				  struct device_attribute *attr, char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	u32 half_div = readl(priv->base + PYNQ_AXI_REG_AUDIO_CTRL) >> 16;

	if (half_div == 0)
		return sysfs_emit(buf, "0\n");

	return sysfs_emit(buf, "%u\n",
			  DIV_ROUND_CLOSEST(PYNQ_AXI_AUD_BASE_HZ, 2U * half_div));
}

static ssize_t audio_freq_hz_store(struct device *dev,
				   struct device_attribute *attr,
				   const char *buf, size_t count)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	unsigned long flags;
	u32 hz, half_div = 0, val;
	int ret;

	ret = kstrtou32(buf, 0, &hz);
	if (ret)
		return ret;
	if (hz != 0) {
		if (hz < 12U || hz > 20000U)
			return -EINVAL;
		half_div = clamp_t(u32,
				   DIV_ROUND_CLOSEST(PYNQ_AXI_AUD_BASE_HZ, 2U * hz),
				   1U, 0xffffU);
	}

	raw_spin_lock_irqsave(&priv->lock, flags);
	val = readl(priv->base + PYNQ_AXI_REG_AUDIO_CTRL) & 0x0000ffffU;
	val |= half_div << 16;
	writel(val, priv->base + PYNQ_AXI_REG_AUDIO_CTRL);
	raw_spin_unlock_irqrestore(&priv->lock, flags);
	return count;
}
static DEVICE_ATTR_RW(audio_freq_hz);

static ssize_t mic_enable_show(struct device *dev,
			       struct device_attribute *attr, char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);

	return sysfs_emit(buf, "%u\n",
			  (readl(priv->base + PYNQ_AXI_REG_AUDIO_CTRL) >> 1) & 0x1U);
}

static ssize_t mic_enable_store(struct device *dev,
				struct device_attribute *attr,
				const char *buf, size_t count)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	unsigned long flags;
	bool en;
	u32 val;
	int ret;

	ret = kstrtobool(buf, &en);
	if (ret)
		return ret;

	raw_spin_lock_irqsave(&priv->lock, flags);
	val = readl(priv->base + PYNQ_AXI_REG_AUDIO_CTRL);
	if (en)
		val |= BIT(1);
	else
		val &= ~BIT(1);
	writel(val, priv->base + PYNQ_AXI_REG_AUDIO_CTRL);
	raw_spin_unlock_irqrestore(&priv->lock, flags);
	return count;
}
static DEVICE_ATTR_RW(mic_enable);

static ssize_t mic_pdm_density_show(struct device *dev,
				    struct device_attribute *attr, char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	u32 reg_val = readl(priv->base + PYNQ_AXI_REG_PDM_MIC);

	return sysfs_emit(buf, "%u/4096 (seq=%u)\n",
			  reg_val & 0xffffU, reg_val >> 16);
}
static DEVICE_ATTR_RO(mic_pdm_density);

static struct attribute *pynq_axi_led_attrs[] = {
	&dev_attr_device_id.attr,
	&dev_attr_fclk_hz.attr,
	&dev_attr_cycle_count.attr,
	&dev_attr_led_state.attr,
	&dev_attr_switches.attr,
	&dev_attr_buttons.attr,
	&dev_attr_led_hw_mode.attr,
	&dev_attr_scratch.attr,
	&dev_attr_irq_count.attr,
	&dev_attr_irq_last_events.attr,
	&dev_attr_irq_enable.attr,
	&dev_attr_irq_trigger.attr,
	&dev_attr_audio_enable.attr,
	&dev_attr_audio_freq_hz.attr,
	&dev_attr_mic_enable.attr,
	&dev_attr_mic_pdm_density.attr,
	NULL,
};
ATTRIBUTE_GROUPS(pynq_axi_led);

static irqreturn_t pynq_axi_led_isr_hard(int irq, void *data)
{
	struct pynq_axi_led_priv *priv = data;
	u32 enabled, pending;

	raw_spin_lock(&priv->lock);
	enabled = readl(priv->base + PYNQ_AXI_REG_IRQ_EN) & PYNQ_AXI_IRQ_ALL;
	pending = readl(priv->base + PYNQ_AXI_REG_IRQ_STAT) & enabled;
	if (!pending) {
		raw_spin_unlock(&priv->lock);
		return IRQ_NONE;
	}
	writel(pending, priv->base + PYNQ_AXI_REG_IRQ_STAT);
	/* Readback flushes posted M_AXI_GP0 write so IRQF2P[0] drops before GIC EOI */
	(void)readl(priv->base + PYNQ_AXI_REG_IRQ_STAT);
	priv->irq_count++;
	priv->last_irq_events = pending;
	raw_spin_unlock(&priv->lock);

	return IRQ_WAKE_THREAD;
}

static irqreturn_t pynq_axi_led_isr_thread(int irq, void *data)
{
	struct pynq_axi_led_priv *priv = data;

	sysfs_notify(&priv->dev->kobj, NULL, "irq_count");
	return IRQ_HANDLED;
}

static void pynq_axi_led_disable_irq_hw(void *data)
{
	struct pynq_axi_led_priv *priv = data;

	writel(0, priv->base + PYNQ_AXI_REG_IRQ_EN);
	writel(PYNQ_AXI_IRQ_ALL, priv->base + PYNQ_AXI_REG_IRQ_STAT);
	(void)readl(priv->base + PYNQ_AXI_REG_IRQ_EN);
}

static void pynq_axi_led_reset_ctrl(void *data)
{
	struct pynq_axi_led_priv *priv = data;

	writel(0xf0U, priv->base + PYNQ_AXI_REG_CTRL);
	writel(0U, priv->base + PYNQ_AXI_REG_RGB4);
	writel(0U, priv->base + PYNQ_AXI_REG_RGB5);
	writel(0U, priv->base + PYNQ_AXI_REG_AUDIO_CTRL);
}

static int pynq_axi_led_probe(struct platform_device *pdev)
{
	static const struct {
		const char *name;
		u32 reg_off;
		unsigned int shift;
	} rgb_defs[PYNQ_AXI_NUM_RGB_CHANS] = {
		{ "pynq-z1:blue:ld4",  PYNQ_AXI_REG_RGB4, 0  },
		{ "pynq-z1:green:ld4", PYNQ_AXI_REG_RGB4, 8  },
		{ "pynq-z1:red:ld4",   PYNQ_AXI_REG_RGB4, 16 },
		{ "pynq-z1:blue:ld5",  PYNQ_AXI_REG_RGB5, 0  },
		{ "pynq-z1:green:ld5", PYNQ_AXI_REG_RGB5, 8  },
		{ "pynq-z1:red:ld5",   PYNQ_AXI_REG_RGB5, 16 },
	};
	struct device *dev = &pdev->dev;
	struct pynq_axi_led_priv *priv;
	unsigned int i;
	int ret;

	priv = devm_kzalloc(dev, sizeof(*priv), GFP_KERNEL);
	if (!priv)
		return -ENOMEM;

	priv->dev = dev;
	raw_spin_lock_init(&priv->lock);

	priv->clk = devm_clk_get_enabled(dev, "s_axi_aclk");
	if (IS_ERR(priv->clk))
		return dev_err_probe(dev, PTR_ERR(priv->clk),
				     "failed to enable s_axi_aclk\n");

	priv->base = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(priv->base))
		return PTR_ERR(priv->base);

	priv->id_val = readl(priv->base + PYNQ_AXI_REG_ID);
	if (priv->id_val != PYNQ_AXI_ID_EXPECTED) {
		dev_err(dev, "unexpected peripheral ID 0x%08x (expected 0x%08x)\n",
			priv->id_val, PYNQ_AXI_ID_EXPECTED);
		return -ENODEV;
	}

	platform_set_drvdata(pdev, priv);
	pynq_axi_led_reset_ctrl(priv);

	ret = devm_add_action_or_reset(dev, pynq_axi_led_reset_ctrl, priv);
	if (ret)
		return ret;

	priv->irq = platform_get_irq_optional(pdev, 0);
	if (priv->irq == -EPROBE_DEFER)
		return -EPROBE_DEFER;
	if (priv->irq > 0) {
		writel(0, priv->base + PYNQ_AXI_REG_IRQ_EN);
		writel(PYNQ_AXI_IRQ_ALL, priv->base + PYNQ_AXI_REG_IRQ_STAT);
		(void)readl(priv->base + PYNQ_AXI_REG_IRQ_STAT);

		ret = devm_request_threaded_irq(dev, priv->irq,
						pynq_axi_led_isr_hard,
						pynq_axi_led_isr_thread,
						IRQF_ONESHOT,
						dev_name(dev), priv);
		if (ret)
			return dev_err_probe(dev, ret,
					     "failed to request IRQ %d\n",
					     priv->irq);

		writel(PYNQ_AXI_IRQ_ALL, priv->base + PYNQ_AXI_REG_IRQ_EN);
		ret = devm_add_action_or_reset(dev, pynq_axi_led_disable_irq_hw,
					       priv);
		if (ret)
			return ret;
	}

	for (i = 0; i < PYNQ_AXI_NUM_LEDS; i++) {
		struct pynq_axi_led_chan *chan = &priv->leds[i];

		chan->priv = priv;
		chan->idx = i;
		chan->is_pwm = false;
		snprintf(chan->name, sizeof(chan->name), "pynq-z1:green:ld%u", i);
		chan->cdev.name = chan->name;
		chan->cdev.max_brightness = LED_ON;
		chan->cdev.brightness_set = pynq_axi_led_brightness_set;
		chan->cdev.brightness_get = pynq_axi_led_brightness_get;

		ret = devm_led_classdev_register(dev, &chan->cdev);
		if (ret)
			return dev_err_probe(dev, ret,
					     "failed to register %s\n",
					     chan->name);
	}

	for (i = 0; i < PYNQ_AXI_NUM_RGB_CHANS; i++) {
		struct pynq_axi_led_chan *chan =
			&priv->leds[PYNQ_AXI_NUM_LEDS + i];

		chan->priv = priv;
		chan->is_pwm = true;
		chan->reg_off = rgb_defs[i].reg_off;
		chan->shift = rgb_defs[i].shift;
		strscpy(chan->name, rgb_defs[i].name, sizeof(chan->name));
		chan->cdev.name = chan->name;
		chan->cdev.max_brightness = 255;
		chan->cdev.brightness_set = pynq_axi_led_brightness_set;
		chan->cdev.brightness_get = pynq_axi_led_brightness_get;

		ret = devm_led_classdev_register(dev, &chan->cdev);
		if (ret)
			return dev_err_probe(dev, ret,
					     "failed to register %s\n",
					     chan->name);
	}

	dev_info(dev, "probed OpenXC7 M_AXI_GP0 peripheral ('PYN1', FCLK0=%lu Hz, irq=%d)\n",
		 clk_get_rate(priv->clk), priv->irq);
	return 0;
}

static const struct of_device_id pynq_axi_led_of_match[] = {
	{ .compatible = "openxc7,pynq-z1-axi-led-1.0" },
	{ }
};
MODULE_DEVICE_TABLE(of, pynq_axi_led_of_match);

static struct platform_driver pynq_axi_led_driver = {
	.probe = pynq_axi_led_probe,
	.driver = {
		.name = "pynq-axi-led",
		.of_match_table = pynq_axi_led_of_match,
		.dev_groups = pynq_axi_led_groups,
	},
};
module_platform_driver(pynq_axi_led_driver);

MODULE_DESCRIPTION("PYNQ-Z1 OpenXC7 M_AXI_GP0 LED and status peripheral driver");
MODULE_LICENSE("GPL");
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-kernel/pynq-axi-led/files/pynq_fpga_ovl.c"
// SPDX-License-Identifier: GPL-2.0-only
/*
 * Runtime Device Tree Overlay loader for Zynq-7000 of-fpga-region.
 *
 * Loading this module applies /lib/firmware/<dtbo> (default:
 * pynq-z1-axi-led.dtbo), causing of-fpga-region and zynq-fpga to program the
 * OpenXC7 bitstream over PCAP DMA, open PL<->PS level shifters, and populate
 * child AXI platform devices. Unloading removes the overlay cleanly.
 */

#include <linux/device.h>
#include <linux/firmware.h>
#include <linux/init.h>
#include <linux/kernel.h>
#include <linux/kmod.h>
#include <linux/module.h>
#include <linux/of.h>
#include <linux/of_platform.h>
#include <linux/platform_device.h>

static char *dtbo = "pynq-z1-axi-led.dtbo";
module_param(dtbo, charp, 0444);
MODULE_PARM_DESC(dtbo, "DT overlay firmware filename under /lib/firmware");

static int ovcs_id;

/*
 * Zynq PCAP full reconfiguration asserts PROG_B, resetting the hard XADC DRP
 * configuration and external VAUX sequencer registers (0x40..0x49). Reprobing
 * f8007100.adc restores the PS-XADC bridge and DT xlnx,channels sequencer.
 */
static void pynq_fpga_ovl_reprobe_xadc(void)
{
	struct device_node *adc_np;
	struct platform_device *adc_pdev;
	int ret;

	adc_np = of_find_compatible_node(NULL, NULL, "xlnx,zynq-xadc-1.00.a");
	if (!adc_np)
		return;

	adc_pdev = of_find_device_by_node(adc_np);
	of_node_put(adc_np);
	if (!adc_pdev)
		return;

	ret = device_reprobe(&adc_pdev->dev);
	if (ret)
		pr_warn("pynq_fpga_ovl: XADC reprobe returned %d\n", ret);
	put_device(&adc_pdev->dev);
}

static int __init pynq_fpga_ovl_init(void)
{
	const struct firmware *fw;
	struct device_node *region_np;
	struct device_node *child;
	int ret;

	if (!dtbo || !dtbo[0]) {
		pr_err("pynq_fpga_ovl: empty dtbo parameter\n");
		return -EINVAL;
	}

	region_np = of_find_node_by_path("/fpga-region");
	if (region_np) {
		for_each_available_child_of_node(region_np, child) {
			pr_err("pynq_fpga_ovl: /fpga-region already has active child %pOFn\n",
			       child);
			of_node_put(child);
			of_node_put(region_np);
			return -EEXIST;
		}
		of_node_put(region_np);
	}

	ret = request_firmware(&fw, dtbo, NULL);
	if (ret) {
		pr_err("pynq_fpga_ovl: request_firmware(%s) failed: %d\n",
		       dtbo, ret);
		return ret;
	}

	ovcs_id = 0;
	ret = of_overlay_fdt_apply(fw->data, fw->size, &ovcs_id, NULL);
	release_firmware(fw);

	if (ret) {
		pr_err("pynq_fpga_ovl: of_overlay_fdt_apply(%s) failed: %d\n",
		       dtbo, ret);
		if (ovcs_id > 0) {
			of_overlay_remove(&ovcs_id);
			ovcs_id = 0;
		}
		return ret;
	}

	pynq_fpga_ovl_reprobe_xadc();

	/*
	 * Synchronously load child platform drivers (e.g. pynq-axi-led or
	 * pynq-sdr-ring) before returning to userspace so device nodes such as
	 * /dev/pynq-sdr-ring and /dev/ptp0 are immediately ready without racing
	 * asynchronous udevd MODALIAS workers.
	 */
	region_np = of_find_node_by_path("/fpga-region");
	if (region_np) {
		for_each_available_child_of_node(region_np, child) {
			const char *compat = NULL;

			if (of_property_read_string(child, "compatible", &compat) == 0 &&
			    compat && compat[0])
				(void)request_module("of:N*T*C%s", compat);
		}
		of_node_put(region_np);
	}

	pr_info("pynq_fpga_ovl: applied overlay %s (changeset %d)\n",
		dtbo, ovcs_id);
	return 0;
}

static void __exit pynq_fpga_ovl_exit(void)
{
	if (ovcs_id > 0) {
		int ret = of_overlay_remove(&ovcs_id);

		if (ret)
			pr_err("pynq_fpga_ovl: of_overlay_remove failed: %d\n",
			       ret);
		else
			pr_info("pynq_fpga_ovl: removed overlay changeset\n");
		ovcs_id = 0;
	}
}

module_init(pynq_fpga_ovl_init);
module_exit(pynq_fpga_ovl_exit);

MODULE_DESCRIPTION("Runtime DT overlay loader for PYNQ-Z1 OpenXC7 of-fpga-region");
MODULE_LICENSE("GPL");
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-kernel/pynq-axi-led/pynq-axi-led_1.0.bb"
SUMMARY = "Kernel driver and runtime DT overlay loader for PYNQ-Z1 OpenXC7 M_AXI_GP0"
LICENSE = "GPL-2.0-only"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/GPL-2.0-only;md5=801f80980d171dd6425610833a22dbe6"
COMPATIBLE_MACHINE = "^pynq-z1$"

inherit module

SRC_URI = "file://Makefile \
    file://pynq_axi_led.c \
    file://pynq_fpga_ovl.c"

S = "${WORKDIR}"

RPROVIDES:${PN} += "kernel-module-pynq-axi-led kernel-module-pynq-fpga-ovl"
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-kernel/pynq-sdr-ring/files/Makefile"
obj-m := pynq-sdr-ring.o
pynq-sdr-ring-y := pynq_sdr_ring.o
ccflags-y := -Wall -Wextra -Werror=overflow -Wno-unused-parameter

SRC := $(shell pwd)

all:
	$(MAKE) -C $(KERNEL_SRC) M=$(SRC) modules

modules_install:
	$(MAKE) -C $(KERNEL_SRC) M=$(SRC) modules_install

clean:
	rm -f *.o *~ core .depend .*.cmd *.ko *.mod *.mod.c
	rm -f Module.markers Module.symvers modules.order
	rm -rf .tmp_versions Modules.symvers
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-kernel/pynq-sdr-ring/files/pynq_sdr_ring.c"
// SPDX-License-Identifier: GPL-2.0-only
/*
 * Zynq-7000 DIY FPGA SDR S_AXI_HP0 DMA ring buffer & IEEE-1588 PHC driver.
 *
 * - Reparents FCLK1 (<&clkc 16>) to ARMPLL (1300 MHz) and sets exact 65.000 MHz
 * - Deasserts S_AXI_HP0 resets in SLCR and configures 64-bit bus width in AFI0
 * - Exposes /dev/pynq-sdr-ring with uncached mmap of sdr_dma_ring (0x1c000000,
 *   32 MiB), poll(POLLIN) woken by IRQ_F2P[1] (GIC SPI 30), and ioctl control
 *   of M_AXI_GP0 registers without /dev/mem
 * - Registers /dev/ptp0 hardware clock backed by the 64-bit Q5.27 PHC in PL
 */

#include <linux/atomic.h>
#include <linux/clk.h>
#include <linux/delay.h>
#include <linux/device.h>
#include <linux/fs.h>
#include <linux/interrupt.h>
#include <linux/io.h>
#include <linux/ioport.h>
#include <linux/kernel.h>
#include <linux/math64.h>
#include <linux/mfd/syscon.h>
#include <linux/miscdevice.h>
#include <linux/mm.h>
#include <linux/mod_devicetable.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/of_address.h>
#include <linux/platform_device.h>
#include <linux/poll.h>
#include <linux/ptp_clock_kernel.h>
#include <linux/regmap.h>
#include <linux/slab.h>
#include <linux/spinlock.h>
#include <linux/uaccess.h>
#include <linux/wait.h>

#include "pynq_sdr_ring_uapi.h"

#define SDR_REG_ID              0x00U
#define SDR_REG_CTRL            0x04U
#define SDR_REG_STATUS          0x08U
#define SDR_REG_CLK_COUNT       0x0CU
#define SDR_REG_RING_BASE       0x10U
#define SDR_REG_RING_MASK       0x14U
#define SDR_REG_IRQ_EN          0x18U
#define SDR_REG_IRQ_STAT        0x1CU
#define SDR_REG_IRQ_TRIG        0x20U
#define SDR_REG_TARGET_BURSTS   0x24U
#define SDR_REG_WR_OFFSET       0x28U
#define SDR_REG_BURST_COUNT     0x2CU
#define SDR_REG_RATE_DIV        0x30U
#define SDR_REG_PTP_NS_LO       0x34U
#define SDR_REG_PTP_NS_HI       0x38U
#define SDR_REG_PTP_ADDEND      0x3CU
#define SDR_REG_MAX_OFFSET      0x3CU

#define SDR_CTRL_DMA_ENABLE     BIT(0)
#define SDR_CTRL_ONESHOT        BIT(1)
#define SDR_CTRL_SOFT_RESET     BIT(2)
#define SDR_STATUS_DMA_BUSY     BIT(0)

#define SDR_IRQ_BLOCK_DONE      BIT(0)
#define SDR_IRQ_DMA_ERR         BIT(1)
#define SDR_IRQ_SW_TRIG         BIT(6)
#define SDR_IRQ_ALL             0x7FU

#define SDR_TARGET_FCLK1_HZ     65000000UL
#define SDR_NOMINAL_ADDEND      0x7B13B13BU /* 15.38461538 ns in Q5.27 */

/* Zynq-7000 SLCR & AFI0 (S_AXI_HP0) offsets per AMD UG585 */
#define SLCR_FPGA_RST_CTRL_OFF  0x240U
#define SLCR_AWDT_RST_CTRL_OFF  0x24CU
#define SLCR_FPGA_AFI0_RST_MASK (BIT(16) | BIT(12) | BIT(1) | BIT(0))

#define AFI_RDCHAN_CTRL_OFF     0x000U
#define AFI_WRCHAN_CTRL_OFF     0x014U
#define AFI_FABRIC_WIDTH_32B    BIT(0) /* 0 = 64-bit enabled, 1 = 32-bit */

struct pynq_sdr_ring_priv {
	struct device *dev;
	void __iomem *axi_base;
	void __iomem *afi0_base;
	struct regmap *slcr;
	struct clk *axi_clk;
	struct clk *sdr_clk;
	phys_addr_t ring_phys;
	resource_size_t ring_size;
	int irq;
	u32 hw_id;
	u64 instance_id;
	raw_spinlock_t reg_lock;
	atomic64_t irq_count;
	struct ptp_clock_info ptp_info;
	struct ptp_clock *ptp_clk;
	struct miscdevice miscdev;
	bool misc_registered;
};

struct pynq_sdr_file_ctx {
	u64 instance_id;
	u64 seen_irq_count;
};

static DEFINE_MUTEX(pynq_sdr_inst_lock);
static DECLARE_WAIT_QUEUE_HEAD(pynq_sdr_wq);
static struct pynq_sdr_ring_priv *pynq_sdr_active;
static u64 pynq_sdr_next_inst_id = 1;

static u64 pynq_sdr_read_ptp_ns_locked(struct pynq_sdr_ring_priv *priv)
{
	u32 lo = readl(priv->axi_base + SDR_REG_PTP_NS_LO);
	u32 hi = readl(priv->axi_base + SDR_REG_PTP_NS_HI);

	return ((u64)hi << 32) | lo;
}

static void pynq_sdr_write_ptp_ns_locked(struct pynq_sdr_ring_priv *priv,
					 u64 ns)
{
	writel((u32)(ns & 0xffffffffULL), priv->axi_base + SDR_REG_PTP_NS_LO);
	writel((u32)(ns >> 32), priv->axi_base + SDR_REG_PTP_NS_HI);
}

static int pynq_sdr_ptp_adjfine(struct ptp_clock_info *ptp, long scaled_ppm)
{
	struct pynq_sdr_ring_priv *priv =
		container_of(ptp, struct pynq_sdr_ring_priv, ptp_info);
	bool neg = scaled_ppm < 0;
	u64 sppm = neg ? (u64)(-(s64)scaled_ppm) : (u64)scaled_ppm;
	u64 delta, addend;
	unsigned long flags;

	/*
	 * scaled_ppm is ppm << 16:
	 *   delta = (sppm * SDR_NOMINAL_ADDEND) / (1000000 * 65536)
	 * Compute (sppm * SDR_NOMINAL_ADDEND) >> 16 via 128-bit helper first,
	 * then divide by 1,000,000 (u32) with zero 32-bit divisor truncation.
	 */
	delta = div_u64(mul_u64_u32_shr(sppm, SDR_NOMINAL_ADDEND, 16),
			1000000U);
	if (neg)
		addend = (delta < SDR_NOMINAL_ADDEND) ?
			 (SDR_NOMINAL_ADDEND - delta) : 1ULL;
	else
		addend = min_t(u64, SDR_NOMINAL_ADDEND + delta, 0xffffffffULL);

	raw_spin_lock_irqsave(&priv->reg_lock, flags);
	writel((u32)addend, priv->axi_base + SDR_REG_PTP_ADDEND);
	raw_spin_unlock_irqrestore(&priv->reg_lock, flags);
	return 0;
}

static int pynq_sdr_ptp_adjtime(struct ptp_clock_info *ptp, s64 delta)
{
	struct pynq_sdr_ring_priv *priv =
		container_of(ptp, struct pynq_sdr_ring_priv, ptp_info);
	unsigned long flags;
	s64 now;

	raw_spin_lock_irqsave(&priv->reg_lock, flags);
	now = (s64)pynq_sdr_read_ptp_ns_locked(priv);
	now = max_t(s64, 0, now + delta);
	pynq_sdr_write_ptp_ns_locked(priv, (u64)now);
	raw_spin_unlock_irqrestore(&priv->reg_lock, flags);
	return 0;
}

static int pynq_sdr_ptp_gettime64(struct ptp_clock_info *ptp,
				  struct timespec64 *ts)
{
	struct pynq_sdr_ring_priv *priv =
		container_of(ptp, struct pynq_sdr_ring_priv, ptp_info);
	unsigned long flags;
	u64 ns;

	raw_spin_lock_irqsave(&priv->reg_lock, flags);
	ns = pynq_sdr_read_ptp_ns_locked(priv);
	raw_spin_unlock_irqrestore(&priv->reg_lock, flags);

	*ts = ns_to_timespec64((s64)ns);
	return 0;
}

static int pynq_sdr_ptp_settime64(struct ptp_clock_info *ptp,
				  const struct timespec64 *ts)
{
	struct pynq_sdr_ring_priv *priv =
		container_of(ptp, struct pynq_sdr_ring_priv, ptp_info);
	unsigned long flags;
	s64 ns = timespec64_to_ns(ts);

	if (ns < 0)
		return -EINVAL;

	raw_spin_lock_irqsave(&priv->reg_lock, flags);
	pynq_sdr_write_ptp_ns_locked(priv, (u64)ns);
	raw_spin_unlock_irqrestore(&priv->reg_lock, flags);
	return 0;
}

static irqreturn_t pynq_sdr_isr_hard(int irq, void *data)
{
	struct pynq_sdr_ring_priv *priv = data;
	u32 en, pending;

	raw_spin_lock(&priv->reg_lock);
	en = readl(priv->axi_base + SDR_REG_IRQ_EN) & SDR_IRQ_ALL;
	pending = readl(priv->axi_base + SDR_REG_IRQ_STAT) & en;
	if (!pending) {
		raw_spin_unlock(&priv->reg_lock);
		return IRQ_NONE;
	}
	writel(pending, priv->axi_base + SDR_REG_IRQ_STAT);
	/* Flush posted M_AXI_GP0 write so level-high IRQF2P[1] drops before EOI */
	(void)readl(priv->axi_base + SDR_REG_IRQ_STAT);
	raw_spin_unlock(&priv->reg_lock);

	atomic64_inc(&priv->irq_count);
	return IRQ_WAKE_THREAD;
}

static irqreturn_t pynq_sdr_isr_thread(int irq, void *data)
{
	(void)irq;
	(void)data;
	wake_up_interruptible(&pynq_sdr_wq);
	return IRQ_HANDLED;
}

static void pynq_sdr_quiesce_dma(struct pynq_sdr_ring_priv *priv)
{
	unsigned long flags;
	unsigned int tries;

	raw_spin_lock_irqsave(&priv->reg_lock, flags);
	writel(0U, priv->axi_base + SDR_REG_CTRL);
	raw_spin_unlock_irqrestore(&priv->reg_lock, flags);

	/* Allow any in-flight 16-beat S_AXI_HP0 burst (~250 ns) to complete */
	for (tries = 0; tries < 200; tries++) {
		if (!(readl(priv->axi_base + SDR_REG_STATUS) & SDR_STATUS_DMA_BUSY))
			break;
		udelay(5);
	}
}

static int pynq_sdr_open(struct inode *inode, struct file *filp)
{
	struct pynq_sdr_file_ctx *ctx;

	(void)inode;
	ctx = kzalloc(sizeof(*ctx), GFP_KERNEL);
	if (!ctx)
		return -ENOMEM;

	mutex_lock(&pynq_sdr_inst_lock);
	if (!pynq_sdr_active) {
		mutex_unlock(&pynq_sdr_inst_lock);
		kfree(ctx);
		return -ENODEV;
	}
	ctx->instance_id = pynq_sdr_active->instance_id;
	ctx->seen_irq_count = (u64)atomic64_read(&pynq_sdr_active->irq_count);
	filp->private_data = ctx;
	mutex_unlock(&pynq_sdr_inst_lock);
	return 0;
}

static int pynq_sdr_release(struct inode *inode, struct file *filp)
{
	(void)inode;
	kfree(filp->private_data);
	filp->private_data = NULL;
	return 0;
}

static __poll_t pynq_sdr_poll(struct file *filp, poll_table *wait)
{
	struct pynq_sdr_file_ctx *ctx = filp->private_data;
	struct pynq_sdr_ring_priv *priv;
	__poll_t mask = 0;

	/*
	 * Register on static module-lifetime waitqueue so unbinding the DT
	 * overlay while a task sleeps in poll/epoll can never touch freed devm
	 * memory.
	 */
	poll_wait(filp, &pynq_sdr_wq, wait);

	mutex_lock(&pynq_sdr_inst_lock);
	priv = pynq_sdr_active;
	if (!priv || priv->instance_id != ctx->instance_id) {
		mutex_unlock(&pynq_sdr_inst_lock);
		return EPOLLERR | EPOLLHUP;
	}
	if ((u64)atomic64_read(&priv->irq_count) != ctx->seen_irq_count)
		mask |= EPOLLIN | EPOLLRDNORM;
	mutex_unlock(&pynq_sdr_inst_lock);

	return mask;
}

static int pynq_sdr_mmap(struct file *filp, struct vm_area_struct *vma)
{
	struct pynq_sdr_file_ctx *ctx = filp->private_data;
	struct pynq_sdr_ring_priv *priv;
	unsigned long vsize = vma->vm_end - vma->vm_start;
	unsigned long byte_off;
	phys_addr_t ring_phys;
	resource_size_t ring_size;

	if (vsize == 0)
		return -EINVAL;

	mutex_lock(&pynq_sdr_inst_lock);
	priv = pynq_sdr_active;
	if (!priv || priv->instance_id != ctx->instance_id) {
		mutex_unlock(&pynq_sdr_inst_lock);
		return -ENODEV;
	}
	ring_phys = priv->ring_phys;
	ring_size = priv->ring_size;
	mutex_unlock(&pynq_sdr_inst_lock);

	if (vma->vm_pgoff > (ring_size >> PAGE_SHIFT))
		return -EINVAL;
	byte_off = vma->vm_pgoff << PAGE_SHIFT;
	if (vsize > ring_size - byte_off)
		return -EINVAL;

	vm_flags_set(vma, VM_IO | VM_DONTEXPAND | VM_DONTDUMP);
	vma->vm_page_prot = pgprot_writecombine(vma->vm_page_prot);

	return remap_pfn_range(vma, vma->vm_start,
			       (ring_phys >> PAGE_SHIFT) + vma->vm_pgoff,
			       vsize, vma->vm_page_prot);
}

static long pynq_sdr_ioctl(struct file *filp, unsigned int cmd,
			   unsigned long arg)
{
	struct pynq_sdr_file_ctx *ctx = filp->private_data;
	struct pynq_sdr_ring_priv *priv;
	unsigned long flags;

	/*
	 * Perform all copy_from_user / copy_to_user outside pynq_sdr_inst_lock
	 * to prevent ABBA lock inversion against current->mm->mmap_lock.
	 */
	switch (cmd) {
	case PYNQ_SDR_IOC_GET_INFO: {
		struct pynq_sdr_ring_info info;

		memset(&info, 0, sizeof(info));
		mutex_lock(&pynq_sdr_inst_lock);
		priv = pynq_sdr_active;
		if (!priv || priv->instance_id != ctx->instance_id) {
			mutex_unlock(&pynq_sdr_inst_lock);
			return -ENODEV;
		}
		info.hw_id = priv->hw_id;
		info.fclk1_hz = (u32)clk_get_rate(priv->sdr_clk);
		info.ring_phys_base = (u32)priv->ring_phys;
		info.ring_size_bytes = (u32)priv->ring_size;
		info.afi0_rdchan_ctrl = readl(priv->afi0_base + AFI_RDCHAN_CTRL_OFF);
		info.afi0_wrchan_ctrl = readl(priv->afi0_base + AFI_WRCHAN_CTRL_OFF);
		info.phc_index = priv->ptp_clk ? ptp_clock_index(priv->ptp_clk) : -1;
		mutex_unlock(&pynq_sdr_inst_lock);

		if (copy_to_user((void __user *)arg, &info, sizeof(info)))
			return -EFAULT;
		return 0;
	}

	case PYNQ_SDR_IOC_START: {
		struct pynq_sdr_ring_start cfg;
		u32 rsize, rmask, ctrl;

		if (copy_from_user(&cfg, (const void __user *)arg, sizeof(cfg)))
			return -EFAULT;
		if (cfg.target_bursts == 0U)
			return -EINVAL;

		mutex_lock(&pynq_sdr_inst_lock);
		priv = pynq_sdr_active;
		if (!priv || priv->instance_id != ctx->instance_id) {
			mutex_unlock(&pynq_sdr_inst_lock);
			return -ENODEV;
		}
		rsize = cfg.ring_size_bytes ? cfg.ring_size_bytes :
			(u32)priv->ring_size;
		if (rsize < 256U || rsize > (u32)priv->ring_size ||
		    (rsize & (rsize - 1U)) != 0U) {
			mutex_unlock(&pynq_sdr_inst_lock);
			return -EINVAL;
		}
		rmask = (rsize - 1U) & ~0x7fU;

		pynq_sdr_quiesce_dma(priv);
		raw_spin_lock_irqsave(&priv->reg_lock, flags);
		writel(SDR_CTRL_SOFT_RESET, priv->axi_base + SDR_REG_CTRL);
		writel(SDR_IRQ_ALL, priv->axi_base + SDR_REG_IRQ_STAT);
		writel((u32)priv->ring_phys, priv->axi_base + SDR_REG_RING_BASE);
		writel(rmask, priv->axi_base + SDR_REG_RING_MASK);
		writel(cfg.target_bursts, priv->axi_base + SDR_REG_TARGET_BURSTS);
		writel(cfg.rate_div, priv->axi_base + SDR_REG_RATE_DIV);
		writel(SDR_IRQ_BLOCK_DONE | SDR_IRQ_DMA_ERR | SDR_IRQ_SW_TRIG,
		       priv->axi_base + SDR_REG_IRQ_EN);
		ctx->seen_irq_count = (u64)atomic64_read(&priv->irq_count);
		ctrl = SDR_CTRL_DMA_ENABLE |
		       (cfg.oneshot ? SDR_CTRL_ONESHOT : 0U);
		writel(ctrl, priv->axi_base + SDR_REG_CTRL);
		raw_spin_unlock_irqrestore(&priv->reg_lock, flags);
		mutex_unlock(&pynq_sdr_inst_lock);
		return 0;
	}

	case PYNQ_SDR_IOC_STOP:
		mutex_lock(&pynq_sdr_inst_lock);
		priv = pynq_sdr_active;
		if (!priv || priv->instance_id != ctx->instance_id) {
			mutex_unlock(&pynq_sdr_inst_lock);
			return -ENODEV;
		}
		pynq_sdr_quiesce_dma(priv);
		mutex_unlock(&pynq_sdr_inst_lock);
		return 0;

	case PYNQ_SDR_IOC_GET_STATUS: {
		struct pynq_sdr_ring_status st;

		memset(&st, 0, sizeof(st));
		mutex_lock(&pynq_sdr_inst_lock);
		priv = pynq_sdr_active;
		if (!priv || priv->instance_id != ctx->instance_id) {
			mutex_unlock(&pynq_sdr_inst_lock);
			return -ENODEV;
		}
		raw_spin_lock_irqsave(&priv->reg_lock, flags);
		st.status_reg = readl(priv->axi_base + SDR_REG_STATUS);
		st.wr_offset = readl(priv->axi_base + SDR_REG_WR_OFFSET);
		st.burst_count = readl(priv->axi_base + SDR_REG_BURST_COUNT);
		st.clk_counter = readl(priv->axi_base + SDR_REG_CLK_COUNT);
		st.ptp_ns = pynq_sdr_read_ptp_ns_locked(priv);
		raw_spin_unlock_irqrestore(&priv->reg_lock, flags);
		st.irq_count = (u64)atomic64_read(&priv->irq_count);
		ctx->seen_irq_count = st.irq_count;
		mutex_unlock(&pynq_sdr_inst_lock);

		if (copy_to_user((void __user *)arg, &st, sizeof(st)))
			return -EFAULT;
		return 0;
	}

	case PYNQ_SDR_IOC_REG_READ: {
		struct pynq_sdr_reg_io rio;

		if (copy_from_user(&rio, (const void __user *)arg, sizeof(rio)))
			return -EFAULT;
		if ((rio.offset & 0x3U) != 0U || rio.offset > SDR_REG_MAX_OFFSET)
			return -EINVAL;

		mutex_lock(&pynq_sdr_inst_lock);
		priv = pynq_sdr_active;
		if (!priv || priv->instance_id != ctx->instance_id) {
			mutex_unlock(&pynq_sdr_inst_lock);
			return -ENODEV;
		}
		raw_spin_lock_irqsave(&priv->reg_lock, flags);
		rio.value = readl(priv->axi_base + rio.offset);
		raw_spin_unlock_irqrestore(&priv->reg_lock, flags);
		mutex_unlock(&pynq_sdr_inst_lock);

		if (copy_to_user((void __user *)arg, &rio, sizeof(rio)))
			return -EFAULT;
		return 0;
	}

	case PYNQ_SDR_IOC_REG_WRITE: {
		struct pynq_sdr_reg_io rio;

		if (copy_from_user(&rio, (const void __user *)arg, sizeof(rio)))
			return -EFAULT;
		if ((rio.offset & 0x3U) != 0U || rio.offset > SDR_REG_MAX_OFFSET ||
		    rio.offset == SDR_REG_ID || rio.offset == SDR_REG_STATUS ||
		    rio.offset == SDR_REG_CLK_COUNT ||
		    rio.offset == SDR_REG_RING_BASE ||
		    rio.offset == SDR_REG_RING_MASK ||
		    rio.offset == SDR_REG_WR_OFFSET ||
		    rio.offset == SDR_REG_BURST_COUNT)
			return -EINVAL;

		mutex_lock(&pynq_sdr_inst_lock);
		priv = pynq_sdr_active;
		if (!priv || priv->instance_id != ctx->instance_id) {
			mutex_unlock(&pynq_sdr_inst_lock);
			return -ENODEV;
		}
		if (rio.offset == SDR_REG_CTRL && (rio.value & SDR_CTRL_SOFT_RESET))
			pynq_sdr_quiesce_dma(priv);
		raw_spin_lock_irqsave(&priv->reg_lock, flags);
		writel(rio.value, priv->axi_base + rio.offset);
		raw_spin_unlock_irqrestore(&priv->reg_lock, flags);
		mutex_unlock(&pynq_sdr_inst_lock);
		return 0;
	}

	default:
		return -ENOTTY;
	}
}

static const struct file_operations pynq_sdr_fops = {
	.owner          = THIS_MODULE,
	.open           = pynq_sdr_open,
	.release        = pynq_sdr_release,
	.poll           = pynq_sdr_poll,
	.mmap           = pynq_sdr_mmap,
	.unlocked_ioctl = pynq_sdr_ioctl,
	.llseek         = noop_llseek,
};

static int pynq_sdr_configure_fclk1(struct device *dev,
				    struct pynq_sdr_ring_priv *priv)
{
	struct clk *armpll, *div1, *div0, *mux;
	unsigned long rate;
	int ret;

	priv->axi_clk = devm_clk_get_enabled(dev, "s_axi_aclk");
	if (IS_ERR(priv->axi_clk))
		return dev_err_probe(dev, PTR_ERR(priv->axi_clk),
				     "failed to enable s_axi_aclk\n");

	priv->sdr_clk = devm_clk_get(dev, "sdr_clk");
	if (IS_ERR(priv->sdr_clk))
		return dev_err_probe(dev, PTR_ERR(priv->sdr_clk),
				     "failed to get sdr_clk (fclk1)\n");

	/*
	 * Zynq FCLK muxes register with CLK_SET_RATE_NO_REPARENT. Reparent
	 * fclk1_mux (fclk1 -> fclk1_div1 -> fclk1_div0 -> fclk1_mux) to ARMPLL
	 * (1300 MHz) so 1300 MHz / 20 yields an exact 65,000,000 Hz clock.
	 */
	armpll = devm_clk_get_optional(dev, "armpll");
	if (IS_ERR(armpll))
		return dev_err_probe(dev, PTR_ERR(armpll),
				     "failed to get armpll\n");
	if (armpll) {
		div1 = clk_get_parent(priv->sdr_clk);
		div0 = div1 ? clk_get_parent(div1) : NULL;
		mux = div0 ? clk_get_parent(div0) : NULL;
		if (mux) {
			ret = clk_set_parent(mux, armpll);
			if (ret)
				return dev_err_probe(dev, ret,
						     "failed to reparent fclk1_mux to armpll\n");
		}
	}

	ret = clk_set_rate(priv->sdr_clk, SDR_TARGET_FCLK1_HZ);
	if (ret)
		return dev_err_probe(dev, ret,
				     "failed to set FCLK1 rate to %lu Hz\n",
				     SDR_TARGET_FCLK1_HZ);

	ret = clk_prepare_enable(priv->sdr_clk);
	if (ret)
		return dev_err_probe(dev, ret, "failed to enable sdr_clk\n");

	rate = clk_get_rate(priv->sdr_clk);
	if (rate != SDR_TARGET_FCLK1_HZ) {
		clk_disable_unprepare(priv->sdr_clk);
		return dev_err_probe(dev, -EINVAL,
				     "unexpected FCLK1 rate %lu Hz (expected %lu Hz)\n",
				     rate, SDR_TARGET_FCLK1_HZ);
	}
	return 0;
}

static int pynq_sdr_configure_afi0(struct device *dev,
				   struct pynq_sdr_ring_priv *priv)
{
	u32 rd_ctrl, wr_ctrl;
	int ret;

	priv->slcr = syscon_regmap_lookup_by_phandle(dev->of_node, "syscon");
	if (IS_ERR(priv->slcr))
		return dev_err_probe(dev, PTR_ERR(priv->slcr),
				     "failed to lookup SLCR syscon\n");

	/*
	 * Per AMD UG585, S_AXI_HP0 (AFI0) AXI/interconnect resets reside in
	 * SLCR.FPGA_RST_CTRL (0x240) and must be cleared before accessing AFI0
	 * registers at 0xF8008000; also ensure 0x24C bit 0 stays deasserted.
	 */
	ret = regmap_update_bits(priv->slcr, SLCR_FPGA_RST_CTRL_OFF,
				 SLCR_FPGA_AFI0_RST_MASK, 0U);
	if (ret)
		return ret;
	ret = regmap_update_bits(priv->slcr, SLCR_AWDT_RST_CTRL_OFF, 0x1U, 0U);
	if (ret)
		return ret;

	/* Configure S_AXI_HP0 (AFI0) read & write channels for 64-bit width (bit 0 = 0) */
	rd_ctrl = readl(priv->afi0_base + AFI_RDCHAN_CTRL_OFF);
	rd_ctrl &= ~AFI_FABRIC_WIDTH_32B;
	writel(rd_ctrl, priv->afi0_base + AFI_RDCHAN_CTRL_OFF);

	wr_ctrl = readl(priv->afi0_base + AFI_WRCHAN_CTRL_OFF);
	wr_ctrl &= ~AFI_FABRIC_WIDTH_32B;
	writel(wr_ctrl, priv->afi0_base + AFI_WRCHAN_CTRL_OFF);

	rd_ctrl = readl(priv->afi0_base + AFI_RDCHAN_CTRL_OFF);
	wr_ctrl = readl(priv->afi0_base + AFI_WRCHAN_CTRL_OFF);
	if ((rd_ctrl & AFI_FABRIC_WIDTH_32B) || (wr_ctrl & AFI_FABRIC_WIDTH_32B))
		return dev_err_probe(dev, -EIO,
				     "AFI0 64-bit width config failed (rd=0x%x wr=0x%x)\n",
				     rd_ctrl, wr_ctrl);

	return 0;
}

static int pynq_sdr_ring_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct pynq_sdr_ring_priv *priv;
	struct device_node *mem_np;
	struct resource mem_res;
	struct timespec64 now;
	int ret;

	priv = devm_kzalloc(dev, sizeof(*priv), GFP_KERNEL);
	if (!priv)
		return -ENOMEM;

	priv->dev = dev;
	raw_spin_lock_init(&priv->reg_lock);
	atomic64_set(&priv->irq_count, 0);

	mem_np = of_parse_phandle(dev->of_node, "memory-region", 0);
	if (!mem_np)
		return dev_err_probe(dev, -ENODEV, "missing memory-region phandle\n");
	ret = of_address_to_resource(mem_np, 0, &mem_res);
	of_node_put(mem_np);
	if (ret)
		return dev_err_probe(dev, ret, "failed to parse memory-region\n");

	priv->ring_phys = mem_res.start;
	priv->ring_size = resource_size(&mem_res);
	if ((priv->ring_phys & ~PAGE_MASK) || (priv->ring_size & ~PAGE_MASK) ||
	    priv->ring_phys < 0x1c000000ULL ||
	    priv->ring_phys + priv->ring_size > 0x1e000000ULL)
		return dev_err_probe(dev, -EINVAL,
				     "unexpected sdr_dma_ring region %pa size %pa\n",
				     &priv->ring_phys, &priv->ring_size);

	priv->axi_base = devm_platform_ioremap_resource_byname(pdev, "axi_ctrl");
	if (IS_ERR(priv->axi_base))
		return PTR_ERR(priv->axi_base);

	priv->afi0_base = devm_platform_ioremap_resource_byname(pdev, "afi0");
	if (IS_ERR(priv->afi0_base))
		return PTR_ERR(priv->afi0_base);

	ret = pynq_sdr_configure_fclk1(dev, priv);
	if (ret)
		return ret;

	ret = pynq_sdr_configure_afi0(dev, priv);
	if (ret)
		goto err_clk;

	udelay(5);
	priv->hw_id = readl(priv->axi_base + SDR_REG_ID);
	if (priv->hw_id != PYNQ_SDR_RING_MAGIC_ID) {
		ret = dev_err_probe(dev, -ENODEV,
				    "unexpected SDR ID 0x%08x (expected 0x%08x)\n",
				    priv->hw_id, PYNQ_SDR_RING_MAGIC_ID);
		goto err_clk;
	}

	/* Quiesce DMA and initialize hardware PHC to current CLOCK_REALTIME */
	writel(0U, priv->axi_base + SDR_REG_CTRL);
	writel(SDR_CTRL_SOFT_RESET, priv->axi_base + SDR_REG_CTRL);
	writel(0U, priv->axi_base + SDR_REG_IRQ_EN);
	writel(SDR_IRQ_ALL, priv->axi_base + SDR_REG_IRQ_STAT);
	writel((u32)priv->ring_phys, priv->axi_base + SDR_REG_RING_BASE);
	writel(((u32)priv->ring_size - 1U) & ~0x7fU,
	       priv->axi_base + SDR_REG_RING_MASK);
	writel(SDR_NOMINAL_ADDEND, priv->axi_base + SDR_REG_PTP_ADDEND);
	ktime_get_real_ts64(&now);
	pynq_sdr_write_ptp_ns_locked(priv, (u64)timespec64_to_ns(&now));

	priv->irq = platform_get_irq(pdev, 0);
	if (priv->irq < 0) {
		ret = priv->irq;
		goto err_clk;
	}

	ret = devm_request_threaded_irq(dev, priv->irq,
					pynq_sdr_isr_hard,
					pynq_sdr_isr_thread,
					IRQF_ONESHOT,
					dev_name(dev), priv);
	if (ret) {
		dev_err_probe(dev, ret, "failed to request IRQ %d\n", priv->irq);
		goto err_clk;
	}

	priv->ptp_info.owner = THIS_MODULE;
	strscpy(priv->ptp_info.name, "pynq-sdr-phc", sizeof(priv->ptp_info.name));
	priv->ptp_info.max_adj = 50000000;
	priv->ptp_info.adjfine = pynq_sdr_ptp_adjfine;
	priv->ptp_info.adjtime = pynq_sdr_ptp_adjtime;
	priv->ptp_info.gettime64 = pynq_sdr_ptp_gettime64;
	priv->ptp_info.settime64 = pynq_sdr_ptp_settime64;

	priv->ptp_clk = ptp_clock_register(&priv->ptp_info, dev);
	if (IS_ERR(priv->ptp_clk)) {
		ret = dev_err_probe(dev, PTR_ERR(priv->ptp_clk),
				    "failed to register PTP clock\n");
		priv->ptp_clk = NULL;
		goto err_clk;
	}

	mutex_lock(&pynq_sdr_inst_lock);
	if (pynq_sdr_active) {
		mutex_unlock(&pynq_sdr_inst_lock);
		ret = -EBUSY;
		goto err_ptp;
	}
	priv->instance_id = pynq_sdr_next_inst_id++;
	pynq_sdr_active = priv;
	mutex_unlock(&pynq_sdr_inst_lock);

	priv->miscdev.minor = MISC_DYNAMIC_MINOR;
	priv->miscdev.name = "pynq-sdr-ring";
	priv->miscdev.fops = &pynq_sdr_fops;
	priv->miscdev.parent = dev;

	ret = misc_register(&priv->miscdev);
	if (ret) {
		dev_err_probe(dev, ret, "failed to register /dev/pynq-sdr-ring\n");
		goto err_active;
	}
	priv->misc_registered = true;
	platform_set_drvdata(pdev, priv);

	dev_info(dev,
		 "probed OpenXC7 SDR ring ('SDR1', FCLK1=%lu Hz, ring=%pa+%pa, AFI0=64-bit, ptp%d, irq=%d)\n",
		 clk_get_rate(priv->sdr_clk), &priv->ring_phys, &priv->ring_size,
		 priv->ptp_clk ? ptp_clock_index(priv->ptp_clk) : -1, priv->irq);
	return 0;

err_active:
	mutex_lock(&pynq_sdr_inst_lock);
	pynq_sdr_active = NULL;
	mutex_unlock(&pynq_sdr_inst_lock);
err_ptp:
	if (priv->ptp_clk)
		ptp_clock_unregister(priv->ptp_clk);
err_clk:
	clk_disable_unprepare(priv->sdr_clk);
	return ret;
}

static void pynq_sdr_ring_remove(struct platform_device *pdev)
{
	struct pynq_sdr_ring_priv *priv = platform_get_drvdata(pdev);
	unsigned long flags;

	/*
	 * Unpublish instance under pynq_sdr_inst_lock FIRST so all in-flight
	 * ioctls drain and no subsequent fops call can re-enable DMA.
	 */
	mutex_lock(&pynq_sdr_inst_lock);
	pynq_sdr_active = NULL;
	mutex_unlock(&pynq_sdr_inst_lock);

	pynq_sdr_quiesce_dma(priv);
	raw_spin_lock_irqsave(&priv->reg_lock, flags);
	writel(0U, priv->axi_base + SDR_REG_IRQ_EN);
	writel(SDR_IRQ_ALL, priv->axi_base + SDR_REG_IRQ_STAT);
	(void)readl(priv->axi_base + SDR_REG_IRQ_STAT);
	raw_spin_unlock_irqrestore(&priv->reg_lock, flags);

	wake_up_interruptible_all(&pynq_sdr_wq);

	if (priv->misc_registered)
		misc_deregister(&priv->miscdev);
	if (priv->ptp_clk)
		ptp_clock_unregister(priv->ptp_clk);

	/* Free IRQ before stopping sdr_clk (which clocks both GP0 and HP0) */
	devm_free_irq(&pdev->dev, priv->irq, priv);
	clk_disable_unprepare(priv->sdr_clk);
}

static const struct of_device_id pynq_sdr_ring_of_match[] = {
	{ .compatible = "openxc7,pynq-z1-sdr-ring-1.0" },
	{ }
};
MODULE_DEVICE_TABLE(of, pynq_sdr_ring_of_match);

static struct platform_driver pynq_sdr_ring_driver = {
	.probe  = pynq_sdr_ring_probe,
	.remove = pynq_sdr_ring_remove,
	.driver = {
		.name           = "pynq-sdr-ring",
		.of_match_table = pynq_sdr_ring_of_match,
	},
};
module_platform_driver(pynq_sdr_ring_driver);

MODULE_DESCRIPTION("Zynq-7000 DIY FPGA SDR S_AXI_HP0 ring DMA and PHC driver");
MODULE_LICENSE("GPL");
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-kernel/pynq-sdr-ring/files/pynq_sdr_ring_uapi.h"
/* SPDX-License-Identifier: GPL-2.0-only WITH Linux-syscall-note */
#ifndef _PYNQ_SDR_RING_UAPI_H
#define _PYNQ_SDR_RING_UAPI_H

#include <linux/ioctl.h>
#include <linux/types.h>

#define PYNQ_SDR_RING_MAGIC_ID  0x53445231U /* "SDR1" */

struct pynq_sdr_ring_info {
	__u32 hw_id;
	__u32 fclk1_hz;
	__u32 ring_phys_base;
	__u32 ring_size_bytes;
	__u32 afi0_rdchan_ctrl;
	__u32 afi0_wrchan_ctrl;
	__s32 phc_index;
	__u32 reserved;
};

struct pynq_sdr_ring_start {
	__u32 ring_size_bytes;
	__u32 target_bursts;
	__u32 rate_div;
	__u32 oneshot;
};

struct pynq_sdr_ring_status {
	__u32 status_reg;
	__u32 wr_offset;
	__u32 burst_count;
	__u32 clk_counter;
	__u64 irq_count;
	__u64 ptp_ns;
};

struct pynq_sdr_reg_io {
	__u32 offset;
	__u32 value;
};

#define PYNQ_SDR_IOC_MAGIC       'S'
#define PYNQ_SDR_IOC_GET_INFO    _IOR(PYNQ_SDR_IOC_MAGIC, 0x01, struct pynq_sdr_ring_info)
#define PYNQ_SDR_IOC_START       _IOW(PYNQ_SDR_IOC_MAGIC, 0x02, struct pynq_sdr_ring_start)
#define PYNQ_SDR_IOC_STOP        _IO(PYNQ_SDR_IOC_MAGIC,  0x03)
#define PYNQ_SDR_IOC_GET_STATUS  _IOR(PYNQ_SDR_IOC_MAGIC, 0x04, struct pynq_sdr_ring_status)
#define PYNQ_SDR_IOC_REG_READ    _IOWR(PYNQ_SDR_IOC_MAGIC, 0x05, struct pynq_sdr_reg_io)
#define PYNQ_SDR_IOC_REG_WRITE   _IOW(PYNQ_SDR_IOC_MAGIC, 0x06, struct pynq_sdr_reg_io)

#endif /* _PYNQ_SDR_RING_UAPI_H */
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-kernel/pynq-sdr-ring/pynq-sdr-ring_1.0.bb"
SUMMARY = "Zynq-7000 DIY FPGA SDR S_AXI_HP0 DMA ring buffer and IEEE-1588 PHC kernel module"
LICENSE = "GPL-2.0-only"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/GPL-2.0-only;md5=801f80980d171dd6425610833a22dbe6"
COMPATIBLE_MACHINE = "^pynq-z1$"

inherit module

SRC_URI = "file://Makefile \
    file://pynq_sdr_ring_uapi.h \
    file://pynq_sdr_ring.c"

S = "${WORKDIR}"
SOURCE_DATE_EPOCH = "${SOURCE_DATE_EPOCH_FALLBACK}"

RPROVIDES:${PN} += "kernel-module-pynq-sdr-ring"
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-rt/rt-tests/rt-tests_%.bbappend"
# Strip any Python helper scripts so file-rdeps never pulls python3 into target rootfs.
EXTRA_OEMAKE += "PYLIB=''"
PTEST_ENABLED = "0"
RDEPENDS:${PN}-ptest = ""

do_install:append() {
    rm -rf "${D}${libdir}/python"*
    rm -f "${D}${bindir}"/*.py "${D}${sbindir}"/*.py
    rm -f "${D}${bindir}/hwlatdetect" "${D}${sbindir}/hwlatdetect"
    rm -f "${D}${bindir}/get_cyclictest_snapshot" "${D}${sbindir}/get_cyclictest_snapshot"
    for f in "${D}${bindir}"/* "${D}${sbindir}"/*; do
        [ -f "$f" ] || continue
        if head -n 1 "$f" | grep -qi 'python'; then
            rm -f "$f"
        fi
    done
}
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-support/chrony/chrony_%.bbappend"
FILESEXTRAPATHS:prepend := "${THISDIR}/files:"

SRC_URI:append = " file://pynq-chrony.conf"
PACKAGECONFIG:remove = "editline"

do_install:append() {
    install -m 0644 ${WORKDIR}/pynq-chrony.conf ${D}${sysconfdir}/chrony.conf
}
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-support/chrony/files/pynq-chrony.conf"
server 0.pool.ntp.org iburst
server 1.pool.ntp.org iburst
server 2.pool.ntp.org iburst
server 3.pool.ntp.org iburst

makestep 1.0 3
driftfile /var/lib/chrony/drift
rtcsync
cmdport 0
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-support/libiio/files/iiod.init"
#!/bin/sh
### BEGIN INIT INFO
# Provides:          iiod
# Required-Start:    $network $remote_fs
# Required-Stop:     $network $remote_fs
# Default-Start:     2 3 4 5
# Default-Stop:      0 1 6
# Short-Description: Industrial I/O network daemon
### END INIT INFO

DAEMON="/usr/sbin/iiod"
PIDFILE="/run/iiod.pid"
IIOD_OPTS=""

[ -r /etc/default/iiod ] && . /etc/default/iiod

test -x "$DAEMON" || exit 0

case "$1" in
    start)
        # shellcheck disable=SC2086
        start-stop-daemon -S -q -b -m -p "$PIDFILE" -x "$DAEMON" -- $IIOD_OPTS
        ;;
    stop)
        start-stop-daemon -K -q -p "$PIDFILE" -x "$DAEMON" || true
        rm -f "$PIDFILE"
        ;;
    restart|reload|force-reload)
        "$0" stop
        sleep 1
        "$0" start
        ;;
    status)
        if [ -f "$PIDFILE" ] && kill -0 "$(cat "$PIDFILE")" 2>/dev/null; then
            echo "iiod is running (pid $(cat "$PIDFILE"))"
            exit 0
        fi
        echo "iiod is not running"
        exit 3
        ;;
    *)
        echo "Usage: $0 {start|stop|restart|status}" >&2
        exit 1
        ;;
esac
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/recipes-support/libiio/libiio_%.bbappend"
FILESEXTRAPATHS:prepend := "${THISDIR}/files:"

SRC_URI:append = " file://iiod.init"

# Strictly disable Python bindings and DNS-SD bloat so python3 never enters target rootfs
PACKAGECONFIG:remove = "libiio-python3 dnssd"
EXTRA_OECMAKE:append = " -DPYTHON_BINDINGS=OFF -DCPP_BINDINGS=OFF"
RDEPENDS:${PN}-python3 = ""
ALLOW_EMPTY:${PN}-python3 = "1"

inherit update-rc.d

INITSCRIPT_PACKAGES = "${PN}-iiod"
INITSCRIPT_NAME:${PN}-iiod = "iiod"
INITSCRIPT_PARAMS:${PN}-iiod = "defaults 90 10"

FILES:${PN}-iiod += "${sysconfdir}/init.d/iiod"

do_install:append() {
    if [ -n "${PYTHON_SITEPACKAGES_DIR}" ]; then
        rm -rf "${D}${PYTHON_SITEPACKAGES_DIR}"
    fi
    rm -rf "${D}${libdir}/python"*
    install -Dm 0755 "${WORKDIR}/iiod.init" "${D}${sysconfdir}/init.d/iiod"
}
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/scripts/stage-boot.sh"
#!/bin/sh
set -eu

if [ "$#" -ne 2 ]; then
    echo "Usage: $0 PUBLIC_BOOT_DIR DEPLOY_DIR_IMAGE" >&2
    exit 2
fi

boot_dir=$(cd "$1" && pwd)
deploy_dir=$(cd "$2" && pwd)
test -r "$deploy_dir/zImage"

(
    cd "$boot_dir"
    sha256sum -c <<'EOF'
b1c6a83331f60e1be6da1bc37cad023a1a7f7fe033c632a59dc73829b99325c8  BOOT.BIN
3b9b939dfab95e26e69855ab23fc84e6e2ab9431ab71998aece3db7f2a8c37cd  boot.scr
b4e9acf9b05066a8a215b05100fe87cd5c24433d64a6c97f4e4a4da0895263ea  image.ub
EOF
)

mkdir "$deploy_dir/pynq-mainline"
cd "$deploy_dir/pynq-mainline"
install -m 0644 "$boot_dir/BOOT.BIN" BOOT.BIN
install -m 0644 "$boot_dir/boot.scr" boot.scr
dumpimage -T flat_dt -p 1 -o system.dtb "$boot_dir/image.ub"
cp "$deploy_dir/zImage" zImage

cat > image.its <<'EOF'
/dts-v1/;
/ {
    description = "Experimental PYNQ-Z1 mainline kernel";
    #address-cells = <1>;
    images {
        kernel-0 {
            description = "Linux 7.3.7";
            data = /incbin/("zImage");
            type = "kernel";
            arch = "arm";
            os = "linux";
            compression = "none";
            load = <0x00080000>;
            entry = <0x00080000>;
            hash-0 { algo = "sha1"; };
        };
        fdt-0 {
            description = "PYNQ v3.1.1 device tree";
            data = /incbin/("system.dtb");
            type = "flat_dt";
            arch = "arm";
            compression = "none";
            hash-0 { algo = "sha1"; };
        };
    };
    configurations {
        default = "conf-1";
        conf-1 {
            kernel = "kernel-0";
            fdt = "fdt-0";
        };
    };
};
EOF
mkimage -f image.its image.ub
dumpimage -l image.ub
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/wic/pynq-z1-ab-sd.wks"
# A/B dual-rootfs + persistent data SD card layout for PYNQ-Z1 Verified Boot
part /boot --source bootimg-partition --ondisk mmcblk0 --fstype=vfat --mkfs-extraopts="-S 512 -F 32 --invariant" --label boot --active --align 4 --size 128
part / --source rootfs --ondisk mmcblk0 --fstype=ext4 --label rootfs_a --fsuuid 6f5c9c10-7b21-4e3a-9d01-50594e51000a --align 4
part --source rootfs --ondisk mmcblk0 --fstype=ext4 --label rootfs_b --fsuuid 6f5c9c10-7b21-4e3a-9d01-50594e51000b --align 4
part --ondisk mmcblk0 --fstype=ext4 --label data --fsuuid 6f5c9c10-7b21-4e3a-9d01-50594e51000d --align 4 --size 32

bootloader --ptable msdos
PYNQ_EOF

  cat <<'PYNQ_EOF' > "$LAYER/wic/pynq-z1-sd.wks"
# Single-slot SD card layout for PYNQ-Z1 with deterministic filesystem UUIDs and FAT timestamps
part /boot --source bootimg-partition --ondisk mmcblk0 --fstype=vfat --mkfs-extraopts="-S 512 -F 32 --invariant" --label boot --active --align 4 --size 128
part / --source rootfs --ondisk mmcblk0 --fstype=ext4 --label rootfs --fsuuid 6f5c9c10-7b21-4e3a-9d01-50594e510002 --align 4

bootloader --ptable msdos
PYNQ_EOF
)
````
