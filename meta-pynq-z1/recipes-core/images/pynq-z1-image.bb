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
