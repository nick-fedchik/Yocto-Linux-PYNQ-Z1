require recipes-bsp/u-boot/u-boot-xlnx_2026.01-xilinx-v2026.1.bb

SUMMARY = "Experimental U-Boot for PYNQ-Z1, loaded after PS initialization"
COMPATIBLE_MACHINE = "^pynq-z1$"
PROVIDES = "${PN}"

FILESEXTRAPATHS:prepend := "${THISDIR}/files:"
SRC_URI += "file://pynq-z1-uboot.cfg file://zynq-pynq-z1-lab.dts"

UBOOT_MACHINE = "xilinx_zynq_virt_defconfig"
UBOOT_INITIAL_ENV = ""
UBOOTELF_NODTB_BINARY = ""
UBOOT_NODTB_BINARY = ""
UBOOT_DTB_BINARY = ""
UBOOT_SIGN_ENABLE = "0"
UBOOT_FITIMAGE_ENABLE = "0"
SPL_SIGN_ENABLE = "0"

do_prepare_pynq_uboot() {
    install -m 0644 ${WORKDIR}/zynq-pynq-z1-lab.dts ${S}/arch/arm/dts/
    grep -qxF 'dtb-$(CONFIG_ARCH_ZYNQ) += zynq-pynq-z1-lab.dtb' ${S}/arch/arm/dts/Makefile || \
        printf '\ndtb-$(CONFIG_ARCH_ZYNQ) += zynq-pynq-z1-lab.dtb\n' >> ${S}/arch/arm/dts/Makefile
}
addtask prepare_pynq_uboot after do_patch before do_configure

do_deploy() {
    install -d ${DEPLOYDIR}/pynq-z1-uboot-lab
    install -m 0644 ${B}/u-boot.bin ${DEPLOYDIR}/pynq-z1-uboot-lab/
    install -m 0644 ${B}/u-boot.dtb ${DEPLOYDIR}/pynq-z1-uboot-lab/
    install -m 0644 ${B}/u-boot.elf ${DEPLOYDIR}/pynq-z1-uboot-lab/
}
