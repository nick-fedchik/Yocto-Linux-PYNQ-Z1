require recipes-bsp/u-boot/u-boot-xlnx_2026.01-xilinx-v2026.1.bb

SUMMARY = "Hardened U-Boot SPL and Verified Boot U-Boot for PYNQ-Z1 release profile"
LICENSE = "GPL-2.0-or-later"
COMPATIBLE_MACHINE = "^pynq-z1$"
PROVIDES = "${PN}"

DEPENDS += "pynq-fit-keys-native dtc-native u-boot-mkimage-native"

FILESEXTRAPATHS:prepend := "${THISDIR}/files:"
SRC_URI += "file://pynq-z1-spl.cfg \
    file://pynq-z1-spl-release.cfg \
    file://zynq-pynq-z1-lab.dts \
    file://gen_ps7_init_pynq_z1.py"

UBOOT_MACHINE = "xilinx_zynq_virt_defconfig"
SPL_BINARY = ""
UBOOT_INITIAL_ENV = ""
UBOOTELF_NODTB_BINARY = ""
UBOOT_NODTB_BINARY = ""
UBOOT_DTB_BINARY = ""
UBOOT_SIGN_ENABLE = "0"
UBOOT_FITIMAGE_ENABLE = "0"
SPL_SIGN_ENABLE = "0"

do_prepare_pynq_spl[depends] += "pynq-fit-keys-native:do_populate_sysroot"
do_prepare_pynq_spl() {
    install -m 0644 ${WORKDIR}/zynq-pynq-z1-lab.dts ${S}/arch/arm/dts/zynq-pynq-z1-lab.dts
    cat ${STAGING_DATADIR_NATIVE}/pynq-fit-keys/pubkey.dtsi >> ${S}/arch/arm/dts/zynq-pynq-z1-lab.dts
    grep -qxF 'dtb-$(CONFIG_ARCH_ZYNQ) += zynq-pynq-z1-lab.dtb' ${S}/arch/arm/dts/Makefile || \
        printf '\ndtb-$(CONFIG_ARCH_ZYNQ) += zynq-pynq-z1-lab.dtb\n' >> ${S}/arch/arm/dts/Makefile
    install -d ${S}/board/xilinx/zynq/zynq-pynq-z1-lab
    PYTHONDONTWRITEBYTECODE=1 python3 ${WORKDIR}/gen_ps7_init_pynq_z1.py --self-test \
        -o ${S}/board/xilinx/zynq/zynq-pynq-z1-lab/ps7_init_gpl.c
}
addtask prepare_pynq_spl after do_patch before do_configure

do_compile:append() {
    grep -A1 '^ *\.text\.ps7_init$' ${B}/spl/u-boot-spl.map | \
        grep -q 'zynq-pynq-z1-lab/ps7_init_gpl\.o' || \
        bbfatal "PYNQ-Z1 SPL did not link ps7_init from zynq-pynq-z1-lab/ps7_init_gpl.o"
    ! grep -q '^CONFIG_ZYNQ_QSPI=y' ${B}/.config || \
        bbfatal "ZYNQ_QSPI remained enabled in PYNQ-Z1 release SPL config"
    grep -qx 'CONFIG_BOOTDELAY=-2' ${B}/.config || \
        bbfatal "CONFIG_BOOTDELAY=-2 was not enabled in release U-Boot"
    grep -qx 'CONFIG_FIT_SIGNATURE=y' ${B}/.config || \
        bbfatal "CONFIG_FIT_SIGNATURE=y was not enabled in release U-Boot"
    ! grep -q '^CONFIG_LEGACY_IMAGE_FORMAT=y' ${B}/.config || \
        bbfatal "CONFIG_LEGACY_IMAGE_FORMAT remained enabled in release U-Boot"
    dumpimage -T flat_dt -p 1 -o ${B}/verify-uboot-fdt.dtb ${B}/u-boot.img
    test "$(fdtget ${B}/verify-uboot-fdt.dtb /signature/key-pynq-fit required)" = "conf" || \
        bbfatal "u-boot.img control FDT missing /signature/key-pynq-fit required=conf"
}

do_deploy() {
    install -d ${DEPLOYDIR}/pynq-z1-spl-release
    install -m 0644 ${B}/spl/boot.bin ${DEPLOYDIR}/pynq-z1-spl-release/
    install -m 0644 ${B}/spl/u-boot-spl.elf ${DEPLOYDIR}/pynq-z1-spl-release/
    install -m 0644 ${B}/spl/u-boot-spl.bin ${DEPLOYDIR}/pynq-z1-spl-release/
    install -m 0644 ${B}/spl/u-boot-spl.dtb ${DEPLOYDIR}/pynq-z1-spl-release/
    install -m 0644 ${B}/u-boot.img ${DEPLOYDIR}/pynq-z1-spl-release/
    install -m 0644 ${B}/u-boot.bin ${DEPLOYDIR}/pynq-z1-spl-release/
    install -m 0644 ${B}/u-boot.dtb ${DEPLOYDIR}/pynq-z1-spl-release/
    install -m 0644 ${B}/u-boot.elf ${DEPLOYDIR}/pynq-z1-spl-release/
}
