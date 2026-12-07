SUMMARY = "Upstream stable Linux for PYNQ-Z1 experiments"
LICENSE = "GPL-2.0-only"
LIC_FILES_CHKSUM = "file://COPYING;md5=6bc538ed5bd9a7fc9398086aedcd7e46"

FILESEXTRAPATHS:prepend := "${THISDIR}/files:"
SRC_URI = "https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-${PV}.tar.xz \
    file://pynq-fpga.cfg"
SRC_URI[sha256sum] = "c4cbb90c12f90d59e49320b9ab0b5e7b7de0c15dd56ede5bc0c81ba16b30e59d"
LINUX_VERSION = "${PV}"
COMPATIBLE_MACHINE = "^pynq-z1$"

inherit kernel

S = "${WORKDIR}/linux-${PV}"
DEPENDS += "openssl-native util-linux-native pigz-native"
EXTRA_OEMAKE += 'KGZIP="pigz -p 1"'
KERNEL_IMAGETYPE = "zImage"
KERNEL_DEVICETREE = ""
KERNEL_CONFIG_COMMAND = "oe_runmake -C ${S} O=${B} multi_v7_defconfig"

do_configure:append() {
    ${S}/scripts/kconfig/merge_config.sh -m -O ${B} ${B}/.config ${WORKDIR}/pynq-fpga.cfg
    oe_runmake -C ${S} O=${B} olddefconfig
    grep -q '^CONFIG_FPGA_MGR_ZYNQ_FPGA=y' ${B}/.config || \
        bbfatal "CONFIG_FPGA_MGR_ZYNQ_FPGA was not enabled"
    grep -q '^CONFIG_OF_FPGA_REGION=y' ${B}/.config || \
        bbfatal "CONFIG_OF_FPGA_REGION was not enabled"
    grep -q '^CONFIG_IO_STRICT_DEVMEM=y' ${B}/.config || \
        bbfatal "CONFIG_IO_STRICT_DEVMEM was not enabled"
}
