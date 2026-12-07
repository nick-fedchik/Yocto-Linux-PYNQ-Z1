# PYNQ-Z1 stage-1 Yocto layer

This historical stage-1 layer builds a minimal Yocto root filesystem for the Zynq-7000 PYNQ-Z1
without requiring Vivado or an XSA. It targets the Yocto Project Scarthgap
release and uses the zynq-generic machine metadata from `meta-xilinx-core`.
(For the full standalone distribution with custom U-Boot SPL, mainline Linux 7.3.7,
OpenXC7 FPGA synthesis, Verified Boot, and A/B updates, see
[`../meta-pynq-z1-mainline/`](../meta-pynq-z1-mainline/).)

By default, this initial milestone builds an ext4 root filesystem, not a complete
SD-card image. An optional WIC layout combines that rootfs with the stock
PYNQ-Z1 `BOOT.BIN`, `boot.scr`, and FIT `image.ub`. The boot script loads the
FIT, which contains the board device tree and mounts `/dev/mmcblk0p2` as its
root filesystem.

Required layers (Scarthgap branch):

- Poky
- `meta-arm`
- `meta-xilinx` (`meta-xilinx-core`)
- This layer

The XSA-based `meta-xilinx-tools` and SDT machine-generation flow are not
required for this initial rootfs build. Later work can replace the reused FIT
with a Yocto-built kernel and manually maintained PYNQ-Z1 device tree, then
integrate the OpenXC7 bitstream flow.

## Initial build setup

The full host, user-namespace and build instructions are in
[`../docs/PYNQ-Z1-Yocto-Base-System-Guildeline-EN.md`](../docs/PYNQ-Z1-Yocto-Base-System-Guildeline-EN.md). From this directory's parent,
fetch the tested revisions into new directories:

```bash
mkdir sources
git clone --branch scarthgap https://git.yoctoproject.org/poky sources/poky
git clone --branch scarthgap https://git.yoctoproject.org/meta-arm sources/meta-arm
git clone --branch scarthgap https://github.com/Xilinx/meta-xilinx.git sources/meta-xilinx
git -C sources/poky checkout --detach 0096c7084e2bcfb9f136e827a7fe94920744ac6a
git -C sources/meta-arm checkout --detach 0a4b911d9fd63ab29c4532a907fae3282dbdcfe4
git -C sources/meta-xilinx checkout --detach 79fd6ec8b1d373c9b8aa988d51558c250fc81ad3
```

Initialize the build directory with this layer's templates, then build the
root filesystem:

```bash
TEMPLATECONF="$PWD/meta-pynq-z1/conf/templates/default" \
  source sources/poky/oe-init-build-env build
bitbake pynq-z1-image
```

## Optional SD-card image

The WIC image uses three PYNQ-Z1 boot files from the publicly available
[PYNQ-Z1 v3.1.1 image](https://www.pynq.io/boards.html). Follow section 5 of
[`../docs/PYNQ-Z1-Yocto-Base-System-Guildeline-EN.md`](../docs/PYNQ-Z1-Yocto-Base-System-Guildeline-EN.md) (or its Ukrainian counterpart)
to download the archive, extract and check the files without mounting the
image. The files are prebuilt binaries, not a reproducible OpenXC7 boot flow.
Stage only those three files so they do not overwrite Yocto-generated files:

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

The `install` commands overwrite existing staged files; check their intended
versions before restaging. Compare the printed checksums with the guide.

In `build/conf/local.conf`, enable WIC:

```bitbake
IMAGE_FSTYPES:append:pn-pynq-z1-image = " wic"
```

Then run `bitbake pynq-z1-image` again. The image is
`build/tmp/deploy/images/pynq-z1/pynq-z1-image-pynq-z1.rootfs.wic`. Restage
the files if the originals change or the deploy directory is cleared. BitBake
tracks the staged files' contents when deciding whether to rebuild the image.
This reuses the existing PYNQ boot chain; it does not build a new kernel,
device tree, or programmable-logic overlay. The image and its compatibility
with the reused kernel must be tested on the board before relying on them.

This layer's template does not enable `debug-tweaks`; if explicitly enabled,
it permits insecure development access. With Dropbear, an empty root password can allow
unauthenticated root login over SSH. Remove that feature and configure
authentication before connecting the board to an untrusted network.
