SUMMARY = "Experimental PYNQ-Z1 SD boot script"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"
COMPATIBLE_MACHINE = "^pynq-z1$"
PACKAGE_ARCH = "${MACHINE_ARCH}"

SRC_URI = "file://boot.cmd"
S = "${WORKDIR}"
B = "${WORKDIR}/build"

DEPENDS = "u-boot-mkimage-native"
inherit deploy

do_compile() {
    mkimage -A arm -O linux -T script -C none \
        -n "PYNQ-Z1 SD boot" -d ${WORKDIR}/boot.cmd ${B}/boot.scr
}

do_deploy() {
    install -Dm 0644 ${B}/boot.scr ${DEPLOYDIR}/pynq-z1-boot-script/boot.scr
}
addtask deploy after do_compile before do_build
