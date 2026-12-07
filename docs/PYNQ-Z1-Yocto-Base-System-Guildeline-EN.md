# PYNQ-Z1: Yocto Base System

A step-by-step guide for system engineers

**Status as of December 5, 2026:** the image has been built and checked on the
host. Booting and operation on the board have not yet been verified.

## 1. Purpose and scope

The first milestone is a minimal Yocto root filesystem for the Digilent
PYNQ-Z1 and an SD image that reuses the existing PYNQ boot chain. The board
has a Zynq-7020 with two Cortex-A9 cores.

The intended boot sequence is:

1. Zynq loads the existing `BOOT.BIN`.
2. U-Boot finds `boot.scr` on the first partition.
3. The script loads `image.ub`, a FIT containing Linux 6.6.10 and a device tree.
4. The kernel mounts the Yocto rootfs from `/dev/mmcblk0p2`.

```mermaid
sequenceDiagram
    autonumber
    participant SD as MicroSD Card (2 MBR Partitions)
    participant ROM as BootROM and Stock BOOT.BIN
    participant UB as U-Boot and Stock boot.scr
    participant KRN as Stock FIT image.ub (Linux 6.6.10)
    participant RFS as Yocto ext4 Rootfs (/dev/mmcblk0p2)

    ROM->>SD: Read prebuilt BOOT.BIN from FAT32 partition
    ROM->>UB: Initialize DRAM and start U-Boot
    UB->>SD: Read boot.scr and FIT container image.ub
    UB->>KRN: Boot Linux 6.6.10 kernel and board DTB
    KRN->>RFS: Mount Yocto-built ext4 root filesystem
    Note over RFS: BusyBox, glibc, SysV init,<br/>DHCP client, and Dropbear SSH
```

Steps 1–4 are the intended path and still need board verification. The rootfs
contains BusyBox, glibc, SysV init, a DHCP client, and Dropbear for SSH.
The rootfs also contains a Yocto-built Linux 6.18 kernel, but this boot chain
does not use it.

**This is not a full PYNQ image.** The PYNQ Python libraries, base PL overlay,
and OpenXC7 tools have not been integrated into the image. XSA and Vivado are
not needed for this build because existing boot files are reused; this does
not mean their original build flow used only open tools.

**Security:** the current local image was built with `debug-tweaks`, an empty
`root` password, and an SSH server. Use it only on an isolated test bench.
Before connecting to an untrusted network, remove `debug-tweaks`, configure
authentication, and verify it on a new image. Check backups for credentials
before sharing them.

## 2. Workspace layout

The examples assume the following paths:

```text
~/yocto/
├── meta-pynq-z1/                 custom layer
├── sources/
│   ├── poky/
│   ├── meta-arm/
│   └── meta-xilinx/
├── pynq-public/                 downloaded image and extracted boot files
└── build/                       configuration and outputs
```

### 2.1. Boot file source

Section 5 extracts these three files from the publicly available
[PYNQ-Z1 v3.1.1 image](https://www.pynq.io/boards.html). They were checked
byte-for-byte against the files used in the existing build:

| File | Role in this work |
|---|---|
| `BOOT.BIN` | Prebuilt Zynq boot image containing the boot chain. |
| `boot.scr` | U-Boot script that loads `image.ub`. |
| `image.ub` | FIT with Linux 6.6.10 and a device tree for the board. |

These are publicly downloadable **prebuilt binaries**, not evidence of an
open, reproducible OpenXC7 hardware or boot-firmware build. Their combination
with this rootfs remains untested on the board. Only these three files are
copied; the rest of the original PYNQ system is not included.

The layer contains the machine and distro configuration, image recipe, WIC
layout, and two local `util-linux-native` and `bootgen-native` fixes for
compatibility with the host tools.

## 3. Prepare the host

For a new build machine, a dedicated Ubuntu 22.04 or 24.04 VM is recommended:
both are in this Scarthgap revision's list of tested hosts. Ubuntu 26.04.1 was
used for the current build, but is not a tested host for this revision;
additional compatibility errors are possible.

You need internet access, sufficient disk space for sources, caches and the
build, and usable user namespaces. A practical starting allocation is at
least 100 GiB of free space; monitor memory during the build. Run build
commands as a normal user, **not with `sudo`**.

On Ubuntu, install the packages listed in this Yocto version's documentation:

```bash
sudo apt update
sudo apt install build-essential chrpath cpio debianutils diffstat file gawk \
  fdisk gcc git iputils-ping libacl1 liblz4-tool locales mtools python3 python3-git \
  python3-jinja2 python3-pexpect python3-pip python3-subunit socat texinfo \
  unzip wget xz-utils zstd
sudo locale-gen en_US.UTF-8
locale -a | grep -i 'en_US.*utf'
df -h "$HOME"
free -h
```

### 3.1. User namespaces

In a VM or on a host where policy permits them, check:

```bash
unshare --user --map-root-user true
```

Successful completion without output is a preliminary check. If it fails with
`uid_map: Operation not permitted`, inspect AppArmor and, where applicable,
container restrictions. On the current Ubuntu 26.04 host, the AppArmor log
confirmed an `unprivileged_userns` denial.

Do not disable `kernel.apparmor_restrict_unprivileged_userns` globally on a
shared host without an administrator's decision. On the current host, an
administrator instead installed a separate copy of Python 3.12 and an
AppArmor profile permitting `userns`. The profile uses `flags=(unconfined)`:
it **does not confine Python**, and arbitrary code run through that copy can
create user namespaces. Members of the designated group can execute the file.
This is a security trade-off, not a BitBake-only permission.

The profile below was applied on Ubuntu 26.04. It is not needed for Ubuntu
22.04; do not assume compatibility on other releases without checking. On a
**new** host, configure it only with administrator approval. First confirm that
`/usr/bin/python3.12` exists and that `/usr/local/libexec/yocto` and
`/etc/apparmor.d/yocto-bitbake-python` do not already exist; do not overwrite
existing files:

```bash
test -x /usr/bin/python3.12 &&
test ! -e /usr/local/libexec/yocto &&
test ! -L /usr/local/libexec/yocto &&
test ! -e /usr/local/libexec/yocto/python3 &&
test ! -L /usr/local/libexec/yocto/python3 &&
test ! -e /etc/apparmor.d/yocto-bitbake-python &&
test ! -L /etc/apparmor.d/yocto-bitbake-python &&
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

Python 3.12 may not be installed by default on Ubuntu 26.04. If
`/usr/bin/python3.12` is unavailable or the profile fails to load, arrange
installation and maintenance of the appropriate Python version with the
administrator, or use a VM; do not bypass the restriction with an unreviewed
change to system policy.

On the already configured host, before each build:

```bash
export PATH="/usr/local/libexec/yocto:$PATH"
command -v python3
python3 -c 'print(open("/proc/self/attr/current").read().strip())'
```

The expected results are `/usr/local/libexec/yocto/python3` and the profile
`yocto-bitbake-python (unconfined)`. A plain `unshare` may still be blocked:
the permission is attached to the separate Python executable. After a system
Python 3.12 update, an administrator must update its copy while preserving
the owner, group, and access mode.

After obtaining the sources in section 4, check BitBake's own mechanism from
the `~/yocto` root:

```bash
PYTHONPATH="$PWD/sources/poky/bitbake/lib" python3 -c '
import os, bb.utils
before = os.readlink("/proc/self/ns/net")
bb.utils.disable_network()
assert os.readlink("/proc/self/ns/net") != before, "network namespace not created"
print("BitBake network namespace created")
'
```

This checks the selected `python3`; set `PATH` as above first, or use an
appropriately configured VM.

## 4. Sources and configuration

The build uses Yocto Project **Scarthgap** and BitBake 2.8.1. The current
build used these revisions:

| Source | Commit |
|---|---|
| Poky | `0096c7084e2bcfb9f136e827a7fe94920744ac6a` |
| meta-arm | `0a4b911d9fd63ab29c4532a907fae3282dbdcfe4` |
| meta-xilinx | `79fd6ec8b1d373c9b8aa988d51558c250fc81ad3` |

First create `meta-pynq-z1` from the complete commands in Appendix A.
Then obtain the public sources in a **new, empty** workspace. Do not run
these commands over existing directories or unsaved changes:

```bash
cd "$HOME/yocto"
mkdir sources
git clone --branch scarthgap https://git.yoctoproject.org/poky sources/poky
git clone --branch scarthgap https://git.yoctoproject.org/meta-arm sources/meta-arm
git clone --branch scarthgap https://github.com/Xilinx/meta-xilinx.git sources/meta-xilinx
git -C sources/poky checkout --detach 0096c7084e2bcfb9f136e827a7fe94920744ac6a
git -C sources/meta-arm checkout --detach 0a4b911d9fd63ab29c4532a907fae3282dbdcfe4
git -C sources/meta-xilinx checkout --detach 79fd6ec8b1d373c9b8aa988d51558c250fc81ad3
```

The pinned commits reproduce the external layers' state but do not by
themselves guarantee bit-identical output. For an existing tree, check
revisions with `git -C sources/<layer> rev-parse HEAD` without overwriting
local changes. Preserve the custom `meta-pynq-z1` layer version, build
configuration, and boot-file provenance separately as well.

Initialize the build directory:

```bash
cd "$HOME/yocto"
TEMPLATECONF="$PWD/meta-pynq-z1/conf/templates/default" \
  source sources/poky/oe-init-build-env build
bitbake-layers show-layers
```

The `source` command changes the current shell directory to `build/`. For a
new `build/conf/`, the template sets `MACHINE = "pynq-z1"` and
`DISTRO = "pynq-z1"`. If `build/conf/` already exists, check these settings
manually: initialization does not replace existing configuration. The layer
list should include `pynqz1`.

If needed, limit parallelism in `build/conf/local.conf`, for example:

```bitbake
BB_NUMBER_THREADS = "4"
PARALLEL_MAKE = "-j 4"
```

The first setting limits concurrent BitBake tasks; the second controls
parallelism within an individual `make`. Together they are not a four-process
global limit. Choose values based on available RAM and host load.

## 5. Build the rootfs and SD image

This example is for an **isolated test bench**. To log in as described in
section 8, add this to `build/conf/local.conf` before the first build:

```bitbake
EXTRA_IMAGE_FEATURES += "debug-tweaks"
```

This permits insecure passwordless access; do not connect this image to an
untrusted network. For other environments, configure and verify authentication
before building instead; that is a separate task.

From the current `build/` shell, you can first build the rootfs. If using the
Ubuntu 26.04 profile from section 3.1, first set its `PATH` in this shell:

```bash
bitbake pynq-z1-image
```

The default outputs are `ext4` and `tar.gz` under
`build/tmp/deploy/images/pynq-z1/`, relative to `~/yocto`. Download the
official archive and extract its first FAT partition without mounting or root
privileges. The archive is about 1.8 GiB and the uncompressed image about
7.8 GiB; allow at least 10 GiB of additional free space. These commands create
a new directory and refuse to overwrite an existing one. If a command fails,
stop, investigate, and use a new empty directory or remove only the incomplete
directory after checking its contents.

```bash
cd "$HOME/yocto"
(
  set -eu
  mkdir pynq-public
  cd pynq-public
  wget -O pynq_z1_v3.1.1.zip https://download.amd.com/opendownload/pynq/pynq_z1_v3.1.1.zip
  unzip -t pynq_z1_v3.1.1.zip
  unzip -n pynq_z1_v3.1.1.zip
  IMG="$PWD/pynq_z1_v3.1.1.img"
  test -f "$IMG"
  OFFSET=$(sfdisk --json "$IMG" | python3 -c '
import json, sys
t = json.load(sys.stdin)["partitiontable"]
p = t["partitions"][0]
if t["label"] != "dos" or p["type"].lower() not in ("b", "c"):
    raise SystemExit("Expected an MBR FAT32 first partition")
print(p["start"] * t["sectorsize"])
')
  mkdir boot
  for f in BOOT.BIN boot.scr image.ub; do
    mcopy -i "$IMG@@$OFFSET" "::/$f" "boot/$f"
  done
  cd boot
  sha256sum -c <<'EOF'
b1c6a83331f60e1be6da1bc37cad023a1a7f7fe033c632a59dc73829b99325c8  BOOT.BIN
3b9b939dfab95e26e69855ab23fc84e6e2ab9431ab71998aece3db7f2a8c37cd  boot.scr
b4e9acf9b05066a8a215b05100fe87cd5c24433d64a6c97f4e4a4da0895263ea  image.ub
EOF
)
```

Stop if any step or checksum fails. The checksums identify the specific files
used here; they do not establish the authenticity of the download. For another
release, independently validate the kernel, device tree and boot script.
After a successful extraction, copy **only** the three boot files:

```bash
cd "$HOME/yocto"
BOOT_SRC="$HOME/yocto/pynq-public/boot"
test -r "$BOOT_SRC/BOOT.BIN" && test -r "$BOOT_SRC/boot.scr" &&
test -r "$BOOT_SRC/image.ub" &&
install -Dm0644 "$BOOT_SRC/BOOT.BIN" \
  build/tmp/deploy/images/pynq-z1/pynq-original/BOOT.BIN &&
install -Dm0644 "$BOOT_SRC/boot.scr" \
  build/tmp/deploy/images/pynq-z1/pynq-original/boot.scr &&
install -Dm0644 "$BOOT_SRC/image.ub" \
  build/tmp/deploy/images/pynq-z1/pynq-original/image.ub &&
sha256sum build/tmp/deploy/images/pynq-z1/pynq-original/{BOOT.BIN,boot.scr,image.ub}
```

If the files already exist, `install` overwrites them: confirm they are the
intended versions before restaging. The staged files should have these SHA-256
checksums:

```text
b1c6a83331f60e1be6da1bc37cad023a1a7f7fe033c632a59dc73829b99325c8  BOOT.BIN
3b9b939dfab95e26e69855ab23fc84e6e2ab9431ab71998aece3db7f2a8c37cd  boot.scr
b4e9acf9b05066a8a215b05100fe87cd5c24433d64a6c97f4e4a4da0895263ea  image.ub
```

Other known-good boot files may have different checksums; verify the
compatibility of their kernel, device tree and rootfs before using them.

Add this to `build/conf/local.conf` if it is not already present:

```bitbake
IMAGE_FSTYPES:append:pn-pynq-z1-image = " wic"
```

Return to the build environment and create the image:

```bash
cd "$HOME/yocto"
source sources/poky/oe-init-build-env build
bitbake pynq-z1-image
ls -lhL tmp/deploy/images/pynq-z1/pynq-z1-image-pynq-z1.rootfs.{wic,ext4,tar.gz}
sha256sum tmp/deploy/images/pynq-z1/pynq-z1-image-pynq-z1.rootfs.wic
```

If using the Ubuntu 26.04 profile from section 3.1, set its `PATH` in this
shell before running BitBake. If the deploy directory is cleared or the
original boot files change, copy them again. BitBake tracks the contents of
the **staged**, not the original, files.

## 6. What the WIC contains

The current `pynq-z1-image-pynq-z1.rootfs.wic` has a logical size of about
271 MiB and an MBR with two partitions:

| Partition | Contents | Approximate size |
|---|---|---:|
| 1, FAT32, active | `BOOT.BIN`, `boot.scr`, `image.ub` | 166 MiB |
| 2, ext4 | Yocto root filesystem | 104 MiB |

The boot files occupy about 8 MiB; ext4 uses about 22 MiB including metadata.
The rest is spare space. WIC applies its default 1.3 overhead factor to
partition sizes. The host file may be sparse and occupy less physical disk
space, but the SD partitions have their full size.

```mermaid
pie showData
    title Stage-1 WIC Storage Allocation (~270 MiB on SD)
    "FAT32 boot files (MiB)" : 8
    "FAT32 spare capacity (MiB)" : 158
    "ext4 rootfs and metadata (MiB)" : 22
    "ext4 spare capacity (MiB)" : 82
```

For this build, the partition table, FAT32 format, byte identity of the three
boot files, and ext4 integrity were checked. This does not replace a boot test.
The SHA-256 of the specific December 5, 2026 image is:

```text
99285ca214b6daafe1aa65e3ddb7fd41ed2bfeb193d6f89b7dc05be5bbdbd844
```

The checksum may change after a new build.

## 7. Write the SD card

**Warning: the following operation destroys data on the selected device.**
Back up the card and use a separate card with sufficient capacity. Do not
select the system disk or an individual partition instead of the whole card.

1. Insert the card and identify its device by size, model and removability:

   ```bash
   lsblk -o NAME,PATH,SIZE,MODEL,TRAN,RM,TYPE,MOUNTPOINTS
   ```

2. Unmount **each mounted partition belonging to that card** using the file
   manager or `sudo umount /dev/<partition>`. Check `lsblk` again.
3. Substitute the verified **whole-device** path, for example `/dev/sdX` or
   `/dev/mmcblkN`. Do not run these examples without replacing the placeholder:

   ```bash
   SD=/dev/REPLACE_WITH_VERIFIED_DEVICE
   IMG="$HOME/yocto/build/tmp/deploy/images/pynq-z1/pynq-z1-image-pynq-z1.rootfs.wic"
   lsblk -o NAME,PATH,SIZE,MODEL,TRAN,RM,TYPE,MOUNTPOINTS "$SD"
   test -b "$SD" && test -r "$IMG"
   ```

4. If the `test` check did not succeed, do not continue. Check the device once
   more and confirm its partitions are not mounted. The write command below
   also checks the device type and mount points:

   ```bash
   if ! test -b "$SD" || ! test -r "$IMG"; then
     echo "Device or image is not accessible" >&2
   elif ! disk_type=$(lsblk -dnro TYPE "$SD"); then
     echo "Cannot determine device type" >&2
   elif [ "$disk_type" != "disk" ]; then
     echo "A whole disk, not a partition, is required" >&2
   elif ! mounts=$(lsblk -nrpo MOUNTPOINTS "$SD"); then
     echo "Cannot check mount points" >&2
   elif [ -n "$(printf '%s' "$mounts" | tr -d '[:space:]')" ]; then
     echo "The device or one of its partitions is mounted" >&2
   else
     sudo dd if="$IMG" of="$SD" bs=4M conv=fsync status=progress &&
       sync &&
       sudo blockdev --flushbufs "$SD" &&
       sudo cmp -n "$(stat -Lc %s "$IMG")" "$IMG" "$SD"
   fi
   ```

5. `cmp` prints nothing if the read-back bytes match; if it reports an error,
   do not use the card until the cause is understood. This readback does not
   replace testing on the board. Safely remove the card. The image does not
   automatically use all available card space; extending the partition and
   ext4 filesystem is a separate task.

These commands do not automatically verify the device's identity. The engineer
is responsible for choosing the correct device.

## 8. First boot and acceptance

1. Power off the board, insert the SD card, and select SD boot mode according
   to the board documentation.
2. Connect the USB-UART serial console. On the host, identify the device with
   `ls -l /dev/serial/by-id/` or `dmesg`, then open a terminal at
   **115200 baud, 8N1, no flow control**. For example, if `picocom` is
   installed, run
   `picocom -b 115200 --flow n --databits 8 --parity n --stopbits 1 /dev/ttyUSB0`,
   replacing the path with the actual device.
3. Power on and save the complete log from U-Boot through the login prompt.
   The current FIT specifies `stdout-path` as `serial0:115200n8`, and the
   rootfs configures `ttyPS0`.
4. On an isolated bench, for an image with `debug-tweaks`, log in as `root`
   with an empty password. An image without that option requires
   authentication to be configured beforehand.
5. Check on the board:

   ```sh
   uname -r
   cat /proc/cmdline
   mount | grep ' on / '
   cat /proc/partitions
   ip addr
   ps | grep '[d]ropbear'
   ```

Expect the kernel from the FIT, `root=/dev/mmcblk0p2`, a mounted ext4 rootfs,
and a serial login prompt. `eth0` is configured for DHCP, but interface and
address availability still depend on the kernel, device tree and network.
Test SSH only on an isolated network; do not retain an empty password for
operational use.

If boot fails, retain the log and identify the last successful stage:
BootROM/FSBL, U-Boot, loading `boot.scr`/FIT, kernel, or rootfs mount. Do not
replace the kernel or device tree at random: they must match each other and
the board.

## 9. Next engineering work

1. Confirm boot on the board and record the serial log, versions and artifact
   checksums.
2. Define and test a maintained kernel configuration and device tree together
   with the Yocto rootfs. Align kernel and module versions if modules are added.
3. Integrate and test an open OpenXC7 PL flow and its resulting boot chain
   separately. The existing demonstration design is not the full PYNQ base
   overlay.
4. After the base is stable, consider the Python runtime, PYNQ and overlay
   metadata; establish secure authentication and an update policy.

References: [Yocto Scarthgap documentation](https://docs.yoctoproject.org/scarthgap/),
[Ubuntu user namespace restrictions](https://discourse.ubuntu.com/t/understanding-apparmor-user-namespace-restriction/58007),
[OpenXC7 PYNQ-Z1 demo](https://github.com/openXC7/demo-projects/tree/main/ps7-blinky-digilent-pynqz1).

## Appendix A. Create the layer

This appendix contains every custom-layer file required for the build; no separate layer repository is needed. Run this block before section 4. It creates a new directory and stops if the layer already exists. Do not run it over an existing layer.

```bash
(
  set -eu
  mkdir -p "$HOME/yocto"
  LAYER="$HOME/yocto/meta-pynq-z1"
  mkdir "$LAYER"
  mkdir -p "$LAYER/conf"
  mkdir -p "$LAYER/conf/distro"
  mkdir -p "$LAYER/conf/machine"
  mkdir -p "$LAYER/conf/templates/default"
  mkdir -p "$LAYER/recipes-core/images"
  mkdir -p "$LAYER/recipes-core/util-linux"
  mkdir -p "$LAYER/recipes-core/util-linux/files"
  mkdir -p "$LAYER/recipes-devtools/bootgen"
  mkdir -p "$LAYER/recipes-devtools/bootgen/files"
  mkdir -p "$LAYER/wic"
  cat > "$LAYER/conf/distro/pynq-z1.conf" <<'PYNQ_LAYER_EOF'
require conf/distro/poky.conf

DISTRO = "pynq-z1"
DISTRO_NAME = "PYNQ-Z1 Yocto"
DISTRO_VERSION = "0.1"
DISTRO_CODENAME = "scarthgap"
PYNQ_LAYER_EOF
  cat > "$LAYER/conf/layer.conf" <<'PYNQ_LAYER_EOF'
BBPATH .= ":${LAYERDIR}"

BBFILES += "${LAYERDIR}/recipes-*/*/*.bb"
BBFILES += "${LAYERDIR}/recipes-*/*/*.bbappend"

BBFILE_COLLECTIONS += "pynqz1"
BBFILE_PATTERN_pynqz1 = "^${LAYERDIR}/"
BBFILE_PRIORITY_pynqz1 = "8"

LAYERDEPENDS_pynqz1 = "core xilinx"
LAYERSERIES_COMPAT_pynqz1 = "scarthgap"
PYNQ_LAYER_EOF
  cat > "$LAYER/conf/machine/pynq-z1.conf" <<'PYNQ_LAYER_EOF'
#@TYPE: Machine
#@NAME: Digilent PYNQ-Z1
#@DESCRIPTION: Zynq-7000 PYNQ-Z1 using a manually maintained board setup

require conf/machine/zynq-generic.conf

MACHINEOVERRIDES =. "pynq-z1:"

# Do not invoke XSA/SDT-based boot firmware generation. The initial board
# bring-up reuses the known-good PYNQ SD boot files.
XILINX_WITH_ESW = ""

PREFERRED_PROVIDER_virtual/kernel = "linux-xlnx"
PYNQ_LAYER_EOF
  cat > "$LAYER/conf/templates/default/bblayers.conf.sample" <<'PYNQ_LAYER_EOF'
BBLAYERS_CONF_VERSION = "2"

BBLAYERS ?= " \
  ##OEROOT##/meta \
  ##OEROOT##/meta-poky \
  ##OEROOT##/meta-yocto-bsp \
  ##OEROOT##/../meta-arm/meta-arm-toolchain \
  ##OEROOT##/../meta-arm/meta-arm \
  ##OEROOT##/../meta-xilinx/meta-xilinx-core \
  ##OEROOT##/../../meta-pynq-z1 \
"
PYNQ_LAYER_EOF
  cat > "$LAYER/conf/templates/default/local.conf.sample" <<'PYNQ_LAYER_EOF'
MACHINE = "pynq-z1"
DISTRO = "pynq-z1"

CONF_VERSION = "2"

# Optional: add "wic" to IMAGE_FSTYPES after staging the known-good
# BOOT.BIN, boot.scr and image.ub in tmp/deploy/images/pynq-z1/pynq-original/.
# IMAGE_FSTYPES:append = " wic"
PYNQ_LAYER_EOF
  cat > "$LAYER/recipes-core/images/pynq-z1-image.bb" <<'PYNQ_LAYER_EOF'
SUMMARY = "Minimal Yocto root filesystem for the Digilent PYNQ-Z1"
LICENSE = "MIT"

require recipes-core/images/core-image-minimal.bb

IMAGE_FSTYPES = "ext4 tar.gz"
IMAGE_FEATURES += "ssh-server-dropbear"

IMAGE_ROOTFS_SIZE = "65536"
IMAGE_ROOTFS_EXTRA_SPACE = "16384"

WKS_FILE = "pynq-z1-sd.wks"
IMAGE_BOOT_FILES = "pynq-original/BOOT.BIN;BOOT.BIN \
    pynq-original/boot.scr;boot.scr pynq-original/image.ub;image.ub"
do_image_wic[file-checksums] += "${DEPLOY_DIR_IMAGE}/pynq-original/BOOT.BIN:True \
    ${DEPLOY_DIR_IMAGE}/pynq-original/boot.scr:True \
    ${DEPLOY_DIR_IMAGE}/pynq-original/image.ub:True"
PYNQ_LAYER_EOF
  cat > "$LAYER/recipes-core/util-linux/files/0001-lsfd-parenthesize-bsearch-key.patch" <<'PYNQ_LAYER_EOF'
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
PYNQ_LAYER_EOF
  cat > "$LAYER/recipes-core/util-linux/util-linux_2.40.4.bbappend" <<'PYNQ_LAYER_EOF'
FILESEXTRAPATHS:prepend := "${THISDIR}/files:"

SRC_URI:append:class-native = " file://0001-lsfd-parenthesize-bsearch-key.patch"
PYNQ_LAYER_EOF
  cat > "$LAYER/recipes-devtools/bootgen/bootgen_2026.1.bbappend" <<'PYNQ_LAYER_EOF'
FILESEXTRAPATHS:prepend := "${THISDIR}/files:"

SRC_URI:append:class-native = " file://0001-cdo-load-cast-raw-data-to-char-pointer.patch"
PYNQ_LAYER_EOF
  cat > "$LAYER/recipes-devtools/bootgen/files/0001-cdo-load-cast-raw-data-to-char-pointer.patch" <<'PYNQ_LAYER_EOF'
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
PYNQ_LAYER_EOF
  cat > "$LAYER/wic/pynq-z1-sd.wks" <<'PYNQ_LAYER_EOF'
# The PYNQ U-Boot runs boot.scr from the first partition; the FIT image uses
# /dev/mmcblk0p2 as its root filesystem.
part /boot --source bootimg-partition --ondisk mmcblk0 --fstype=vfat --mkfs-extraopts="-S 512 -F 32" --label boot --active --align 4 --size 128
part / --source rootfs --ondisk mmcblk0 --fstype=ext4 --label rootfs --align 4

bootloader --ptable msdos
PYNQ_LAYER_EOF
)
```
