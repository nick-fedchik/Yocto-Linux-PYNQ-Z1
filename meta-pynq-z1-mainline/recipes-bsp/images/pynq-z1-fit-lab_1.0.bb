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
