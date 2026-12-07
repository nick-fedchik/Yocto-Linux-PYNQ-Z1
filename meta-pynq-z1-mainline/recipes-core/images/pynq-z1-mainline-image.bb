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
