require recipes-core/images/pynq-z1-release-image.bb

SUMMARY = "Hardened A/B dual-slot PYNQ-Z1 Verified-Boot release image with persistent data partition"

WKS_FILE = "pynq-z1-ab-sd.wks"
IMAGE_BOOT_FILES = "pynq-z1-spl-release/boot.bin;BOOT.BIN \
    pynq-z1-spl-release/u-boot.img;u-boot.img \
    pynq-z1-fit-signed/image.ub;image_a.ub \
    pynq-z1-fit-signed/image.ub;image_b.ub"
