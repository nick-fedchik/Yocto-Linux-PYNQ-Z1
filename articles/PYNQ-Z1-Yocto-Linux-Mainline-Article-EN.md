# PYNQ-Z1: reproducible custom Yocto distribution with Linux 7.3.7, U-Boot SPL, and OpenXC7

An engineering guide to building, hardware-testing, and hardening an embedded Zynq-7000 system

**Status as of December 7, 2026.** The `meta-pynq-z1-mainline` layer defines
`DISTRO = "pynq-z1-mainline"` (version `1.0`) for the Digilent PYNQ-Z1
(`XC7Z020-1CLG400C`) with no prebuilt PYNQ binaries or proprietary EDA tools. It
builds first- and second-stage `U-Boot SPL / U-Boot 2026.01` with a Python
generator synthesizing PS7 and 16-bit DDR3-1066 initialization tables from AMD
UG585 equations, an RSA-2048 signed FIT container, `Linux 7.3.7`, and dual-slot
atomic A/B updates with automatic panic fallback. Programmable-logic (PL)
bitstreams are synthesized from Verilog RTL by the open OpenXC7 toolchain
directly inside BitBake, loaded through Device Tree Overlays, and driven by a
Linux platform driver supporting hardware interrupts.

---

## 1. Problem statement, architecture, and scope boundaries

Typical Zynq-7000 board distributions rely on prebuilt vendor handoff artifacts:
`zynq_fsbl.elf`, Vivado-exported memory-init tables, vendor kernel trees, and
precompiled `.bit` files. That coupling complicates long-term maintenance:
kernel upgrades, security reviews, and clean rebuilds stall whenever early boot
or FPGA configuration cannot be rebuilt from auditable sources.

This guide constructs a compact Yocto Scarthgap distribution for the **Digilent
PYNQ-Z1** in which **every replaceable component** compiles from pinned public
sources and is validated step by step in emulation and on physical hardware.

### 1.1. Key Zynq-7000 blocks and abbreviations

Zynq-7000 combines two domains connected through on-chip buses and control
registers:
- **PS (Processing System) and PL (Programmable Logic)** — dual-core ARM
  Cortex-A9 subsystem with hard peripherals/DDR controller and 7-series Artix-7
  programmable fabric on the same die;
- **OCM (On-Chip Memory)** — internal SRAM (192 KiB available at boot) into
  which BootROM loads the first-stage program before external DDR3 is active;
- **SLCR (System Level Control Registers, `0xF8000000`)** — control block
  configuring PLLs, clocks, MIO pin muxing, PS–PL level shifters, and reset
  status registers;
- **PCAP (Processor Configuration Access Port)** — DMA engine through which the
  ARM cores stream configuration bitstreams into the PL fabric;
- **`PS7`, `M_AXI_GP0`, and `IRQ_F2P` / GIC** — the hard processor macro in the
  FPGA netlist, the 32-bit AXI3 master port from PS to PL registers, and fabric
  interrupt lines feeding the ARM Generic Interrupt Controller (**GIC**);
- **FIT (`.itb` / `image.ub`) and `.dtbo`** — U-Boot's Flattened Image Tree
  carrying kernel, FDT, overlays, and cryptographic signatures, and a compiled
  Device Tree Overlay describing dynamic PL peripherals;
- **`W1C` (Write-1-to-Clear) and `eFUSE`** — status bits cleared by writing `1`,
  and irreversible one-time-programmable silicon security fuses.

```mermaid
flowchart LR
    ROM["Factory BootROM<br/>(on-chip mask ROM)"] -->|"Loads BOOT.BIN into OCM"| SPL["U-Boot SPL 2026.01<br/>gen_ps7_init_pynq_z1.py<br/>PLLs, MIO, 16-bit DDR3-1066"]
    SPL -->|"Loads u-boot.img into DDR3"| UB["U-Boot 2026.01<br/>RSA-2048 FIT verification<br/>A/B slot logic via SLCR"]
    UB -->|"Boots conf-1 / conf-b / conf-axi"| KRN["Linux 7.3.7 + Chrony<br/>zynq-fpga + of-fpga-region<br/>IO_STRICT_DEVMEM"]
    KRN <-->|"PCAP DMA (.dtbo + .bin)<br/>M_AXI_GP0 + IRQ_F2P[0]"| PL["OpenXC7 PL (XC7Z020)<br/>PS7 + axi_led_ctrl<br/>Contact debouncer"]
```

### 1.2. Image profiles provided by the layer

The layer retains both incremental bring-up targets and hardened release
profiles:

| Image recipe | Purpose | Bootloader and FIT | Userspace access and PL |
|---|---|---|---|
| `pynq-z1-mainline-image` | Initial check of Linux 7.3.7 atop stock PYNQ boot files | Prebuilt PYNQ v3.1.1 `BOOT.BIN` & `boot.scr` + repackaged DTB (`stage-boot.sh`) | Bench `debug-tweaks`, no custom PL |
| `pynq-z1-integrated-image` | Intermediate check of Yocto `boot.scr` and FIT with stock first stage | Prebuilt PYNQ `BOOT.BIN` + Yocto-built `boot.scr` and `pynq-z1-fit-lab` | Bench `debug-tweaks`, no custom PL |
| `pynq-z1-spl-image` | Full-stack laboratory image with zero prebuilt binaries | Custom `pynq-u-boot-spl-lab`, `u-boot.img`, `boot.scr`, unsigned `pynq-z1-fit-lab` | `debug-tweaks` (isolated bench only), OpenXC7 firmware, `.dtbo`, kernel driver, `/dev/mem` & sysfs tools |
| `pynq-z1-release-image` | Single-slot hardened release profile | `pynq-u-boot-spl-release` (`BOOTDELAY=-2`, no `boot.scr`) + RSA-2048 `pynq-z1-fit-signed` | Locked passwords, SSH key-only `pynq` operator, scoped `sudo`, `memtester`, no `/dev/mem` tools |
| `pynq-z1-ab-release-image` | Primary dual-slot hardened profile with atomic updates | Same RSA-2048 Verified Boot + `rootfs_a` / `rootfs_b` switching & warm-reset fallback | 4 partitions (`boot`, `rootfs_a`, `rootfs_b`, `data`), `pynq-ab-update`, `pynq-axi-led.ko` + `IRQ_F2P` |

### 1.3. Explicit boundaries and assumptions

1. **Immutable BootROM and non-destructive board policy.** Zynq-7000's primary
   boot code is fixed in internal mask ROM ([AMD UG585](https://docs.amd.com/r/en-US/ug585-zynq-7000-SoC-TRM/Introduction?contentId=PvZeLartPjz3snIQEJvTLg)).
   Nothing in this guide writes QSPI flash or burns irreversible eFUSE bits:
   every test runs from MicroSD or RAM, keeping the reference SD card untouched.
2. **Kernel branch lifecycle.** The recipe pins **Linux 7.3.7** from
   [kernel.org](https://www.kernel.org/) by SHA-256. As of December 2026, `7.3.y`
   is classified as `stable` (planned as a candidate longterm branch per the
   [stable maintainer's note](https://lore.kernel.org/all/2026110241-yarn-tweak-084d@gregkh/),
   but not officially LTS until designated on `kernel.org`).
3. **PL scope.** We implement a complete open Verilog → OpenXC7 → PCAP → kernel
   driver + `IRQ_F2P` flow for a custom AXI3 peripheral; reimplementing the full
   PYNQ Base Overlay (HDMI, audio, Python `pynq` package) is out of scope.
4. **Verified Boot threat model.** RSA-2048 signatures authenticate FIT
   configurations (`kernel`, `fdt`, `.dtbo`) against the public key embedded in
   `u-boot.img` without burning eFUSEs. Because BootROM loads `BOOT.BIN` from an
   unencrypted FAT partition without hardware RSA checks, and the `ext4` slots
   do not use `dm-verity` or a monotonic anti-rollback counter, this protects
   field update integrity rather than defending against physical SD tampering.

---

## 2. Build environment, distro configuration, and quick start

### 2.1. Ubuntu host preparation and Yocto Scarthgap source layers

Run builds as an ordinary unprivileged user (never under `sudo`) on Ubuntu
22.04 / 24.04 / 26.04 with at least 100 GiB of free disk space. Install the
required Yocto, U-Boot, and Device Tree packages:

```bash
sudo apt update &&
sudo apt install build-essential chrpath cpio debianutils device-tree-compiler \
  diffstat fdisk file gawk gcc git iputils-ping libacl1 liblz4-tool locales \
  mtools python3 python3-git python3-jinja2 python3-pexpect python3-pip \
  python3-subunit socat texinfo u-boot-tools unzip wget xz-utils zstd &&
sudo locale-gen en_US.UTF-8
```

**Unprivileged `userns` on Ubuntu 24.04+ / 26.04:** if
`unshare --user --map-root-user true` fails with `Operation not permitted` due
to AppArmor restrictions, avoid disabling the kernel sysctl globally. Instead,
with administrator approval on a workstation, bind a dedicated Python binary to
a `userns`-enabled AppArmor profile restricted to your developer group:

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

Fetch the pinned external Yocto **Scarthgap** layers (BitBake 2.8):

| Layer | Repository | Pinned commit |
|---|---|---|
| `poky` | `https://git.yoctoproject.org/poky` | `0096c7084e2bcfb9f136e827a7fe94920744ac6a` |
| `meta-arm` | `https://git.yoctoproject.org/meta-arm` | `0a4b911d9fd63ab29c4532a907fae3282dbdcfe4` |
| `meta-xilinx` | `https://github.com/Xilinx/meta-xilinx.git` | `79fd6ec8b1d373c9b8aa988d51558c250fc81ad3` |
| `meta-openembedded` | `https://github.com/openembedded/meta-openembedded.git` | `96c2c78e13ff1b954715ff3c6d26bddd50a02509` |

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

Place `meta-pynq-z1-mainline` at `$HOME/yocto/meta-pynq-z1-mainline` by cloning
the project repository:

```bash
git clone https://github.com/nick-fedchik/Yocto-Linux-PYNQ-Z1.git "$HOME/yocto/repo" &&
ln -s "$HOME/yocto/repo/meta-pynq-z1-mainline" "$HOME/yocto/meta-pynq-z1-mainline"
```

### 2.2. Release keys and environment initialization via `TEMPLATECONF`

Before building hardened release images (`pynq-z1-release-image` or
`pynq-z1-ab-release-image`), prepare two key sets outside the build directory:

1. **Operator SSH public key (mandatory to log into release images).** Release
   recipes lock both `root` and `pynq` passwords and disable SSH password login.
   If `PYNQ_RELEASE_SSH_PUBKEY_FILE` is left empty during `bitbake`, the build
   succeeds but the resulting image has no login path:

   ```bash
   mkdir -p -m 0700 "$HOME/yocto/keys" &&
   ssh-keygen -t ed25519 -N "" -C "pynq-operator" \
     -f "$HOME/yocto/keys/pynq_operator_ed25519"
   ```

2. **RSA-2048 FIT signing keypair (required for bit-for-bit reproducibility
   across build directories).** When `PYNQ_FIT_KEY_DIR` is unset,
   `pynq-fit-keys-native` generates an ephemeral keypair inside `TMPDIR`,
   changing `u-boot.img` and `image.ub` hashes on each clean build:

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

Initialize the build directory using an **absolute** `TEMPLATECONF` path
(`oe-setup-builddir` `cd`s into the build directory before resolving
`TEMPLATECONF`, so relative paths fail outside `~/yocto`):

```bash
export PATH="/usr/local/libexec/yocto:$PATH"
cd "$HOME/yocto" &&
test ! -e build-mainline && test ! -L build-mainline &&
TEMPLATECONF="$HOME/yocto/meta-pynq-z1-mainline/conf/templates/default" \
  source sources/poky/oe-init-build-env build-mainline
```

The template configures all required layers without the legacy `meta-pynq-z1`
layer or `:forcevariable` overrides. Add your paths to `conf/local.conf`:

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

### 2.3. Building images, provisioning `uEnv.txt`, and flashing MicroSD

An initial `bitbake` run with an empty `DL_DIR` requires network access to fetch
upstream tarballs and the three SHA-256-pinned OpenXC7 archives; subsequent or
clean-room builds can run offline with `BB_NO_NETWORK = "1"`:

```bash
bitbake pynq-z1-spl-image pynq-z1-ab-release-image
```

Write the `.wic` image only to a dedicated, verified MicroSD card (writing
destroys all data on the target device; inspect `lsblk -o
NAME,PATH,SIZE,MODEL,TRAN,RM,TYPE,MOUNTPOINTS` to confirm a whole removable
disk with no mounted partitions) and verify every written byte with `cmp`:

```bash
SD=/dev/REPLACE_WITH_VERIFIED_WHOLE_DISK
IMG="$HOME/yocto/build-mainline/tmp/deploy/images/pynq-z1/pynq-z1-ab-release-image-pynq-z1.rootfs.wic"
test "$(lsblk -dnro TYPE "$SD")" = "disk" &&
test -z "$(lsblk -nrpo MOUNTPOINTS "$SD" | tr -d '[:space:]')" &&
sudo dd if="$IMG" of="$SD" bs=4M conv=fsync status=progress &&
sync && sudo blockdev --flushbufs "$SD" &&
sudo cmp -n "$(stat -Lc %s "$IMG")" "$IMG" "$SD"
``` Then mount partition 1 (`FAT32`, label `boot`), create `uEnv.txt` with
the board's unique MAC address, and cleanly unmount:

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

At power-on in SD mode, BootROM reads `BOOT.BIN` into OCM (192 KiB) before
external DDR3 is running. Yocto offers two incompatible first-stage routes:
- **Standalone FSBL** pulls in `meta-xilinx-standalone`, compiles separate
  bare-metal `xilstandalone`/`xilffs` libraries with FSBL-specific `ps7_init.c/.h`
  opcode macros, and requires Bootgen packaging.
- **U-Boot SPL** builds from the same `GPL-2.0-or-later` codebase as main
  U-Boot, fits in `92 KiB` of OCM, links `ps7_init_gpl.c` directly, formats
  `spl/boot.bin` via `mkimage -T zynqimage` without Bootgen, brings up PLLs and
  DDR3, and loads `u-boot.img` into RAM.

We therefore use **U-Boot SPL 2026.01** (commit
`9a86d4351c5e29db068a2a0e230b74d4fbd55997`) with `zynq-pynq-z1-lab.dts` and
disabled `ZYNQ_SPI`/`ZYNQ_QSPI` drivers and storage-write commands. Inspect the
built containers on the host with:

```bash
dumpimage -l tmp/deploy/images/pynq-z1/pynq-z1-spl-lab/boot.bin
dumpimage -l tmp/deploy/images/pynq-z1/pynq-z1-spl-lab/u-boot.img
fdtget tmp/deploy/images/pynq-z1/pynq-z1-spl-lab/u-boot-spl.dtb / model
```

### 3.2. Synthesizing `ps7_init_gpl.c` from AMD UG585 equations without Vivado

Mainline U-Boot has no PYNQ-Z1 PS7 initializer, and its Zybo Z7-20 file is
incompatible: it sets a 32-bit DDR3 bus (`0xF8006000 = 0x80`), a 33.33 MHz input
clock, and `UART1`, whereas PYNQ-Z1 uses a **16-bit** DDR3 chip
(`0xF8006000 = 0x84`), a 50 MHz `PS_CLK`, and `UART0` (`MIO 14..15`).

During initial hardware bring-up we used a public `GPL-2.0-or-later`
`ps7_init_gpl.c` (`1d977536...`) for the related Digilent Arty Z7-20 after
confirming semantic agreement with the reference PYNQ-Z1 `BOOT.BIN`
(`b1c6a833...`) across PLL, DDR3, and MIO tables (differing only in `FCLK1..3`
dividers). However, that file still came from Vivado's generator.

To eliminate that dependency, `recipes-bsp/u-boot/files/gen_ps7_init_pynq_z1.py`
computes all 18 tables (`684` register operations across Silicon `1.0`, `2.0`,
and `3.0`) during `do_prepare_pynq_spl` directly from documented parameters:

1. **PLLs and clock tree (AMD UG585 Ch. 25 & Table 25-6):** from `50 MHz`
   `PS_CLK`, loop-filter constants and multipliers set `ARM PLL = 26`
   (`1300 MHz` → `650 MHz` Cortex-A9 in `6:2:1` mode), `DDR PLL = 21`
   (`1050 MHz` → `DDR_3X = 525 MHz`, `DDR_2X = 350 MHz`, `DCI = 10.096 MHz` via
   `52 × 2`), and `IO PLL = 20` (`1000 MHz` → `GEM0 = 125 MHz`,
   `QSPI = 200 MHz`, `PCAP = 200 MHz`, `UART0 = 100 MHz`, `SDIO0 = 50 MHz`),
   plus all four PYNQ-Z1 fabric clocks: `FCLK0 = 100 MHz` (`5 × 2`),
   `FCLK1 = 142.86 MHz` (`7 × 1`), `FCLK2 = 200 MHz` (`5 × 1`), and
   `FCLK3 = 166.67 MHz` (`3 × 2`).
2. **MIO 0..53 mux, DDRIOB, and peripheral resets:** Bank 0 (`MIO 0..15`) uses
   `LVCMOS 3.3V` (QSPI, `UART0` on `14..15`, PHY reset on `MIO 9`); Bank 1
   (`MIO 16..53`) uses `LVCMOS 1.8V` (`GEM0 RGMII` on `16..27`, `USB0 ULPI` on
   `28..39`, `SD0` on `40..45` with card detect on `MIO 47`, USB reset on
   `MIO 46`, `MDIO` on `52..53`). For 16-bit DDR3, `DDRIOB` enables active byte
   lanes 0..1 (`DATA0 = 0x0672`, `DIFF0 = 0x0674`) and parks unused lanes 2..3
   with pull-ups (`0x0800`). `UART0` dividers (`CD = 124`, `BDIV = 6`) yield
   `115,207 Bd` (`+0.006%`), and masked GPIO writes generate 1 ms reset pulses
   on `MIO 46` and `MIO 9`.
3. **JEDEC DDR3-1066F timings and PCB trace-delay calibration seeds (UG585
   Ch. 10.6.4):** for `MT41K256M16` / `MT41J256M16 RE-125` (`256M × 16` =
   512 MiB, 15 rows, 10 cols, 3 banks, `tCK = 1.9048 ns`, `CL = 7`, `CWL = 6`,
   `BL = 8`, `tRC = 48.91 ns`, `tRAS = 35 ns`, `tFAW = 40 ns`, `tRFC = 300 ns`,
   `tRRD = 10 ns`, `tWR = 15 ns`), the generator derives `MR0 = 0x0930`,
   `EMR1 = 0x0004`, `EMR2 = 0x0008`, the 15-row address map `0x0F555555`, and
   per-lane PHY training seeds from PYNQ-Z1 PCB trace lengths (`CLK = 25.8 mm`,
   `DQS0/1 = 15.6 / 18.8 mm`, `DQ0/1 = 16.5 / 18.0 mm` at `160 ps/in`) plus
   `XC7Z020-CLG400` package delays: `wrlvl_init_ratio` (`0x05/0x07/0x00/0x00`),
   `gatelvl_init_ratio` (`0x9B/0x98/0x76/0x78`), `wr_dqs_slave_ratio`
   (`0x85/0x87/0x7F/0x7C`), `fifo_we_slave_ratio` (`0xF0/0xED/0xCB/0xCD`), and
   `+0x40`-shifted `wr_data_slave_ratio` (`0xC5/0xC7/0xBF/0xBC`).

The generated output matched the reference PYNQ-Z1 sequence across all `684/684`
operations. Booting the new `u-boot-spl.elf` in QEMU `xilinx-zynq-a9` confirmed
the expected `SLCR` clock tree in Linux's `/sys/kernel/debug/clk/clk_summary`
(`armpll = 1300 MHz`, `ddrpll = 1050 MHz`, `iopll = 1000 MHz`,
`fclk0..3 = 100 / 142.86 / 200 / 166.67 MHz`). Note that QEMU validates SLCR
register writes and CCF arithmetic, but does **not** model DDR3 electrical
timings, PHY leveling, PLL lock, or PS–PL level shifters; pre-power-on DDR3
confidence rests on exact 684-operation equivalence with the Silicon 3.0 tables
already stress-tested on `pynq2`.

### 3.3. Incremental hardware validation and DDR3 stress testing

On physical `pynq2` silicon (JTAG serial `003017B843EE`), bootloader bring-up
was validated in four steps using the earlier SPL build (`boot.bin`
`1944cdce...` / `f0184bce...`, whose PLL, MIO, and DDR3 Silicon 3.0 operations
match the generator):

1. **Second-stage U-Boot 2026.01 in RAM (`pynq-u-boot-lab`):** loaded at
   `0x04000000` over TFTP from stock U-Boot 2024.01 (`dcache off; icache off;
   go 0x04000000`), verifying console, GEM0, and TFTP Linux boot; the image built
   by `pynq-z1-integrated-image` separately verified the custom `boot.scr`.
2. **First-stage SPL in OCM over JTAG:** after clean unmount and OCM/SCU map
   reset, `OpenOCD` loaded `u-boot-spl.elf` into OCM; silicon ran the `Silicon
   version: 3` path, initialized 16-bit 525 MHz DDR3, loaded `u-boot.img`
   (`fee04583...`), and booted Linux 7.3.7.
3. **Cold MicroSD boot (`pynq-z1-spl-image.wic`, `de12ee9d...` → `ef23d2ca...`):**
   cold power-on verified `BootROM → SPL → u-boot.img → boot.scr → image.ub →
   Linux 7.3.7` (2 SMP cores, `MemTotal: 490264 kB`, `2×64 MiB` `/tmp` copy
   check, 1 Gbps Ethernet, SSH, one `reboot`, and two `PSS_RST_CTRL` resets). Excerpt from the physical `pynq2` cold-boot UART capture:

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

4. **DDR3 stress test (`memtester 128M 1`):** atop cold SPL DDR3 initialization
   on `pynq2`, `memtester 4.6.0` (copied onto the running bench SD card and
   packaged in `pynq-z1-*release-image`) `mlock()`ed 128 MiB for `14 min 08 s`
   and passed all `16/16` patterns with `ok` at room temperature (cold-booting
   the newly generated `boot.bin` `400247b3...` on silicon is queued in §8.2).

---

## 4. Linux 7.3.7 kernel, custom Device Tree, networking, and system time

### 4.1. Kernel configuration and custom source Device Trees

`linux-pynq-mainline_7.3.7.bb` builds the `kernel.org` archive with
`multi_v7_defconfig` and `pynq-fpga.cfg`, enabling Zynq FPGA management
(`CONFIG_FPGA=y`, `CONFIG_FPGA_MGR_ZYNQ_FPGA=y`, `CONFIG_FPGA_REGION=y`,
`CONFIG_OF_FPGA_REGION=y`), dynamic overlays (`CONFIG_OF_OVERLAY=y`), and strict
`/dev/mem` protection (`CONFIG_STRICT_DEVMEM=y`, `CONFIG_IO_STRICT_DEVMEM=y`).

After an initial boot check using the extracted reference DTB
(`scripts/stage-boot.sh`, WIC `91ba9396...`, random MAC `be:e6:00:23:1e:c3` and
DHCP IP `192.168.68.66`), clean source Device Trees were added in
`pynq-z1-linux-dtb_1.0.bb` atop `zynq-7000.dtsi`:
- `zynq-pynq-z1-ps-draft.dts` (`.dtb` SHA-256 `10daf7ea...`) for the single-slot
  bench profile (`root=/dev/mmcblk0p2 rw rootwait`);
- `zynq-pynq-z1-ps-slota.dts` (`238d1abb...`) and `zynq-pynq-z1-ps-slotb.dts`
  (`c71898e7...`) for the dual-slot A/B profile (`mmcblk0p2` and `mmcblk0p3` with
  `rootdelay=2 panic=5` so an unmountable root slot triggers a 5-second panic
  reboot instead of hanging indefinitely on `rootwait`).

### 4.2. MDIO scan latency, `/boot/uEnv.txt` format, and MAC provisioning

Testing on `pynq2` highlighted two key networking and boot-configuration rules:

1. **Explicit PHY addressing removes a 38-second probe delay.** Without a child
   `ethernet-phy@0` node under `gem0`, `macb` scanned the MDIO bus and registered
   at `39.54 s`. Adding `ethernet_phy: ethernet-phy@0 { reg = <0>; };` and
   `phy-handle` cut registration to `1.51 s` (three repeat cold boots measured
   `1.54 s` / `11.16 s`, `1.52 s` / `10.98 s`, and `1.52 s` / `10.67 s`):

   | FIT configuration on `pynq2` | `macb` probe timestamp | 1 Gbps link-up |
   |---|---:|---:|
   | MAC only, no child PHY node (`403d0b3d...`) | 39.54 s | 46.91 s |
   | Explicit `ethernet-phy@0` (`7755737a...`) | 1.51 s | 10.91 s |

2. **`/boot/uEnv.txt` keys in bench vs release profiles.** The shared DTB omits a
   hardcoded MAC; U-Boot imports whitelisted keys from `/boot/uEnv.txt` on the
   FAT32 boot partition:
   - in the **bench image** (`pynq-z1-spl-image`, `boot.cmd`), `board_ethaddr`
     and `pl_enable_axi` are supported: placing `fpga.bit` (from
     `tmp/deploy/images/pynq-z1/pynq-z1-axi-led/fpga.bit`) on `/boot` together
     with `pl_enable_axi=1` causes U-Boot to load the PL via `fpga loadb`, keep
     `LVL_SHFTR_EN = 0xF` open, and boot `image.ub#conf-axi`; otherwise it
     isolates `LVL_SHFTR_EN = 0xA` and boots PS-only `#conf-1`:

     ```text
     board_ethaddr=b2:08:70:48:39:df
     pl_enable_axi=1
     ```

   - in the **hardened A/B release image** (`pynq-z1-ab-release-image`), compiled
     `BOOTCOMMAND` imports `board_ethaddr`, `active_slot` (`a` or `b`), and
     optional `try_slot` (`pynq-ab-update` preserves `board_ethaddr` whenever it
     atomically rewrites `uEnv.txt`). Unsigned `/boot/fpga.bit` is never loaded
     by the release bootloader; PL firmware is loaded from the rootfs in Linux
     via `sudo modprobe pynq-fpga-ovl`.

   Bench MAC examples (assign unique locally administered addresses on your own
   network):

   | Bench board | `board_ethaddr` in `/boot/uEnv.txt` | DHCP reservation |
   |---|---|---|
   | `pynq1` | `9e:5c:1a:8a:bf:53` | `192.168.68.81` |
   | `pynq2` | `b2:08:70:48:39:df` | `192.168.68.69` |

For rapid kernel/DTB iteration without SD writes, `pynq-z1-fit-lab/image.ub` was
also validated over TFTP into RAM at `0x10000000` (`saveenv` disabled).

### 4.3. FAT32 dirty-bit behavior and Chrony time synchronization

Byte-level inspection of `/boot` and Linux 7.3.7's `fs/fat/inode.c` showed that
`fat_set_state()` leaves an already-set FAT32 dirty bit unchanged on clean
`umount` (offset `65`: `0x01` vs `0x00`; read-write mounts before NTP sync can
also touch the 2-byte FAT last-access date on `image.ub`). Repairing the
unmounted partition once with target `fsck.fat -a -v` (`dosfstools 4.2`, tested
first in `tmpfs`, repaired snapshot `74f53f8d...`) cleared the warning across
subsequent reboots.

Because PYNQ-Z1 lacks a battery-backed RTC, `/etc/timestamp` seeds initial boot
time. BusyBox `ntpd` adjusts frequency via `adjtimex()` without `ADJ_MAXERROR`,
leaving Linux 7.3.7 in `STA_UNSYNC` (`maxerror = 16,000,000 us`). Switching to
**Chrony 4.5** (`chronyd`; public NTP is unauthenticated) cleared `STA_UNSYNC`
and maintained `Leap status: Normal` (~`1.4 ms` offset).

---

## 5. Programmable logic with OpenXC7: domain isolation, AXI3 peripheral, and `IRQ_F2P` interrupts

### 5.1. Standalone PL test and why `PS7`-less bitstreams halt Linux in `__fiq_svc`

An initial pure-PL project (`fpga/pynq-z1-led`) divided the external `125 MHz`
PHY clock (`H16`) to blink `LED0` at ~1 Hz (`nextpnr-xilinx` routed
`Fmax = 411.52 MHz`; volatile JTAG load via `openFPGALoader` reported
`init 1 done 1`).

Loading that `PS7`-less bitstream under custom U-Boot SPL with open PS–PL level
shifters (`SLCR.LVL_SHFTR_EN = 0xF` at `0xF8000900`) immediately halted Linux.
Halting Cortex-A9 over `OpenOCD` caught the PC in FIQ handling (`__fiq_svc` at
`0xc0300da0` and `handle_fiq_as_nmi` at `0xc030125c`). Per AMD UG585 Ch. 7 and
Xilinx's `processing_system7` wrapper, `PS7.IRQF2P[19:16]` are inverted inside
the PS and drive `Core1_nFIQ`, `Core0_nFIQ`, `Core1_nIRQ`, and `Core0_nIRQ`
directly (whereas `IRQF2P[15:0]` feed active-high GIC SPIs). The most probable
mechanism consistent with UG585 and our JTAG capture is that omitting `PS7`
leaves undriven `PSS` inputs high, asserting active-low `nFIQ = 0` after
inversion. Accordingly:
- for pure-PL designs without `PS7`, bench `boot.cmd` enables only `PS → PL`
  shifters (`LVL_SHFTR_EN = 0xA`) and asserts `FPGA_RST_CTRL = 0xF`;
- for AXI + interrupt integration, `main.v` instantiates `PS7` and explicitly
  drives all `325/325` inputs per `share/yosys/xilinx/cells_xtra.v`.

### 5.2. `axi_led_ctrl` on `M_AXI_GP0`, contact debouncing, and `IRQ_F2P[0]`

`axi_led_ctrl.v` + `main.v` run on `FCLKCLK[0]` (`100 MHz` via `BUFG`),
synchronize reset release (`FCLKRESETN[0] & MAXIGP0ARESETN`), and implement an
**AXI3** 32-bit slave across `0x40000000..0x40000FFF` (`4 KiB`):

- **Why burst and strobe support matters:** Zynq's `M_AXI_GP0` interconnect can
  emit multi-beat `INCR`/`WRAP` reads/writes (e.g. `ldm`/`stm` or `memcpy`) and
  narrow byte/halfword `WSTRB[3:0]` writes; mishandling `RLAST` or out-of-window
  addresses stalls the CPU interconnect. The slave supports decoupled `AW`/`W`,
  `WSTRB`, `FIXED`/`INCR`/`WRAP` bursts, and `DECERR` (`2'b11`) outside `4 KiB`
  (silicon-tested for `"PYN1"`, `99.98 MHz`, `WSTRB` writes, and `ldmia`).
- **Contact debouncing and interrupt generation:** `SW[1:0]` and `BTN[3:0]` pass
  through 2-FF synchronizers and per-channel `100,000`-cycle (`1.0 ms` at
  `100 MHz`) debounce counters with glitch-free post-reset initialization.

| Offset | Register | Access | Bitfields |
|---:|---|---|---|
| `0x00` | `ID_REG` | `RO` | Peripheral identifier `0x50594E31` (`"PYN1"`) |
| `0x04` | `CTRL_REG` | `RW` | `[3:0]` manual `LED3..0` state; `[7:4]` per-LED software override mask |
| `0x08` | `STATUS_REG` | `RO` | `[3:0]` active `leds`, `[5:4]` debounced `sw[1:0]`, `[9:6]` debounced `btns[3:0]` |
| `0x0C` | `COUNT_REG` | `RO` | Free-running 32-bit `aclk` (`100 MHz`) cycle counter |
| `0x10` | `SCRATCH_REG` | `RW` | 32-bit read/write test register supporting `WSTRB` |
| `0x14` | `IRQ_EN_REG` | `RW` | `[6:0]` interrupt mask: `[1:0]` `SW[1:0]` edges, `[5:2]` `BTN[3:0]` edges, `[6]` software self-test |
| `0x18` | `IRQ_STAT_REG` | `RW1C` | `[6:0]` latched pending events; write `1` to clear (new edge wins on same-cycle collision) |
| `0x1C` | `IRQ_TRIG_REG` | `WO` | Writing `1` to `[6:0]` injects a pending event into `IRQ_STAT_REG` for end-to-end IRQ self-testing |

The registered `irq` output (`|(next_irq_stat & irq_en_reg)`) drives
`.IRQF2P({19'b0, pl_irq_f2p0})`, mapping to **GIC ID 61** (`GIC_SPI 29`,
`IRQ_TYPE_LEVEL_HIGH`) per AMD UG585 Table 7-4.

### 5.3. Self-contained RTL simulation and OpenXC7 synthesis in BitBake

`pynq-z1-axi-led-fpga_1.0.bb` runs simulation and synthesis with no external
Apio setup (and works offline with `BB_NO_NETWORK = "1"` once `DL_DIR` is
populated):
1. Unpacks three SHA-256-pinned Linux x86-64 archives from `DL_DIR`:
   `tools-openxc7` (`2026-09-24`, `45849f8d...`), `xc7z020clg400` chipdb
   (`cbe3cf3a...` → `36fdf665...`), and `tools-oss-cad-suite` (`2026-09-15`,
   `538eb063...`), with `S = "${WORKDIR}/rtl"` for clean SPDX generation.
2. Runs `axi_led_ctrl_tb.v` under `iverilog`/`vvp`, verifying skewed `AW`/`W`
   writes, `INCR`/`WRAP` bursts, `DECERR`, bounce rejection, debounced
   `SW`/`BTN` interrupts, partial/full `W1C` clears, and `IRQ_TRIG`.
3. Executes `yosys` → `nextpnr-xilinx --freq 100` → `fasm2frames` →
   `xc7frames2bit` with zero warnings and **`Fmax = 123.55 MHz`** vs `100.00 MHz`.
4. `bit2zynqbin.py` extracts the timestamp-free `'e'` payload (`4,045,564` B,
   SHA-256 `e85819ff...`), 32-bit byte-swaps it for `zynq-fpga` PCAP DMA (sync
   word `66 55 99 aa`), and writes deterministic
   `/lib/firmware/pynq-z1-axi-led.bin` (`SHA-256 cc840c36...`; the earlier
   silicon-tested pre-IRQ revision had hashes `8c21c80d...` / `175afab6...` at
   `123.53 MHz`).

---

## 6. Linux kernel integration: Device Tree Overlays and platform driver without `/dev/mem`

### 6.1. Retiring `/dev/mem` and runtime vs boot-time DT Overlays

With `CONFIG_STRICT_DEVMEM=y` and `CONFIG_IO_STRICT_DEVMEM=y` active, PL nodes
stay out of the base PS-only DTB and are applied via two `&fpga_full` overlays:
- **`zynq-pynq-z1-axi-led.dtso`** (`.dtbo` SHA-256 `ce03252c...`; pre-IRQ
  `fb817dff...`) specifies `firmware-name = "pynq-z1-axi-led.bin"`, `<&clkc 15>`
  (`FCLK0`), and `interrupts = <0 29 4>;` for runtime Linux programming via
  `modprobe pynq-fpga-ovl` (~266 ms over PCAP DMA);
- **`zynq-pynq-z1-axi-led-ext.dtso`** (`bdeb8200...`; pre-IRQ `fd36a3ff...`)
  sets `external-fpga-config` for bench FIT `image.ub#conf-axi` when U-Boot has
  preloaded a `PS7` bitstream under `pl_enable_axi=1` (in the hardened release
  bootloader, `BOOTCOMMAND` boots only `conf-1` or `conf-b`, so PL is always
  loaded dynamically in Linux).

### 6.2. Platform driver `pynq-axi-led.ko` and threaded `IRQF_ONESHOT` handling

`pynq-axi-led.ko` auto-binds to `"openxc7,pynq-z1-axi-led-1.0"` via `eudev`:
1. Enables `s_axi_aclk` (`FCLK0`), claims `40000000-40000fff` in `/proc/iomem`
   (blocking `/dev/mem` `mmap` with `Operation not permitted`), and checks
   `"PYN1"`.
2. Registers `pynq-z1:green:ld0..3` in `leds` and exposes sysfs attributes
   (`device_id`, `fclk_hz`, `cycle_count`, `led_state`, `led_hw_mode`,
   `switches`, `buttons`, `scratch`, `irq_count`, `irq_last_events`,
   `irq_enable`, `irq_trigger`).
3. Registers a threaded `IRQF_ONESHOT` interrupt handler:
   - `pynq_axi_led_isr_hard` computes `IRQ_STAT & IRQ_EN` (leaving masked bits
     untouched), clears active bits via `W1C`, and immediately reads back
     `IRQ_STAT` to flush posted `M_AXI_GP0` writes before GIC EOI;
   - `pynq_axi_led_isr_thread` calls `sysfs_notify(&dev->kobj, NULL,
     "irq_count")` in process context, waking `poll(POLLPRI)` listeners.
   Devres (`devm`) LIFO teardown disables `IRQ_EN_REG = 0` before `free_irq`,
   LED unregistration, unmap, and clock disable.

On physical `pynq2` (build `ef23d2ca...`), both runtime `modprobe pynq-fpga-ovl`
(`99.93 MHz`, `heartbeat` LED0 transitions, clean `/proc/iomem` release on
`rmmod`) and `#conf-axi` boot (`99.96 MHz`, rejecting duplicate overlay load
with `already present` in `dmesg`) were confirmed. `pynq-axi-sysfs-check`
validates `/proc/interrupts` registration and `irq_trigger` → `poll(POLLPRI)`
delivery. Excerpt from the live runtime PCAP load and sysfs check on `pynq2`:

```text
[   17.095154] fpga_manager fpga0: writing pynq-z1-axi-led.bin to Xilinx Zynq FPGA Manager
[   17.383436] pynq_fpga_ovl: applied overlay pynq-z1-axi-led.dtbo (changeset 1)
[   17.397629] pynq-axi-led 40000000.axi-led-ctrl: probed OpenXC7 M_AXI_GP0 peripheral ('PYN1', FCLK0=100000000 Hz)
fpga_manager state : operating
/proc/iomem claim  : 40000000-40000fff : 40000000.axi-led-ctrl
sysfs device_id    : 0x50594e31 (PYN1)
CCF fclk_hz / meas : 100000000 Hz / +20040411 cycles in 0.2005 s -> 99.93 MHz
```

---

## 7. Verified Boot, atomic A/B updates, and bit-for-bit reproducibility

### 7.1. RSA-2048 FIT Verified Boot and closing U-Boot bypass vectors

`pynq-u-boot-spl-release` pairs FIT signature enforcement with command-surface
lockdown:
- `CONFIG_BOOTDELAY=-2` and `CONFIG_AUTOBOOT_KEYED=y` without `CTRLC` block
  interactive UART shell escape;
- disabling `DISTRO_DEFAULTS`, external `boot.scr`, `LEGACY_IMAGE_FORMAT`, and
  `CMD_BOOTZ` prevents booting unsigned scripts or raw `zImage` binaries;
- `pynq-fit-keys-native` embeds the RSA-2048 public key with `required = "conf"`
  into `u-boot.img` (`41c9ac3d...`), and `pynq-z1-fit-signed` signs
  `image.ub` (`f9e1750e...`).

Verify the embedded public key and FIT signature on the host with:

```bash
DEPLOY="tmp/deploy/images/pynq-z1"
dumpimage -T flat_dt -p 1 -o /tmp/uboot-ctl.dtb "$DEPLOY/pynq-z1-spl-release/u-boot.img" &&
fdtget /tmp/uboot-ctl.dtb /signature/key-pynq-fit required &&
fdtget -t bx "$DEPLOY/pynq-z1-fit-signed/image.ub" /configurations/conf-1/signature-0 value | head -c 48 && echo
rm -f /tmp/uboot-ctl.dtb
```

Corrupting kernel or FDT bytes in `image.ub` in QEMU aborts boot with
`Bad Data Hash`.

### 7.2. Field A/B updates and `SLCR.REBOOT_STATUS` persistence across panic resets

`wic/pynq-z1-ab-sd.wks` creates four primary MBR partitions: `boot` (FAT32,
128 MiB holding `image_a.ub` and `image_b.ub`), `rootfs_a` (`mmcblk0p2`),
`rootfs_b` (`mmcblk0p3`), and `data` (`mmcblk0p4`, 32 MiB).

Automatic fallback requires a one-shot trial flag that survives warm and panic
resets without writing SD media, yet clears on cold power-off. Silicon testing on
`pynq2` revealed that Linux's `zynq_slcr_system_restart()` (`arch/arm/mach-zynq/slcr.c`)
writes `reboot & 0xF0FFFFFF` to `SLCR.REBOOT_STATUS` (`0xF8000258`) before
asserting `PSS_RST_CTRL = 1`, clearing bits `[27:24]` while **preserving upper
nibble `[31:28]`**. `pynq-z1-spl-release.cfg` therefore stores its one-shot
marker in `0xf0000000` (`0xa0000000`, quoting `'&'` and `'|'` for Hush).

`/usr/sbin/pynq-ab-update` manages the slot state machine from userspace
(requiring `active_slot == booted_slot` and no pending `try_slot` before
`install`, checking `ext4` `0xEF53`, FDT `0xD00DFEED`, and
`/configurations/conf-*/signature*` nodes, flushing caches via `BLKFLSBUF` +
`POSIX_FADV_DONTNEED` prior to read-back verification, and preserving
`board_ethaddr` when atomically rewriting `uEnv.txt`):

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

# 4. Rollback: if run after an automatic fallback to the old slot, clears failed try_slot;
# if run with no pending trial, switches active_slot to the alternate slot for next reboot:
sudo /usr/sbin/pynq-ab-update rollback
```

On physical `pynq2` silicon (release build `69f87cd8...` carrying the identical
`u-boot.img` `41c9ac3d...`), a two-cycle test confirmed that 93 real-UART
`Ctrl-C` bursts were ignored, unbootable `conf-b` panicked after `rootdelay=2`
and rebooted via `panic=5`, `0xa0000000` survived `PSS_RST_CTRL`, U-Boot fell
back to `conf-1`, and `pynq-ab-update rollback` cleared `try_slot=b`. The full
`install a → b → commit` cycle was verified in QEMU.
Excerpt from the continuous two-cycle hardware fallback UART log on `pynq2`:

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

### 7.3. OS hardening and cold no-`sstate` bit-for-bit reproducibility

Release images strip `debug-tweaks`, lock `root:*:` and `pynq:*:` (`1000:1000`,
`0700 /home/pynq`), set `DROPBEAR_EXTRA_ARGS="-w -s -g"`, apply `pynq-hardening`
`sysctl` settings, exclude `pynq-axi-check`, and restrict
`/etc/sudoers.d/pynq-operator` to five exact commands:
`/usr/sbin/pynq-ab-update`, `/sbin/modprobe pynq-fpga-ovl`,
`/sbin/rmmod pynq-fpga-ovl`, `/sbin/rmmod pynq-axi-led`, and `/sbin/reboot`.

Five fixes uncovered during the cold no-`sstate` audit ensure bit-for-bit
identical `.wic` output across separate build directories and timestamps:
- fixed ext4 `--fsuuid` (`6f5c9c10-7b21-4e3a-9d01-50594e51000{2,a,b,d}`) in both
  `.wks` files;
- `mkdosfs --invariant` on `/boot` to eliminate wall-clock timestamps in the
  FAT32 `boot` volume-label entry;
- removing unused `u-boot-xlnx-scr` from `MACHINE_ESSENTIAL_EXTRA_RDEPENDS` in
  `conf/machine/pynq-z1.conf`, which otherwise installed `${DATETIME}`-stamped
  files under `/boot`;
- pinning single-threaded `EXTRA_OEMAKE += 'KGZIP="pigz -p 1"'` (`pigz-native`)
  in `linux-pynq-mainline_7.3.7.bb` instead of host `/usr/bin/gzip`;
- pinned `SOURCE_DATE_EPOCH = "${SOURCE_DATE_EPOCH_FALLBACK}"` on local-file
  recipes plus a shared `PYNQ_FIT_KEY_DIR`.

A complete cold offline build from scratch (`5,297` BitBake tasks, empty
`SSTATE_DIR`, `BB_NO_NETWORK = "1"`, layer materialized from Appendix A in
`/var/tmp/pynq-cold-repro` via `TEMPLATECONF`) matched `~/yocto/build-mainline`
with **zero byte differences** across all 15 deployed binaries and all three
`.wic` images (`81a0a793...`, `e214b548...`, and the 426 MiB `1dbc2f46...`;
second-machine verification remains open).

---

## 8. Artifact matrix and post-power-on board checklist

### 8.1. Current build checksums (`DISTRO = "pynq-z1-mainline"` `1.0`)

The table separates verification of the current binary from prior silicon
validation of the corresponding subsystem on `pynq2`:

| Artifact under `tmp/deploy/images/pynq-z1/` | Current SHA-256 | Current binary verified on | Prior subsystem validation on `pynq2` silicon |
|---|---|---|---|
| `pynq-z1-spl-lab/boot.bin` (`gen_ps7_init_pynq_z1.py`) | `41d4d205820668140a7cba7105dd4bbb6713d2fb1182c6c07c9dc8fe40750ce6` | `684/684` ref match; QEMU boot + `clk_summary` | `1944cdce...` (identical DDR3/PLL Silicon 3.0 ops + `memtester 128M 1`) |
| `pynq-z1-spl-lab/u-boot.img` | `fee045832be3f08983522b5c9d60d3fc73a4f8d69401f233853cb4fa5cb7ebca` | Byte-identical binary: `pynq2` silicon + QEMU | Cold SD boot on `pynq2` (paired with `1944cdce...`) |
| `pynq-z1-spl-release/boot.bin` (`gen_ps7_init_pynq_z1.py`) | `400247b3f8b9c17248a94ffee1d4bafc6e385ebab6524873045320f7a1220125` | `684/684` ref match; QEMU Verified Boot | `f0184bce...` (two-cycle fallback & 93 `Ctrl-C` bursts on `pynq2`) |
| `pynq-z1-spl-release/u-boot.img` (RSA-2048 + A/B SLCR) | `41c9ac3dd1c72077f7568d819b015f64e53ac7266375ab2fdab488f6dae7aa8c` | Byte-identical binary: `pynq2` silicon + QEMU | Verified `conf-b → panic=5 → conf-1` fallback on `pynq2` |
| `/lib/firmware/pynq-z1-axi-led.bin` (`M_AXI_GP0` + `IRQ_F2P`) | `cc840c36764d3262a927ef3f6fcfe91ae881e67212e87972d2ab83ab890e037f` | `iverilog`/`vvp` sim, `123.55 MHz` route, 2 syntheses | `175afab6...` (pre-IRQ bitstream verified over PCAP DMA on `pynq2`) |
| `devicetree/zynq-pynq-z1-axi-led.dtbo` (runtime + IRQ) | `ce03252c8f74d797166bd686d3689484b9b7710cbf47947531060596b93990bf` | Build-time `fdtoverlay` check | `fb817dff...` (`modprobe`/`rmmod pynq-fpga-ovl` on `pynq2`) |
| `devicetree/zynq-pynq-z1-axi-led-ext.dtbo` (`#conf-axi` + IRQ) | `bdeb820067c9b2648134dea85b02f7ae41ef27251f1ca3436fd81e8a89269642` | Build-time `fdtoverlay` check | `fd36a3ff...` (`image.ub#conf-axi` boot on `pynq2`) |
| `zImage` (`Linux 7.3.7`) | `fd9e21779bc0e8c1a42958918963baf43e4b3dac46816d28cd126a53b218ec3f` | QEMU boot in `pynq-z1-mainline` `1.0` images | Same 7.3.7 kernel source/config verified on `pynq2` in FIT `1e9153f9...` |
| `pynq-z1-fit-signed/image.ub` (`conf-1`, `conf-b`, `conf-axi`) | `f9e1750efd96eae9332f2a0e1171c70a1a3968f3ca9ab2cc3c5135409f86a063` | RSA-2048 verified by `pynq-u-boot-spl-release` in QEMU | Prior signed FIT `1e9153f9...` verified on `pynq2` |
| `pynq-z1-spl-image-pynq-z1.rootfs.wic` | `81a0a7932e60b0f7c86628fc6777a36a80596861571221d80b23a20c6e3e718f` | Hands-free QEMU boot (`clk_summary` + `pynq-axi-led.ko`) | Prior bench WIC `ef23d2ca...` verified on `pynq2` |
| `pynq-z1-release-image-pynq-z1.rootfs.wic` | `e214b5484381480362833a14213c401a8c99b41833828dbf26321a5a17287355` | Single-slot hardened WIC with fixed UUIDs | — |
| `pynq-z1-ab-release-image-pynq-z1.rootfs.wic` | `1dbc2f465ea8f517001b5c69a1158747d3dbeeda3218546eec191f1d7de7aa74` | QEMU SPL → RSA-2048 FIT → Linux 7.3.7; bit-exact across rebuilds | `panic=5` A/B fallback proven on `pynq2` |

### 8.2. Checklist once `pynq2` is powered back on

1. Set `PYNQ_RELEASE_SSH_PUBKEY_FILE` in `conf/local.conf`, rebuild
   `bitbake pynq-z1-ab-release-image`, flash the `.wic` to a dedicated test
   MicroSD card with read-back SHA-256 verification, and write `uEnv.txt` on
   partition 1 as shown in section 2.3.
2. Cold-boot `pynq2` (`Silicon version: 3`) on the generated `BOOT.BIN`
   (`400247b3...`), log in over SSH as `pynq`, and verify `fclk0..3` in
   `/sys/kernel/debug/clk/clk_summary`.
3. Run `sudo modprobe pynq-fpga-ovl && pynq-axi-sysfs-check` to verify both the
   automated `irq_trigger` (`POLLPRI` + `/proc/interrupts`) test and live
   `BTN0..3` / `SW0..1` physical edge interrupts.

---

## Layer source tree (`meta-pynq-z1-mainline`)

All BitBake recipes, `gen_ps7_init_pynq_z1.py`, Verilog RTL and `iverilog`
testbench, Device Tree Overlays, the `pynq-axi-led` kernel driver,
`pynq-ab-update`, and `TEMPLATECONF` templates are published in
[nick-fedchik/Yocto-Linux-PYNQ-Z1](https://github.com/nick-fedchik/Yocto-Linux-PYNQ-Z1)
(`meta-pynq-z1-mainline/`, 68 files; single-file offline extraction is also
available in Appendix A of `docs/PYNQ-Z1-Yocto-Linux-Mainline-Guideline-EN.md`).
