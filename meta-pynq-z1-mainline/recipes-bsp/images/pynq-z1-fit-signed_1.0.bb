SUMMARY = "RSA-2048 signed FIT image for PYNQ-Z1 Verified Boot release profile"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"
COMPATIBLE_MACHINE = "^pynq-z1$"
PACKAGE_ARCH = "${MACHINE_ARCH}"

SRC_URI = "file://image-signed.its"
S = "${WORKDIR}"
B = "${WORKDIR}/build"

DEPENDS = "u-boot-mkimage-native dtc-native openssl-native pynq-fit-keys-native"
inherit deploy

do_compile[depends] += "virtual/kernel:do_deploy pynq-z1-linux-dtb:do_deploy"
do_compile() {
    install -m 0644 ${DEPLOY_DIR_IMAGE}/zImage ${B}/zImage
    install -m 0644 ${DEPLOY_DIR_IMAGE}/devicetree/zynq-pynq-z1-ps-slota.dtb ${B}/system-slota.dtb
    install -m 0644 ${DEPLOY_DIR_IMAGE}/devicetree/zynq-pynq-z1-ps-slotb.dtb ${B}/system-slotb.dtb
    install -m 0644 ${DEPLOY_DIR_IMAGE}/devicetree/zynq-pynq-z1-axi-led-ext.dtbo ${B}/pl-axi-ext.dtbo
    install -m 0644 ${WORKDIR}/image-signed.its ${B}/image-signed.its
    cd ${B}
    fdtoverlay -i system-slota.dtb -o verify-axi-ext.dtb pl-axi-ext.dtbo
    mkimage -f image-signed.its -k "${STAGING_DATADIR_NATIVE}/pynq-fit-keys" -r image.ub
    fdtget -t bx image.ub /configurations/conf-1/signature-0 value | grep -q '[0-9a-f]' || \
        bbfatal "conf-1 RSA-2048 signature value missing in signed image.ub"
    fdtget -t bx image.ub /configurations/conf-b/signature-0 value | grep -q '[0-9a-f]' || \
        bbfatal "conf-b RSA-2048 signature value missing in signed image.ub"
    fdtget -t bx image.ub /configurations/conf-axi/signature-0 value | grep -q '[0-9a-f]' || \
        bbfatal "conf-axi RSA-2048 signature value missing in signed image.ub"
}

do_deploy() {
    install -Dm 0644 ${B}/image.ub ${DEPLOYDIR}/pynq-z1-fit-signed/image.ub
}
addtask deploy after do_compile before do_build
