# PYNQ-Z1: toward a reproducible custom build

Draft guides for system engineers

**Status as of December 6, 2026.** First boot of the current image on `pynq2`
is confirmed; this document also records the work plan and acceptance
criteria. A custom Linux DTS was tested on the board; experimental U-Boot
in RAM booted Linux via TFTP. On a separate MicroSD card after cold power-on of
`pynq2`, the complete `pynq-z1-spl-image` WIC with no prebuilt PYNQ binaries
booted end-to-end: factory BootROM → custom U-Boot SPL 2026.01 (`BOOT.BIN`,
cold 16-bit DDR3 initialization) → `u-boot.img` → `boot.scr` → FIT `image.ub` →
Linux 7.3.7 with `chronyd` time sync, one software `reboot` and two
`PSS_RST_CTRL` resets (`pynq2`'s original reference card remains untouched). A
separate OpenXC7 PL design was built, simulated and loaded via JTAG: under the
stock bootloader LED0 was visually confirmed to blink about once per second, and
atop the custom SPL stack after PS-PL level-shifter isolation `openFPGALoader`
reported `init 1 done 1` while Linux and networking stayed active.

## 1. Goal and boundaries

The goal is a PYNQ-Z1 Yocto image whose **replaceable** components are built
from available sources and pinned configurations. A separate deliverable is
an open build of our own PL design using OpenXC7. The existing PYNQ Base
Overlay is not automatically reproduced.

| Component | Current state | Next result |
|---|---|---|
| BootROM | Factory ROM inside Zynq-7000 | Treat as an immutable prerequisite |
| First stage and U-Boot | Custom SPL and U-Boot 2026.01 passed cold boot and Verified Boot + A/B fallback on `pynq2`; open `gen_ps7_init_pynq_z1.py` generator from UG585 equations (`684/684` ops) verified in QEMU | Cold boot of generated `BOOT.BIN` (`400247b3...`) when `pynq2` is powered on |
| `boot.scr` | Bench `boot.cmd` loads `uEnv.txt`, `fpga.bit`, and `image.ub#conf-axi`; release profiles omit external `boot.scr` in favor of a compiled-in `BOOTCOMMAND` enforcing signed FIT and `a`/`b` slot selection | Maintain in final image profile |
| Kernel | Linux 7.3.7 built from source with built-in `zynq-fpga` / `of-fpga-region` / `IO_STRICT_DEVMEM` and validated on `pynq2` | Ongoing maintenance of the 7.3.y config |
| Device tree | Custom Linux DTS (`slota`/`slotb` with `rootdelay=2 panic=5`), U-Boot DTB, and two `.dtbo` files with `IRQ_F2P[0]` (`<0 29 4>`); per-board MAC via `uEnv.txt` | Extend DT overlays for future PL blocks |
| Rootfs and WIC | Standalone `DISTRO = "pynq-z1-mainline"` `1.0`; cold no-`sstate` offline build (`5,297` tasks) matched byte-for-byte across all WICs (`81a0a793...`, `e214b548...`, `1dbc2f46...`) | Second-machine bit-for-bit check; physical SD flashing of `ab-release-image` with operator key |
| PL | Offline OpenXC7 RTL synthesis in BitBake from `DL_DIR`, `M_AXI_GP0` + `SW`/`BTN` debouncer + `IRQ_F2P[0]` (`123.55 MHz`, `cc840c36...`) and threaded ISR in `pynq-axi-led.ko` | Verify live physical `BTN`/`SW` `IRQ_F2P` edges when `pynq2` is powered on |

The current experimental WIC has booted on `pynq2`, but full acceptance
remains open. It enables `debug-tweaks` for initial access and must be used only
on an isolated bench. It and the base WIC should remain unchanged as
reference artifacts.

### Kernel policy

The project selects **Linux 7.3.y**; the current recipe pins 7.3.7. As of
December 5 kernel.org classifies 7.3.7 as stable, not longterm. In a
[message of November 2, 2026](https://lore.kernel.org/all/2026110241-yarn-tweak-084d@gregkh/),
the stable maintainer planned 7.3.y as the next LTS branch; that is an
expectation, not an official designation or a guaranteed support period. Check the
[official release list](https://www.kernel.org/releases.json) and maintainer
announcements.

Updates within 7.3.y must be separate, controlled changes: verify source
provenance, update the pinned version and checksum, rebuild modules, DTB, FIT
and image, test on the board and record the result. The recipe does not update
7.3.7 automatically. Check the status of 7.3.y after the 7.4 release and
regularly thereafter: if it is not designated longterm, ordinary stable
maintenance could soon end. If end of support is announced or the plan
changes, make a separate decision between maintaining fixes ourselves and
moving to a supported branch, for example after evaluating 6.18.y. This plan
does not switch branches automatically; do not call it LTS before confirmation.

## 2. BootROM responsibilities and limits

After reset the factory BootROM runs on the first Cortex-A9. For SD boot it
determines the boot mode, reads the image header, loads the first program into
on-chip memory (OCM), and transfers control to it. The second processor waits
for a later start. BootROM does not itself load Linux or U-Boot from a FIT;
later stages perform those steps.

```mermaid
flowchart LR
    R["Reset and boot mode"] --> ROM["BootROM in chip ROM"]
    ROM -->|"SD: header and first program"| OCM["OCM: FSBL or SPL"]
    OCM --> INIT["PS and DDR initialization"]
    INIT --> UB["U-Boot"]
    UB --> FIT["FIT: kernel and DTB"]
    FIT --> ROOT["Linux: rootfs on SD"]
```

This diagram describes the **target SD path**; how artifacts are passed
between stages depends on the implementation. BootROM resides in the chip's
internal ROM: neither writing a new SD card nor configuring PL replaces it.
We do not claim the ability to rewrite or rebuild BootROM for the installed
Zynq. Changing ROM requires a different hardware implementation, not a new
Yocto image. [AMD UG585](https://docs.amd.com/r/en-US/ug585-zynq-7000-SoC-TRM/Introduction?contentId=PvZeLartPjz3snIQEJvTLg)
describes the initial boot.

JTAG can help run and debug later code where configuration permits, but does
not rewrite ROM; access depends on boot mode and security state. Do not change
eFUSE, keys, QSPI or other persistent storage in these experiments. Programming
eFUSE can be irreversible.

## 3. Work order and dependencies

```mermaid
flowchart TD
    A["1. Board baseline"] --> B["2. Custom DTS and DTB"]
    B --> C["3. Custom U-Boot and boot script"]
    C --> D["4. First stage and custom BOOT.BIN"]
    A --> E["5. OpenXC7: separate PL experiment"]
    D --> F["6. Reproducible PS image"]
    E --> G["Integrate PL into custom image"]
    F --> G
```

PL work can be prepared in parallel; the PS image without a custom PL design
and the full result including PL are distinct milestones. The arrows show
acceptance dependencies, not completed implementation. Stages 1–6 correspond
to sections 4–9.

## 4. Draft: validate the current system on the board

**Inputs:** a separate SD card, UART console, board and the WIC from the
[Linux 7.3.7 guide](PYNQ-Z1-Yocto-Linux-Mainline-Guideline-EN.md). If
possible, keep a second card with the reference image. First boot of the
experimental WIC on `pynq2` is recorded in section 6.1 of that guide; this
does not establish that the base WIC has booted.

1. Prepare an isolated bench and a log; check power, SD boot mode and UART
   115200 8N1 without flow control. Write SD only using the base guide's
   device checks: writing destroys data on the selected medium.
2. Record the image SHA-256, source revisions and complete UART log from power
   on through login. On the board check `uname -r`, the kernel command line,
   rootfs type and device; separately test Ethernet, DHCP and SSH on the bench.
3. Check which drivers are built in and which require modules: the current
   recipe does not add the complete `kernel-modules` package. Do not treat
   missing functionality as proof of faulty hardware without reviewing the
   configuration.

**Acceptance:** a saved log confirms Linux 7.3.7, root on `/dev/mmcblk0p2`,
console access and network test results. If boot fails, record the last
successful stage and do not proceed to writing persistent storage. Use the
other card for comparison.

## 5. Draft: custom device tree

**Goal:** remove DTB extraction from the prebuilt `image.ub`. Inputs include
board and SoC documentation, public upstream DTS/DTSI, Linux 7.3 driver
bindings and the existing DTB as reference material with verified provenance.
Check licenses and compatibility of any reused source; do not present a
decompiled DTB as an independently developed DTS.

1. Record the actual board revision and check memory, MIO, UART, SD, Ethernet
   PHY, clocks and power against the board schematic and documentation. Do
   not transfer settings from another board merely because it has a similar
   Zynq.
2. Create and version a DTS for PS devices, initially without unvalidated PL
   nodes. The first stage, not DTS, sets up the required PLL, MIO and DDR;
   their description and actual initialization must agree.
3. Build the DTB from the same kernel source version, run applicable binding
   schema checks and review warnings. Replace only the DTB in a **separate**
   FIT, retaining other reference-image components for comparison.
4. Check console, RAM size, SD and ext4 access, Ethernet and other claimed
   devices; compare UART logs and driver messages.

**Acceptance:** the board boots using a DTS obtainable and buildable from
public sources; provenance, binding checks and limitations are recorded.
Successful DTS compilation does not prove electrical configuration or board
operation.

**Current experiment:** `experiments/pynq-z1-dts/zynq-pynq-z1-ps-draft.dts`
compiles with the Linux 7.3.7 sources and describes basic PS devices and a
PHY at address 0. It is not included in the WIC; one boot on `pynq2` and the
binding schema results are described below. The shared DTS deliberately leaves
the MAC out.
Its CPU operating points, `650000/325000` kHz at `1000000` µV, come from the
tested reference DTB rather than SoC defaults; their provenance and agreement
with board documentation still require confirmation.

An experimental per-board FIT can set the MAC in the DTB before creating the
FIT, not afterwards: changing the DTB inside a completed FIT breaks its hash.
Linux 7.3.7 checks `mac-address` before `local-mac-address`; U-Boot can also
modify the DTB. The experimental `stage-board-fit.sh` in the same directory
prepares a separate FIT with `local-mac-address` from the old reference DTB,
not the draft DTS. One boot on `pynq2` confirmed the intended MAC in the live
DT and `eth0`, and the expected IP via DHCP. Repeated cold boots and
applicability to other boards remain untested.
The script is a local research artifact, not a finished universal procedure:
use a DTB, ITS and kernel from the same build. It refuses an existing output
directory; after an error, a newly created directory may be incomplete and
must be inspected separately. U-Boot's `ethaddr` environment variable may
change the value passed to Linux; its state on this board is not established,
although the live DT contained the intended MAC in this test.

For the next test, a separate local
`experiments/pynq-z1-dts/pynq2-mac-test.wic` was prepared with the `pynq2`
FIT: SHA-256
`403d0b3d1100d9cd88c1b8a3e72d3ffe4826ca331dba13a6cfbe386ba18f7b9a`.
Its boot files and unchanged root partition were checked on the host. The WIC
itself was not written to the card: its FIT was used to replace only
`image.ub` on the existing card after backing up its partitions. See section
6.2 of the Linux guide for the actual boot result. The reference WIC was not
modified. This is a bench artifact with a specific MAC, not a universal image.

**Investigating MDIO delay.** The first boot log, with a random MAC, has a gap
between the `macb` message at 1.30 s and GEM registration at 39.54 s. The active
Ethernet node in the reference DTB has no PHY child. In Linux 7.3.7 the driver
falls back to an MDIO scan in that case; this is a possible cause, not a
measured explanation.

A separate FIT was prepared locally for the experiment:
`experiments/pynq-z1-dts/pynq2-phy-fit-draft/image.ub` (SHA-256
`7755737af601e298ff1b788d51763e5cc8ba8c434dc8758335aedf4f27a553f3`).
`stage-phy-fit.sh` adds PHY address 0 and a `phy-handle` to the same reference
DTB while preserving the `pynq2` MAC. After separately approved FIT replacement
on the card, one boot confirmed PHY, MAC, DHCP and ping; `macb` registered
at 1.51 s versus 39.54 s in the previous boot. The beginning of the UART log
was missed; timings were also retrieved from `dmesg`. The first repeated cold
boot registered `macb` at 1.54 s, and the second and third at 1.52 s; all
three confirmed MAC, PHY, DHCP and ping. This supports the hypothesis but
does not prove the precise cause; repeat the comparison with the previous
FIT if needed. This FIT uses a modified reference DTB and does not test the
draft custom DTS.

### 5.1. Prepare a FIT from the custom DTS

These commands use the project's `experiments/pynq-z1-dts` files: the draft
DTS, `stage-source-dt-fit.sh` and `stage-board-fit.sh`. Another engineer
needs those files supplied with the guide or published; they are currently
local experimental files, not a Yocto recipe. The public inputs and Linux
7.3.7 build from the mainline guide are prerequisites. `zImage` and
`image.its` must belong to that same build: the script does not check kernel
provenance. Supply your **own unique** unicast MAC and a new output directory:

```bash
cd "$HOME/yocto"
KERNEL="$HOME/yocto/build-mainline/tmp/work-shared/pynq-z1/kernel-source"
REFERENCE="$HOME/yocto/build-mainline/tmp/deploy/images/pynq-z1/pynq-mainline"
OUTPUT="$HOME/yocto/experiments/pynq-z1-dts/source-fit-device1"
MAC="b2:08:70:48:39:df" # example for our pynq2 board only
sh experiments/pynq-z1-dts/stage-source-dt-fit.sh \
  "$KERNEL" "$REFERENCE" "$OUTPUT" "$MAC"
sha256sum "$OUTPUT/fit/image.ub"
```

The script checks the kernel source version, compiles the DTS, sets the MAC
and creates a FIT in a separate directory; it does not overwrite an existing
directory or write an SD card. A failure after directory creation can leave
an incomplete result; inspect it before removing it separately or choosing
another name.

On our host, `dtc` compiled the DTS; a targeted `dtschema` 2026.9 check for
MACB, Ethernet PHY, UART and Arasan SDHCI produced no diagnostics. Full
validation **did not pass**: `digilent,pynq-z1` is absent from the Linux
7.3.7 board schema and inherited SoC nodes also produce diagnostics. The
experiment includes a local proposal,
`0001-add-pynq-z1-board-compatible.patch`: on a copy of the schemas it removed
the board-compatible error, but 17 diagnostics remained. Diagnostics of the
same kinds appeared with upstream `zynq-zybo-z7.dts`; that does not prove they
are harmless. The patch is not an accepted upstream change; full schema
acceptance remains open.

The current bench FIT `pynq2-source-dt-fit-v2/fit/image.ub` has SHA-256
`e1de0eda89ab61d2c7e8ac85e87dc1e1c064bb6c57e951ab728ce7607517c7d3`.
Unlike the reference DTB, the draft does not enable USB or QSPI or describe
the existing PYNQ PL/UIO nodes; fabric clocks are also configured differently.
It also omits `earlyprintk` and `uio_pdrv_genirq.of_id="generic-uio"`; CPUFreq
with the stated table has not been tested with this DTB. These are temporary
experiment limitations, not a compatible replacement for the full PYNQ DTB.
The hash identifies this particular FIT; another build may have a different hash.
Prepare a return to the tested FIT in advance; writing or restarting requires
separate approval. Check UART, RAM, SD/rootfs, MAC, PHY and networking, and
account for features missing from the DTS; a successful boot does not close
schema validation or testing of all devices.

### 5.2. First boot with the custom DTS

With separate approval, only `image.ub` was replaced on `pynq2`. Linux 7.3.7
booted, and the UART console and ext4 rootfs on `/dev/mmcblk0p2` worked. The
kernel reported 512 MiB RAM; `macb` registered at 1.51 s, RTL8211F was found
at address 0, the MAC was `b2:08:70:48:39:df`, DHCP assigned
`192.168.68.69`, and ping from the laptop succeeded. The live DT confirmed
PHY and MAC; CPUFreq showed available frequencies `325000 650000` kHz.
While mounting the FAT boot partition, Linux reported an improper previous
unmount. The cause is unknown.

After approval, `sync` was run and `/boot` on `pynq2` was unmounted. A
complete copy of `/dev/mmcblk0p1` was transferred to AORUS over SSH: the
SSH key was verified over UART, and the copy's size and SHA-256 were checked
against the unmounted partition. `fsck.fat 4.2 -n -v` checked the copy
without repair and returned exit code 1: the dirty bit was set, and the
primary and backup boot sectors differed at offset 65 (`01`/`00`). Despite
the line about automatically removing the dirty bit, the program reported
`Leaving filesystem unchanged`; the copy's SHA-256 remained unchanged after
the check and matched the partition. No other structural errors were
reported in this run, but this does not guarantee file-content integrity.
`BOOT.BIN`, `boot.scr` and `image.ub` from the copy were separately checked
by SHA-256 against their corresponding saved artifacts; all three matched.
The unmount itself may have written filesystem metadata. No repair was
performed on the card. The partition copy may contain
private data and remains in the private session directory.

With approval, a second copy was used for a repair experiment:
`fsck.fat -a -v` returned 1, and a subsequent `fsck.fat -n -v` returned
0 without reporting a dirty bit or boot-sector difference. A byte-by-byte
comparison showed one change: offset 65, `01` to `00`. The three boot
files still matched their respective artifacts by SHA-256. This result
applies only to the copy and does not establish card health. The original
copy and the unmounted partition retained their pre-experiment SHA-256.
Repairing the card requires a separate decision.

In [Linux 7.3.7 `fs/fat/inode.c`](https://github.com/gregkh/linux/blob/v7.3.7/fs/fat/inode.c),
`sbi->dirty` is read at mount time, and
`fat_set_state()` does not change the flag if the filesystem was already
marked dirty. Thus a clean unmount need not clear a pre-existing warning.
This explains its recurrence given the observed state, but does not establish
why the flag was initially set and does not replace checking or repair.

For an on-board checker, target `dosfstools` 4.2 was built with the existing
Yocto recipe (`bitbake dosfstools`) using the Python profile described in
the base guide. The ARM `fsck.fat` SHA-256 is
`7518c8c1eab0bb25f2631f1cc2e1f1479e27a9625a2e71d57e13e76d014438d5`.
It was placed over verified SSH only in tmpfs at
`/run/pynq2-fat-check/fsck.fat`; it disappeared after a restart. On the
board, two temporary copies of the saved partition were tested in tmpfs:
`fsck.fat -n -v` left the first unchanged and returned 1, while
`fsck.fat -a -v` repaired the second. Its subsequent `-n` check returned 0,
and its SHA-256 matched the copy previously repaired on AORUS. Both
temporary copies were deleted; at that stage this did not check or repair the card's
partition. Any card repair requires separate approval, device identification
and a current backup; reassess the plan if the partition has changed.

During approved repair preparation, board and card identity, partition size
and checker SHA-256 were verified; `/boot` was unmounted after `sync`.
The unmounted partition's SHA-256 was
`e55f8feefdbe405175a30d5df8d689eba62106d81f8c3312b927f57135d08eff`,
whereas the earlier backup has
`5ef61364133498a34816533ad7396a4fb2a3a184ff63cf6ed0a19e57649fc328`.
As agreed, work stopped before running `fsck` on the card. The difference
had not yet been investigated at that point. The unmount itself may have
written filesystem metadata.

After separate approval, a new complete copy of the unmounted partition was
made: its SHA-256 matched two further reads of the card. Only two bytes
differ from the earlier copy, in the `image.ub` directory entry: the last
access date changed from `2026-12-05` to `2018-03-09`. The board reported
a 2018 system date during boot, but the exact time and cause of the access
date change have not been established. The three boot-file contents in the
new copy matched the artifacts by SHA-256. `fsck.fat -n` on the new copy
repeated the earlier dirty-bit and boot-sector diagnostics.

On a separate copy of the new snapshot, `fsck.fat -a` changed only byte 65
(`01` to `00`); a subsequent `-n` check returned 0. The repaired copy's
SHA-256 is `74f53f8d09b5c6e3b18f1b78cabfa9f15e8a65d71f29ce6376e5d0e4e2c17edb`.
The card had not been repaired at this stage.

After renewed approval, board and card identity, unmounted state, partition
SHA-256 and checker SHA-256 were verified again. `fsck.fat -n -v` on the
partition returned 1 and matched the new snapshot's output; the partition
SHA-256 remained unchanged. The approved `fsck.fat -a -v` on unmounted
`/dev/mmcblk0p1` returned 1 and wrote repairs. The partition SHA-256 matched
the repaired copy, and a subsequent `fsck.fat -n -v` returned 0. After
mounting `/boot` read-only, all three boot-file SHA-256 values matched the
artifacts.

After the approved warm reboot, `pynq2` booted from SD; Linux 7.3.7, MAC,
DHCP and ping 3/3 worked, and the FAT warning did not appear in UART or
`dmesg`. `/boot` was mounted read-write again by `fstab`, and the temporary
`fsck.fat` in `/run` disappeared. For a clean FAT filesystem the driver sets
the dirty bit on a read-write mount and normally clears it on unmount; the
bit being set during operation alone does not establish a fault. After a
second clean warm reboot, the FAT warning again did not appear; Linux, MAC,
DHCP and ping 3/3 worked. This is not a cold-boot, abrupt-power-loss or
physical-card health test. Partition backups remain in the session directory.

This first boot is not full acceptance: schema diagnostics, cold boots,
long-term stability and functions outside this test remain open. The card
contains the experimental FIT; the previous tested FIT is retained on the
host for recovery.

### 5.3. Network boot as the next experiment

TFTP can transfer the FIT into RAM through U-Boot, while USB-UART controls
the bootloader and captures the log. SD remains the source of `BOOT.BIN`
and rootfs. Such kernel and DTB tests need not involve moving the card;
changes to U-Boot or `BOOT.BIN` require a separate execution and recovery plan.
JTAG is another possible research path, but does not establish a cold boot
through BootROM from SD.

U-Boot initially reported no valid MAC, although Linux got one from the DTB.
Set the board-specific MAC separately in the U-Boot environment and verify
the Linux MAC, since U-Boot may change it in the DTB. Do not run `saveenv`
or write persistent storage as an incidental step. TFTP provides neither
authentication nor signature verification; this debug image is for a
secure test bench only.

On AORUS, the route to `pynq2` currently uses `wlo1` with address
`192.168.68.57`; these addresses may change. The existing `atftpd.socket`
listens on UDP 69 on all addresses and is configured for `/srv/tftp`.
`ufw status` reported `inactive` although the `ufw` unit is active; this
does not establish the state of other filtering rules. Publishing the FIT
in the shared TFTP directory requires separate approval: other reachable
clients may download it. After approval,
`/srv/tftp/pynq2-source-dt-v2-image.ub` was created; a local client
downloaded it from `127.0.0.1`, and the received FIT's SHA-256 matched the
source (`e1de0eda89ab61d2c7e8ac85e87dc1e1c064bb6c57e951ab728ce7607517c7d3`).
The local check alone does not test access from the board. The service
configuration and network rules were not changed; the file remains
available via TFTP.

The existing `boot.scr` loads the FIT at `0x10000000` and runs
`bootm 0x10000000`; this path has already been used for booting from SD.
With separate approval, `pynq2` was restarted and autoboot interrupted.
The following commands were run on this board in U-Boot; the addresses and
MAC are examples for this test bench and must be checked before reuse:

```text
setenv ethaddr b2:08:70:48:39:df
setenv ipaddr 192.168.68.69
setenv serverip 192.168.68.57
setenv netmask 255.255.252.0
ping 192.168.68.57
tftpboot 0x10000000 pynq2-source-dt-v2-image.ub
crc32 0x10000000 ${filesize}
bootm 0x10000000
```

`bdinfo` showed 512 MiB RAM and reserved regions outside the loaded FIT.
Ping succeeded; TFTP transferred 12,329,112 bytes, and the RAM CRC32
`c5e62437` matched the source file. The `hash` command is unavailable in
this U-Boot, so SHA-256 in RAM was not checked. `bootm` verified the FIT
components' SHA-1 hashes; neither CRC32 nor these hashes authenticate the
image. `saveenv` was not run. Linux 7.3.7 booted with ext4 rootfs on SD;
the live DT, PHY 0, MAC, DHCP and ping 3/3 were checked. This initial boot
does not guarantee repeatability. Linux mounted `/boot` read-write again
and repeated the FAT warning; `/boot/image.ub` retained its expected SHA-256.
The card's FAT filesystem had not been repaired at that point. Network variables were not
saved and must be set again after a restart. Agree on restart and recovery
separately before another test.

Another warm reboot and TFTP boot of the same FIT also succeeded: 12,329,112
bytes were received, the RAM CRC32 was `c5e62437`, and both FIT component
SHA-1 hashes were verified during `bootm`. Linux again showed the expected
MAC and DHCP address, and ping succeeded 3/3. After a further warm reboot
without interrupting autoboot, U-Boot found `boot.scr` on `mmc0` and booted
the FIT from SD; Linux and networking worked, and all three boot files
matched the saved artifacts by SHA-256. This checks normal boot from the
existing SD, not recovery after corruption or automatic fallback on TFTP
failure. After boot, `/boot` was mounted read-write and the FAT warning
remained; the partition was later unmounted for repair preparation, which
was stopped as described in section 5.2. Repair was later performed after
separate approval.

### 5.4. System time

After boot, `pynq2` showed March 2018; no `/dev/rtc*` device was found in
the current image. AORUS reported a synchronized system clock, so the
board's clock was set once from its UTC. During the next clean reboot,
`save-rtc.sh` saved the time in `/etc/timestamp`, and `bootmisc.sh` restored
it. After boot the board showed `2026-12-05 19:24:29 UTC`; AORUS showed
`19:24:43 UTC` when queried afterward.

This is not network synchronization: the saved timestamp does not account
for time spent powered off, and without an RTC the clock can lag or drift.
Neither `ntpd` nor `chronyd` was found in the current image.

Public servers `0.pool.ntp.org`–`3.pool.ntp.org` were selected. The Yocto
layer enables the BusyBox NTP client and adds the `pynq-ntpd` SysV service;
the packages and rootfs were built, but the existing WIC was not overwritten.
A temporary client on `pynq2` received responses from four servers and
corrected the clock; start, repeated start and stop were tested on a temporary
copy of the service.

With separate approval, the current SD was updated with a separate binary
`/usr/local/libexec/pynq-ntpd-busybox`, the `/usr/sbin/ntpd` link, the
layer's service and configuration, and SysV links. The system
`/bin/busybox.nosuid` was not replaced. This is an incremental rootfs update,
not a write of the built WIC; in the built Yocto rootfs `/usr/sbin/ntpd`
links to the system BusyBox.

Start, repeated start and stop were checked for the installed service. After
a warm reboot it started automatically in runlevel 5, networking worked and
the FAT warning did not recur. Board and AORUS times agreed to the second
when queried sequentially. After boot, a read-only `adjtimex` query showed
PLL enabled but also `STA_UNSYNC` and `maxerror` of 16000000 microseconds;
the kernel reports an unsynchronized state. Source analysis explains the
observation: BusyBox 1.36.1 adjusts the clock with `adjtimex` without
passing `ADJ_MAXERROR`; Linux 7.3.7 increases `maxerror` and sets
`STA_UNSYNC` again at the limit. This explanation is based on the source
and observed state, not a separate test that changes `maxerror`.

Name-resolution retry was tested using a separate unprivileged process in a
temporary `chroot`: the name initially failed to resolve, then was added to
the isolated `/etc/hosts`, after which the client resolved it and sent a
query to `127.0.0.1`. The system DNS and running service were unchanged.
This tests name-resolution retry, not an actual delayed DNS service during
boot. Cold boot was not tested. Public NTP is
unauthenticated and is not a trusted time source for security-sensitive uses.

Chrony was selected as the next client. The Yocto build now uses pinned
`meta-openembedded` revision `96c2c78e13ff1b954715ff3c6d26bddd50a02509`,
a configuration with public servers and `rtcsync`, and builds Chrony 4.5 and
a rootfs with `chronyd` and `chronyc` without the `pynq-ntpd` service.
The configuration was checked on the ARM board with `chronyd -p` without
starting the daemon. The WIC was not overwritten; the current SD and BusyBox
service were not changed. Chrony synchronization, kernel status and automatic
startup on the board have not yet been tested.

To undo **this specific incremental installation** on `pynq2`, provided
these files and links have not been changed since installation:

```sh
set -e
/etc/init.d/pynq-ntpd stop
rm -f /etc/rc0.d/K20pynq-ntpd /etc/rc1.d/K20pynq-ntpd /etc/rc6.d/K20pynq-ntpd
rm -f /etc/rc2.d/S60pynq-ntpd /etc/rc3.d/S60pynq-ntpd /etc/rc4.d/S60pynq-ntpd /etc/rc5.d/S60pynq-ntpd
rm -f /usr/sbin/ntpd /usr/local/libexec/pynq-ntpd-busybox
rm -f /etc/init.d/pynq-ntpd /etc/default/pynq-ntpd
rmdir /usr/local/libexec /usr/local 2>/dev/null || true
sync
```

Do not use these commands on another image or without checking the paths:
in the complete Yocto image they may belong to packages.

## 6. Draft: U-Boot, script and FIT

**Goal:** build U-Boot and `boot.scr` from source and generate FIT in Yocto,
while a validated first stage may remain an interim dependency.

An initial `u-boot-xlnx` 2026.01 build was produced in Yocto from source
revision `9a86d4351c5e29db068a2a0e230b74d4fbd55997`, using
`xilinx_zynq_virt_defconfig`. Its default DTB describes ZC706, not PYNQ-Z1;
this is only a reference build, not an image to run on the board.

A separate `pynq-u-boot-lab` recipe now builds a PYNQ-Z1 DTS with 512 MiB
RAM, UART0, SDHCI0, GEM0 and PHY address 0. `u-boot.bin`, `u-boot.dtb` and
`u-boot.elf` are deployed separately; the default provider and reference WIC
are unchanged. SPL, autoboot, environment persistence, flash commands, MMC
and FAT writes, the ext4 write command and persistent UEFI variables are
disabled. This does not guarantee that all writes are prevented. The recipe
and build command are in
the [guide](PYNQ-Z1-Yocto-Linux-Mainline-Guideline-EN.md#33-incremental-hardware-bring-up-and-ddr3-stress-testing).

A diagnostic run of the existing U-Boot on `pynq2` showed 512 MiB RAM, relocation
at `0x1fef5000`, and a reserved range of `0x1dac6000–0x1fffffff`. The lab
`u-boot.bin` has entry point `0x04000000` and size `0xd26b0` bytes: loading
it there occupied `0x04000000–0x040d26af`, outside that recorded
reservation. The compiled initial stack pointer is `0xffff1f20`, outside
DDR. Reaching the prompt was confirmed on this board; it is not a complete
test of OCM.

The new U-Boot's source shows that early initialization disables the MMU
and D-cache; that does not replace cleaning dirty cache data from the
previous bootloader. On `pynq2`, stock U-Boot 2024.01 loaded `u-boot.bin`
via TFTP, checked its size `0xd26b0` and CRC32 `8da0af66`, then ran
`dcache off`, `icache off` and `go 0x04000000`. UART showed U-Boot 2026.01,
the PYNQ-Z1 model and a prompt; its `bdinfo` showed relocation at
`0x1ff23000`. The first attempt hit a PHY autonegotiation timeout; after
returning to SD boot, the retry succeeded. A `reset` restored normal SD boot
and SSH. CRC32 checks the transfer but does not authenticate the image.
Return from `go` is not guaranteed: the new U-Boot may overwrite the
relocated old one.

In a subsequent test, the new U-Boot assigned a random MAC address, replaced
with the `pynq2` address using `env set -f ethaddr` in volatile environment.
It successfully ran `ping`, loaded the previously tested FIT via TFTP at
`0x10000000` and checked CRC32 `c5e62437`. `bootm` verified the kernel and
DTB SHA-1 hashes in the FIT and booted Linux 7.3.7; the rootfs was mounted
from `/dev/mmcblk0p2`, and SSH and the Linux MAC were verified. CRC32 and
SHA-1 here do not authenticate the image. SD reads by the new U-Boot and
automatically using the new FIT in the WIC remain untested.

Separate `pynq-z1-linux-dtb` and `pynq-z1-fit-lab` recipes compile the
tested DTS against the current kernel headers and create a FIT with
`zImage`, the DTB and SHA-256 hashes. On `pynq2`, lab U-Boot loaded this
FIT via TFTP, checked CRC32 `abcb472d`, verified both SHA-256 hashes and
booted Linux 7.3.7 with its rootfs on SD; MAC and SSH were checked. The FIT
is unsigned and its source DTB has no fixed MAC; the U-Boot environment
provided it. Rebuilding the FIT with the same inputs in this build produced
the same SHA-256; a clean build on another machine has not been checked.
The recipe reads `zImage` via a deploy-directory symlink, so manual changes
or another kernel's parallel deploy could substitute the input. The recipes
do not replace the current WIC.

The separate `pynq-z1-integrated-image` combines the existing PYNQ
`BOOT.BIN` with the generated custom `boot.scr` and Yocto FIT. Its WIC boot
partition matches the respective artifacts byte for byte. In QEMU, this WIC
with lab U-Boot reached the Linux `login:` prompt. On the board, stock
U-Boot 2024.01 verified the new FIT's SHA-256 hashes with `iminfo`, while
the custom script run from RAM booted the previously installed SD FIT even
with stale `bootargs`. A physical boot of the new WIC remains untested; it
does not replace the existing card.

The image separately reached the U-Boot 2026.01 prompt in QEMU
`xilinx-zynq-a9` without a disk or network and reported the custom board
model. In this emulation, `sf`, `erase`, `fatwrite`, `ext4write` and
`saveenv` were unavailable. The `mmc` help still lists `write` and `erase`
even though their implementations are disabled by `CONFIG_MMC_WRITE`;
other potentially dangerous MMC subcommands also remain. Do not use them
on the board. This does not test the physical board or handoff from the old
U-Boot.

In the same emulation, after `dcache off` and `icache off`,
`go 0x04000000` started the lab image again and reached the prompt. This
tests a 2026.01 → 2026.01 transition, not 2024.01 → 2026.01; the result
cannot be assumed to apply to the physical board.

1. Pin the U-Boot revision, Zynq/PYNQ-Z1 configuration, its own DTB and the
   control-transfer method. The Linux DTS and U-Boot DTB are separate
   artifacts, even though both describe the board.
2. Write the boot-script source with explicit FIT and rootfs names; build
   `boot.scr` using `mkimage`. Include the 7.3.y kernel and custom DTB in FIT;
   align load addresses with memory and U-Boot configuration.
3. Define recipe dependencies so changes to the kernel, DTB or script rebuild
   FIT and WIC; do not rely on manually copying a stale `image.ub`. Verify
   that the FIT kernel and installed modules have the same version if modules
   are included.
4. The method for initially running the new U-Boot with the existing first
   stage must be separately designed and tested: do not assume that a file
   can simply be replaced inside the prebuilt `BOOT.BIN`.

**Acceptance:** custom U-Boot loads the custom FIT on the board, the UART log
and artifacts are saved, and rebuilding reacts to input changes. The interim
dependency on PYNQ's first stage is not yet removed at this point.

## 7. Draft: custom first stage and BOOT.BIN

**Goal:** replace the prebuilt PYNQ `BOOT.BIN`. Candidates include U-Boot SPL
as the first program or another first stage with available source. Selection,
packaging and support for this board are not yet confirmed.

**Blocker found:** the current Yocto U-Boot 2026.01 build compiles SPL but
uses `xilinx_zynq_virt_defconfig`, the `zynq-zc706` DTB and ZC706's
`ps7_init_gpl.c`. This artifact is not suitable as a PYNQ-Z1 first stage;
a PYNQ-specific configuration and PS initialization must be verified.

**Verification findings and build routes:** the separate `pynq-u-boot-lab`
recipe selects `zynq-pynq-z1-lab` as `CONFIG_DEFAULT_DEVICE_TREE`, but
intentionally builds only second-stage U-Boot without SPL and without
`CONFIG_XILINX_PS_INIT_FILE`. Read-only `bootgen -read` inspection shows the
current `BOOT.BIN` (SHA-256
`b1c6a83331f60e1be6da1bc37cad023a1a7f7fe033c632a59dc73829b99325c8` in both
`pynq-original` and `pynq-mainline`) contains `zynq_fsbl.elf` (length
`0x18010`), `u-boot.elf` and `system.dtb`, with no PL bitstream.

Two distinct first-stage build routes exist and must not be conflated:
- **U-Boot SPL route:** compiles `ps7_init_gpl.c` (`GPL-2.0+`) against U-Boot's
  `<asm/arch/ps7_init_gpl.h>` (which encodes opcodes in the low two bits of the
  register address) and builds `spl/boot.bin` natively via
  `mkimage -T zynqimage`, without FSBL or [Bootgen](https://github.com/Xilinx/bootgen).
  SPL then loads `u-boot.img` (a FIT containing U-Boot and its DTB) from the SD
  FAT partition. Bootgen or `zynq-mkbootimage` is needed on this path only if
  bundling a PL bitstream or a multi-partition Bootgen container.
- **Standalone FSBL route:** `fsbl.bb` in `meta-xilinx-core` only stages a
  prebuilt `.elf`. Building FSBL from source requires `fsbl-firmware` in
  `meta-xilinx-standalone` / `meta-xilinx-standalone-sdt` (not enabled in
  `build-mainline`), the bare-metal `xilstandalone`, `xiltimer`, `xilffs` and
  `xilrsa` libraries, `ps7_init.c` and `ps7_init.h` (which use a different
  `EMIT_*` opcode encoding incompatible with U-Boot SPL), and packaging via
  Bootgen.

**PS-init source verification:** PYNQ v2.7.0 provides the official
[PS hardware project in Tcl](https://github.com/Xilinx/PYNQ/blob/v2.7.0/boards/Pynq-Z1/petalinux_bsp/hardware_project/pynqz1.tcl)
(50 MHz `PS_CLK`, DDR3 `MT41J256M16 RE-125`, 16-bit bus, 525 MHz, CL7/BL8),
without generated `ps7_init_gpl.c`. Per
[AMD UG821](https://docs.amd.com/r/en-US/ug821-zynq-7000-swdev/Zynq-PS-Configuration),
the Zynq hardware configuration tool generates those tables; neither `vivado`
nor `xsct` is installed on the host (an uninstalled `Vivado_Lab` ISO in
`~/Downloads` is a lab programming edition accompanied by unlicensed files and
is excluded from project builds). U-Boot's in-tree `zynq-zybo-z7/ps7_init_gpl.c`
was rejected because it configures 32-bit DDR (`0xF8006000 = 0x80`), a
33.33 MHz input clock and UART1; the only 16-bit (`0x84`) files in U-Boot belong
to unrelated `BuR/brcp1_1r*` industrial boards.

Conversely, a public `ps7_init_gpl.c` (`GPL-2.0-or-later`) for the
hardware-related Digilent Arty Z7-20 in
[`metebalci/muir-fpga`](https://github.com/metebalci/muir-fpga/blob/c5a3e07ac9969a74c5844b6b692116ee008286e4/boards/arty-z7-20/linux/buildroot/board/arty-z7-20/uboot/ps7_init_gpl.c)
(explicitly licensed `GPL-2.0-or-later` by its author for U-Boot SPL) was
compared operation-by-operation against the Silicon 3.0 tables inside the
reference PYNQ-Z1 `BOOT.BIN` and showed **exact semantic agreement** across all
PLL (26), DDR3 (83, including `0xF8006000 = 0x84`), MIO/DDRIOB (73),
peripheral-reset (25) and `ps7_post_config` (5) operations; only PL fabric
clocks `FCLK1..3` differ (`FCLK0` = 100 MHz matches). Related PYNQ-Z1 tables
also appear in open Zephyr PR [#121797](https://github.com/zephyrproject-rtos/zephyr/pull/121797)
(`ps7_init.cfg`, `Apache-2.0`, OpenOCD Tcl format), `flokli/pynq`, and
`xupgit/Zynq-Design-using-Vivado` (`GPL-2.0-or-later`, minimal lab peripherals).

**Experimental SPL build (`pynq-u-boot-spl-lab`) and `pynq-z1-spl-image`:** a
separate recipe in `meta-pynq-z1-mainline` builds U-Boot 2026.01 SPL using the
SHA-256-pinned `ps7_init_gpl.c` (`1d977536...`), our `zynq-pynq-z1-lab` DTB,
`CONFIG_BOOTDELAY=2` with standard `distro_bootcmd`, and disabled
`ZYNQ_SPI`/`ZYNQ_QSPI` controller drivers, flash commands, SPI environment and
storage-write commands (generic `DM_SPI`/`DM_SPI_FLASH` uclass frameworks
without controller drivers remain selected by platform Kconfig). Both the
recipe assertion and `u-boot-spl.map` confirm `ps7_init` is linked from
`zynq-pynq-z1-lab/ps7_init_gpl.o` rather than weak empty stubs, and
`u-boot-spl.bin` (92 KiB vs the 192 KiB OCM limit) carries `0xF8006000 = 0x84`.
Artifacts `boot.bin` (94 KiB, SHA-256
`1944cdceaad85fc3ed878ad55abfc258eccf3460f46cfcaf65c368eadccc5150`),
`u-boot-spl.elf` (`CONFIG_SPL_REMAKE_ELF=y`, SHA-256
`d653f038c56c23c8e32266234c8a077c32cbfb8ef5fe3a78553e4e914ded9306`) and
`u-boot.img` (803 KiB, SHA-256
`fee045832be3f08983522b5c9d60d3fc73a4f8d69401f233853cb4fa5cb7ebca`) deploy
separately under `tmp/deploy/images/pynq-z1/pynq-z1-spl-lab/`. A separate
`pynq-z1-spl-image` recipe builds a complete WIC (SHA-256
`de12ee9d0aa1d9baf15e529971779cfd53d75dc652099633cc18f542b1305ec5`) whose four
boot-partition files (`BOOT.BIN`, `u-boot.img`, `boot.scr`, `image.ub`) match
our built artifacts byte-for-byte with no prebuilt PYNQ binaries.

On a temporary copy of this WIC in QEMU `xilinx-zynq-a9`, hands-free autoboot
passed with no manual console commands: SPL (`Silicon version: 0`, the `1.0`
table branch) → `u-boot.img` → `distro_bootcmd` → `/boot.scr` → FIT SHA-256
check → Linux 7.3.7 `login:`. On physical `pynq2`, after cleanly unmounting the
rootfs and switching the OCM/SCU memory map back to BootROM's initial layout,
`u-boot-spl.elf` was loaded into OCM over JTAG (`OpenOCD`, adapter serial
`003017B843EE`): real XC7Z020 silicon executed the `Silicon version: 3` path,
re-initialized PLLs, MIO and 16-bit 525 MHz DDR3 (after prior stock-bootloader
bring-up), accepted `u-boot.img` into DDR3, and handed off to
`U-Boot 2026.01-pynq-z1-spl-lab` (650 MHz ARM, 525 MHz DDR, 512 MiB RAM, SD
High Speed 50 MHz). From there, both TFTP boot of `pynq-z1-fit-lab/image.ub`
with `pynq2`'s MAC (2 SMP cores, `MemTotal: 490264 kB`, 1 Gbps `RTL8211F`, ping
and SSH) and automatic `distro_bootcmd` boot reading the **existing**
`/boot.scr` and FIT from the unmodified SD card (where without `ethaddr` U-Boot
injected a random `mac-address` and obtained DHCP lease `.67`, matching section
5) reached Linux 7.3.7. After `sync; reboot`, the board booted normally from
the unmodified SD card (`U-Boot 2024.01`, expected MAC and SSH).

**Physical cold start from a separate MicroSD (`pynq-z1-spl-image.wic`):** after
backing up the boot partition and partition table of the separate `pynq1` card
(its previous 57.8 GiB rootfs was not backed up),
`pynq-z1-spl-image-pynq-z1.rootfs.wic` was written to `/dev/mmcblk0` and
read-back verified to SHA-256
`de12ee9d0aa1d9baf15e529971779cfd53d75dc652099633cc18f542b1305ec5` (`pynq2`'s
reference card was set aside untouched). Upon cold power-on of `pynq2` in SD
mode, factory BootROM loaded `BOOT.BIN` (`1944cdce...`) into OCM,
`U-Boot SPL 2026.01-pynq-z1-spl-lab` executed cold `Silicon version: 3`
initialization (PLLs, MIO and 16-bit 525 MHz DDR3 from power-off), read
`u-boot.img` (`fee04583...`, 803 KiB) from `MMC1`, and `U-Boot 2026.01` ran
`/boot.scr` (`18288fbe...`, 231 B), verified both SHA-256 hashes in `image.ub`
(`b6e90da9...`), and booted Linux 7.3.7 from `/dev/mmcblk0p2` (`ext4`). Checks
confirmed 2 SMP Cortex-A9 cores, `MemTotal: 490264 kB`, a userspace `2×64 MiB`
`/tmp` copy sanity check with matching SHA-256 (not an exhaustive DDR3 stress
test), `RTL8211F` 1 Gbps Ethernet, ping, SSH verified against the UART host-key
fingerprint, `chronyd` time sync (`Leap status: Normal`, `Last offset` ≈
`+1.4 ms` to `time.cloudflare.com`), and three subsequent SD starts to `login:`
(one software `reboot` and two JTAG `PSS_RST_CTRL` resets). Because neither the U-Boot environment nor the shared DTB
pins a MAC address, U-Boot assigns a new random unicast MAC on each boot (DHCP
leases `.74`, `.76`, `.77`, `.78`). Next, `boot.cmd` was extended with a
whitelisted `env import -t -r ... board_ethaddr pl_enable_axi` from optional
`/boot/uEnv.txt` (`boot.scr` SHA-256 `6033e91c...`, updated `image.ub` with
`CONFIG_FPGA_MGR_ZYNQ_FPGA=y` — `b8946fea...`, updated `pynq-z1-spl-image.wic` —
`348660e7...`): using the shared `image.ub` and a one-line `uEnv.txt`, `pynq2`
consistently obtains its MAC `b2:08:70:48:39:df` and IP `192.168.68.69` without
writing QSPI.

1. Keep provenance boundaries explicit: a public `GPL-2.0-or-later`
   `ps7_init_gpl.c` lets Yocto compile SPL from C source, whereas its register
   values originate from Vivado and do not establish **open-tool DDR3
   regeneration** ([GenZ](https://github.com/regymm/GenZ) does not yet implement
   DDR3 init; the openXC7 example uses `-DNODDR`).
2. Maintain recipe assertions verifying that SPL links the intended
   `ps7_init_gpl.o` ([U-Boot Kconfig](https://raw.githubusercontent.com/u-boot/u-boot/master/board/xilinx/Kconfig)),
   fits within OCM, excludes `ZYNQ_QSPI`, and builds `u-boot-spl.elf` with DTB.
3. Keep optional `/boot/uEnv.txt` and `/boot/fpga.bit` handling in `boot.cmd`
   with `LVL_SHFTR_EN = 0xA` isolation for non-AXI PL designs.
4. Keep `pynq2`'s reference card untouched without writing QSPI or altering
   eFUSE.

**Acceptance:** stage acceptance for the PS boot chain on `pynq2` is met — after
cold start from a separate SD card, the custom SPL (`BOOT.BIN`) initialized the
board and DDR3, transferred control to custom U-Boot (`u-boot.img`), ran
`boot.scr`, and booted Linux 7.3.7 from `image.ub`; repeat boots, the userspace
RAM check, persistent MAC via `uEnv.txt`, networking and Chrony passed, with
logs and sources preserved. Open DDR3 generation without Vivado remains a
separate research task.

## 8. Draft: custom PL design with OpenXC7

**Goal:** obtain a small PL design that can be reproduced and tested on the
board, independently of restoring the full PYNQ overlay.

**Current result, `__fiq_svc` root cause and SD boot integration:**
`fpga/pynq-z1-led` was built with Apio 1.6.0 and OpenXC7 2026.09.24; simulation
passed, and nextpnr estimated 411.52 MHz for the 125 MHz clock constraint. Two
clean builds produced identical bytes except for the bitstream header timestamp;
this is not a separate-machine reproducibility test. Under the stock PYNQ
`BOOT.BIN`, JTAG loading reported `done 1` and LED0 blinking was visually
confirmed at about once per second.

Integrating with custom `pynq-z1-spl-image` localized and experimentally
verified the PS hang mechanism when PL→PS level shifters are open
(`LVL_SHFTR_EN = 0xF`, `0xF8000900`): OpenOCD halts on a `PS7`-less bitstream
caught the kernel PC inside FIQ handling (`pc = 0xc030125c` in
`handle_fiq_as_nmi` and `pc = 0xc0300da0` at `__fiq_svc` in `System.map`) as
soon as `LVL_SHFTR_EN = 0xF` was enabled. Checking the `PS7` primitive definition in `share/yosys/xilinx/cells_xtra.v`
and Zynq-7000 `PS7` instantiations confirmed that `PS7`'s `IRQF2P[19:0]` fabric
port expects `0` when inactive (`.IRQF2P(20'b0)`), whereas omitting `PS7`
leaves undriven `PSS` interface inputs high in 7-series routing and asserts the
interrupt. `boot.cmd` optionally loads `/boot/fpga.bit` over PCAP DMA
(`fpga loadb 0 0x04000000 ${filesize}`, ~270 ms) and then sets
`FPGA_RST_CTRL = 0xF` and `LVL_SHFTR_EN = 0x0 → 0xA` unless `uEnv.txt`
explicitly sets `pl_enable_axi=1`. `CONFIG_FPGA_MGR_ZYNQ_FPGA=y` and
`CONFIG_OF_FPGA_REGION=y` were also enabled in `linux-pynq-mainline_7.3.7`.

Next, a second OpenXC7 project `fpga/pynq-z1-axi-led` was built (`apio test`
passed in 0.26 s; `nextpnr` estimated 123.53 MHz for `axi_clk` against a
100 MHz constraint; two clean builds after `rm -rf _build` with SHA-256
`60d7ef38...` and `76280c11...` produced identical 4,045,520 configuration
payload bytes from the first `0xFFFFFFFF` padding word onward — `SHA-256
3917f83e...`, differing only in 2 header timestamp bytes). It instantiates
`PS7` with all 313 unused `PS7` inputs tied to `0` (including `.IRQF2P(20'b0)`),
clocks from `FCLKCLK[0]` (100 MHz via `BUFG`), and implements an AXI3 slave in
the 4 KiB aperture `0x40000000..0x40000FFF` (`M_AXI_GP0`, returning `DECERR`
outside 4 KiB: `ID_REG = 0x50594E31` `"PYN1"`, `CTRL_REG`, `STATUS_REG`
reporting `SW[1:0]` and `BTN[3:0]`, 32-bit `COUNT_REG` cycle counter, and
`SCRATCH_REG`). All three configurations were verified on `pynq2` (by deploying
`fpga.bit`, `uEnv.txt`, and the unstripped recipe-built `/usr/bin/pynq-axi-check`
binary onto the running test SD card imaged from `348660e7...`; the rebuilt
`pynq-z1-spl-image.wic` packaging the stripped binary from the same build in its
rootfs has SHA-256
`8f3970643989724deea8e10255519757334a0c7e385f6f1c7dcd32abc435714b`):
- Without `/boot/fpga.bit`: normal PS boot with no PL dependency and direct
  `openFPGALoader --write-sram` loading with no loss of `ping` or SSH.
- With PL-only `/boot/fpga.bit` (`pynq-z1-led`) and `pl_enable_axi` unset: PCAP
  boot-time load with `LVL_SHFTR_EN = 0xA` isolation and
  `fpga0/state = operating`.
- With `PS7`+AXI `/boot/fpga.bit` (`pynq-z1-axi-led`) and `pl_enable_axi=1` in
  `uEnv.txt`: clean Linux 7.3.7 boot at `192.168.68.69` with `LVL_SHFTR_EN = 0xF`
  and `FPGA_RST_CTRL = 0x0`; on silicon, `pynq-axi-check` verified `0x50594E31`
  (`"PYN1"`), a measured `FCLK0` rate of 99.98 MHz (`+20,027,630` cycles in
  0.2003 s), 32-bit plus byte/halfword `WSTRB` writes to `SCRATCH_REG`
  (`0xDEADBEEF → 0x12345678 → 0x1234AA78 → 0xCAFEAA78`), a 2-word `ldmia` read
  (`[0]=0x50594E31`, `[1]=0x000000FA`; multi-beat `INCR`/`WRAP` bursts are
  verified in simulation), and `STATUS_REG` register readback (`LED[3:0]`
  `0xA`/`0x5` plus sampled `SW = 0x3`, `BTN = 0x0` without physical toggling;
  `/dev/mem` was used only during initial bench bring-up).

Next, `/dev/mem` access was replaced by full Yocto kernel/DT integration while
keeping the base PS-only DTB free of any PL dependency:
- `pynq-z1-linux-dtb` compiles two DT overlays targeting `&fpga_full`:
  `zynq-pynq-z1-axi-led.dtso` (`firmware-name = "pynq-z1-axi-led.bin"`, `.dtbo`
  SHA-256 `fb817dff...`) for runtime Linux loading and
  `zynq-pynq-z1-axi-led-ext.dtso` (`external-fpga-config`, `.dtbo` SHA-256
  `fd36a3ff...`) for FIT configuration `image.ub#conf-axi` (`65372e39...`,
  keeping PS-only `conf-1` as default); `pynq-z1-fit-lab` validates both `.dtbo`
  files against `system.dtb` with `fdtoverlay` at build time. `boot.cmd`
  (`boot.scr` `c09631ca...`) selects `bootm 0x10000000#conf-axi` and leaves
  `LVL_SHFTR_EN` open only when both `fpga loadb` succeeds (`pl_bit_loaded=1`)
  and `pl_enable_axi=1` is set.
- `pynq-z1-axi-led-fpga` fetches three SHA-256-pinned Linux x86-64 archives into
  `DL_DIR` (`tools-openxc7` `2026-09-24` `45849f8d...`, `chipdb xc7z020clg400`
  `cbe3cf3a...` unpacking to `36fdf665...`, and `tools-oss-cad-suite`
  `2026-09-15` `538eb063...`), runs the `iverilog`/`vvp` testbench, synthesizes
  the RTL (`yosys` → `nextpnr-xilinx` → `fasm2frames` → `xc7frames2bit`) inside
  `do_compile`, verifies the `'e'` payload (`4,045,564` B, SHA-256
  `8c21c80d...`), and installs deterministic `/lib/firmware/pynq-z1-axi-led.bin`
  (`SHA-256 175afab6...`) with no external Apio directory required.
- `pynq-axi-led` builds two Linux 7.3.7 out-of-tree modules: platform driver
  `pynq-axi-led.ko` (`openxc7,pynq-z1-axi-led-1.0`, claiming
  `0x40000000..0x40000fff` in `/proc/iomem`, enabling `<&clkc 15>` `FCLK0` at
  100 MHz, verifying `"PYN1"`, registering 4 standard `leds` class devices
  `pynq-z1:green:ld0..3`, and exposing sysfs attributes) and runtime loader
  `pynq-fpga-ovl.ko` (`of_overlay_fdt_apply` / `of_overlay_remove`).
  `pynq-fpga.cfg` also enables `CONFIG_STRICT_DEVMEM=y` and
  `CONFIG_IO_STRICT_DEVMEM=y` (current bench `pynq-z1-spl-image.wic` SHA-256
  `ef23d2ca31827ddd1c364eb8df1173bccaaabc5232eb4327efa1e93411164a30`).
- On `pynq2` (after staging `boot.scr`, `image.ub`, and the stripped packaged
  artifacts from this build onto the test SD card without re-flashing the full
  WIC), `pynq-axi-sysfs-check` verified both zero-`/dev/mem` paths:
  1) **PS-only boot (`conf-1`, no `/boot/fpga.bit`) + dynamic Linux runtime
     load**: `modprobe pynq-fpga-ovl` programmed `pynq-z1-axi-led.bin` over
     `zynq-fpga` PCAP DMA (~266 ms; upstream `drivers/of/overlay.c` emits its
     known warning for adding `/fpga-region/firmware-name` to the base node),
     transitioned `fpga0/state` to `operating`, auto-loaded `pynq-axi-led.ko`
     via `eudev` (`FCLK0 = 100000000 Hz`, measured `99.93 MHz`), verified
     `pynq-z1:green:ld0..3` (including `0x1 → 0x0` transitions under the kernel
     `heartbeat` trigger), `scratch`, `sw=0x3`, `btns=0x0`, confirmed kernel
     rejection of `/dev/mem`-based `pynq-axi-check` (`mmap: Operation not
     permitted` under `IO_STRICT_DEVMEM=y` while the driver holds the region),
     and unloaded the overlay and driver (`rmmod pynq-fpga-ovl && rmmod
     pynq-axi-led`), releasing `40000000-40000fff` from `/proc/iomem`.
  2) **Boot-time U-Boot PCAP + FIT `conf-axi` (`/boot/fpga.bit` +
     `pl_enable_axi=1`, valid only for bitstreams instantiating `PS7`)**: U-Boot
     verified SHA-256 of `kernel-0`, `fdt-0`, and `fdt-axi-0`, applied the
     overlay before kernel entry, `eudev` auto-probed `pynq-axi-led.ko` during
     boot (`99.96 MHz` in `pynq-axi-sysfs-check`), and `modprobe pynq-fpga-ovl`
     was rejected with `already present` in `dmesg`.

1. Pin versions of Yosys, openXC7/nextpnr, fpga-as, chip database and
   programming tool. Check support for the installed chip and board
   documentation; a CI build is not a physical-board test.
2. As a research starting point, inspect the
   [public PYNQ-Z1 PS7/AXI example](https://github.com/openXC7/demo-projects/tree/main/ps7-blinky-digilent-pynqz1)
   and its requirements. Do not claim it works in our configuration before
   testing.
3. Define HDL, pin/timing constraints and the test method. Before programming,
   check pin assignments, I/O voltages and conflicts with other devices.
   Preserve sources, tool versions and reports.
4. Separately integrate the tested bitstream into the selected boot flow or
   PL-loading mechanism, then describe its AXI devices in DT and test with
   Linux. The base PS-only image must not have a hidden dependency on the
   new PL design.

**Acceptance:** the design is reproducible from pinned sources and works on
the board under a defined test. PYNQ Base Overlay, HDMI, audio and Python APIs
are not part of this result without separate implementations and tests.

## 9. Draft: reproducibility, security and release

**Current implementation status:**
- On physical `pynq2` silicon running 16-bit 525 MHz DDR3 cold-initialized by
  custom `U-Boot SPL 2026.01`, a single-loop `memtester 128M 1` run (`memtester
  4.6.0`, copied onto the running bench SD card and packaged in
  `pynq-z1-release-image`, `mlock()`ed over 134,217,728 bytes — a quarter of
  physical RAM — for 14 min 08 s; not a multi-loop full-RAM thermal
  qualification) passed all 16 pattern tests (`Stuck Address`, `Random Value`,
  `Compare XOR/SUB/MUL/DIV/OR/AND`, `Sequential Increment`, `Solid Bits`,
  `Block Sequential`, `Checkerboard`, `Bit Spread`, `Bit Flip`, `Walking Ones`,
  `Walking Zeroes`) with `ok`.
- Alongside the bench `pynq-z1-spl-image.wic` (`ef23d2ca...`), two hardened
  profiles were built: single-slot `pynq-z1-release-image` (`WIC SHA-256
  9a2c3000...`, SPDX `b123a71e...`) and dual-slot A/B
  `pynq-z1-ab-release-image` (`WIC SHA-256 69f87cd8...`, 406.4 MiB, 57 packages,
  `manifest` `cd4e43cd...`, `license.manifest` `5a8ef3dc...`, SPDX archive
  `2daa96f5...`):
  - at the bootloader stage, `pynq-fit-keys-native`, `pynq-u-boot-spl-release`
    (`boot.bin` `f0184bce...`, `u-boot.img` `41c9ac3d...`), and
    `pynq-z1-fit-signed` (`image.ub` `1e9153f9...` with three RSA-2048 signed
    configurations: `conf-1` on `/dev/mmcblk0p2`, `conf-b` on `/dev/mmcblk0p3`
    with `rootdelay=2 panic=5`, and `conf-axi`) disable console interruption
    (`CONFIG_BOOTDELAY=-2`, `CONFIG_AUTOBOOT_KEYED=y` without `CTRLC`), disable
    `DISTRO_DEFAULTS`, `LEGACY_IMAGE_FORMAT`, and `CMD_BOOTZ`, omit external
    `boot.scr`, and enforce RSA-2048 `required = "conf"` (auto-generated key in
    `tmp/` + `sstate-cache` or external `PYNQ_FIT_KEY_DIR`; no anti-rollback
    counter and no Zynq Secure Boot eFUSEs);
  - for atomic field updates, the layer adds `wic/pynq-z1-ab-sd.wks` (`boot`
    FAT32, `rootfs_a` `mmcblk0p2`, `rootfs_b` `mmcblk0p3`, formatted unmounted
    32 MiB `data` `mmcblk0p4`), C utility `/usr/sbin/pynq-ab-update` (`status`,
    `install`, `commit`, `rollback` — enforcing pending-trial state guards,
    sanity-checking ext4 `0xEF53` and FDT `0xD00DFEED` headers, flushing cache
    with `BLKFLSBUF` + `POSIX_FADV_DONTNEED` prior to read-back verification,
    bind-mounting `/boot` if already mounted, and atomically renaming
    `uEnv.txt`), and a one-shot trial marker in the upper nibble of
    `SLCR.REBOOT_STATUS` (`0xf8000258 & 0xf0000000 = 0xa0000000`), because
    Linux's `zynq_slcr_system_restart` clears `0x0f000000` while preserving
    `0xf0000000` across warm and panic resets;
  - **on physical `pynq2` silicon** (`Silicon version: 3`), a continuous
    two-cycle hardware run verified: 93 real-UART `Ctrl-C` spam bursts inside
    SPL/U-Boot were ignored, trial boot `conf-b` passed
    `sha256,rsa2048:pynq-fit+ OK`, triggered the expected `Kernel panic` on
    missing `mmcblk0p3` after `rootdelay=2` and `Rebooting in 5 seconds..`,
    preserved `0xa0000000` across `PSS_RST_CTRL`, printed `Previous trial b
    rebooted before commit - falling back to a`, booted `conf-1`
    (`/dev/mmcblk0p2`), cleared `try_slot=b` via `pynq-ab-update rollback`, and
    passed `modprobe pynq-fpga-ovl` + `pynq-axi-sysfs-check` (`99.93 MHz`);
  - at the OS stage, it strips `debug-tweaks`, locks `root:*:` and `pynq:*:`
    (`chmod 0700 /home/pynq`), sets `DROPBEAR_EXTRA_ARGS="-w -s -g"`, installs
    scoped `/etc/sudoers.d/pynq-operator` (restricting interactive `sudo` calls
    to `pynq-ab-update`, `modprobe`/`rmmod pynq-fpga-ovl`, and `reboot`; because
    rootfs is not covered by `dm-verity`, an operator authorized to install a
    rootfs image is trusted with rootfs content), excludes `pynq-axi-check`, and
    enables `pynq-hardening` (`sysctl`). The full `install a → b`, `commit`, and
    fallback flow was verified in QEMU.
- Remaining open items: full no-sstate clean build and bit-for-bit comparison on
  a second independent machine/VM, physical SD card flashing of
  `pynq-z1-ab-release-image.wic` with an operator SSH key, and open DDR3
  parameter generation without Vivado heritage.

1. Remove mandatory copying of prebuilt PYNQ `BOOT.BIN`, `boot.scr` and DTB.
   Each artifact needs a source, license, pinned revision, configuration and
   recipe dependencies.
2. On a second clean machine or VM obtain inputs from public sources and build
   without a private backup. Separately check whether the result is
   **bit-for-bit** identical: that is stronger than a successful repeat build.
   Investigate timestamps, paths, file ordering and tools for differences.
3. Record SHA-256, package manifest, licenses, tool versions, configurations
   and test results. Hashes check integrity but do not replace provenance or
   signature verification.
4. Remove `debug-tweaks`, configure authentication, updates and network
   policy; test them before connecting to an untrusted network. Secure boot
   is separate work involving key management and risk; do not enable eFUSE
   as an incidental step in this plan.

**Acceptance:** documented public inputs, successful clean build, validated
image and board logs, known limitations and an update plan. A claim of an open
PL build additionally requires section 8 acceptance; a claim of bit-for-bit
reproducibility requires successful comparison of independent builds.

## 10. Related guides

- [Yocto base system](PYNQ-Z1-Yocto-Base-System-Guildeline-EN.md).
- [Experimental Linux 7.3.7 image](PYNQ-Z1-Yocto-Linux-Mainline-Guideline-EN.md).
- [OpenXC7: tools and examples](https://github.com/openXC7/getting-started).
- [PYNQ Base Overlay: contents and build](https://github.com/Xilinx/PYNQ/blob/master/docs/source/pynq_overlays/pynqz1/pynqz1_base_overlay.rst).
