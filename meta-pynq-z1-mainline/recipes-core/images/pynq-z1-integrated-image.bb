require recipes-core/images/pynq-z1-mainline-image.bb

SUMMARY = "Experimental PYNQ-Z1 image with generated boot script and FIT"

IMAGE_FSTYPES += "wic"
IMAGE_BOOT_FILES = "pynq-mainline/BOOT.BIN;BOOT.BIN \
    pynq-z1-boot-script/boot.scr;boot.scr pynq-z1-fit-lab/image.ub;image.ub"
do_image_wic[depends] += "pynq-z1-boot-script:do_deploy pynq-z1-fit-lab:do_deploy"
do_image_wic[file-checksums] = "${DEPLOY_DIR_IMAGE}/pynq-mainline/BOOT.BIN:True"
