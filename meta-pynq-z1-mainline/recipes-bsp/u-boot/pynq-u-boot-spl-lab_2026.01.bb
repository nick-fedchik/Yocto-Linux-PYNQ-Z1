require recipes-bsp/u-boot/u-boot-xlnx_2026.01-xilinx-v2026.1.bb

SUMMARY = "Experimental U-Boot SPL and U-Boot for PYNQ-Z1"
LICENSE = "GPL-2.0-or-later"
COMPATIBLE_MACHINE = "^pynq-z1$"
PROVIDES = "${PN}"

FILESEXTRAPATHS:prepend := "${THISDIR}/files:"
SRC_URI += "file://pynq-z1-spl.cfg \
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

do_prepare_pynq_spl() {
    install -m 0644 ${WORKDIR}/zynq-pynq-z1-lab.dts ${S}/arch/arm/dts/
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
        bbfatal "ZYNQ_QSPI remained enabled in PYNQ-Z1 SPL config"
    test -f ${B}/spl/boot.bin || bbfatal "PYNQ-Z1 SPL did not produce spl/boot.bin"
    test -f ${B}/spl/u-boot-spl.elf || bbfatal "PYNQ-Z1 SPL did not produce spl/u-boot-spl.elf"
    test -f ${B}/u-boot.img || bbfatal "PYNQ-Z1 SPL build did not produce u-boot.img"
}

do_deploy() {
    install -d ${DEPLOYDIR}/pynq-z1-spl-lab
    install -m 0644 ${B}/spl/boot.bin ${DEPLOYDIR}/pynq-z1-spl-lab/
    install -m 0644 ${B}/spl/u-boot-spl.elf ${DEPLOYDIR}/pynq-z1-spl-lab/
    install -m 0644 ${B}/spl/u-boot-spl.bin ${DEPLOYDIR}/pynq-z1-spl-lab/
    install -m 0644 ${B}/spl/u-boot-spl.dtb ${DEPLOYDIR}/pynq-z1-spl-lab/
    install -m 0644 ${B}/u-boot.img ${DEPLOYDIR}/pynq-z1-spl-lab/
    install -m 0644 ${B}/u-boot.bin ${DEPLOYDIR}/pynq-z1-spl-lab/
    install -m 0644 ${B}/u-boot.dtb ${DEPLOYDIR}/pynq-z1-spl-lab/
    install -m 0644 ${B}/u-boot.elf ${DEPLOYDIR}/pynq-z1-spl-lab/
}
