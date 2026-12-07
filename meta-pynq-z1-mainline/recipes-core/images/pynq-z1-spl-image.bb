require recipes-core/images/pynq-z1-mainline-image.bb

SUMMARY = "Experimental PYNQ-Z1 image with custom SPL, U-Boot, boot script and FIT"

IMAGE_INSTALL:append = " pynq-axi-check pynq-axi-led pynq-z1-axi-led-fpga pynq-z1-linux-dtb"
IMAGE_FSTYPES += "wic"
IMAGE_BOOT_FILES = "pynq-z1-spl-lab/boot.bin;BOOT.BIN \
    pynq-z1-spl-lab/u-boot.img;u-boot.img \
    pynq-z1-boot-script/boot.scr;boot.scr \
    pynq-z1-fit-lab/image.ub;image.ub"
do_image_wic[depends] += "pynq-u-boot-spl-lab:do_deploy \
    pynq-z1-boot-script:do_deploy pynq-z1-fit-lab:do_deploy"
do_image_wic[file-checksums] = ""
