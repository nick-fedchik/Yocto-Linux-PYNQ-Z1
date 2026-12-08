SUMMARY = "Upstream stable Linux for PYNQ-Z1 experiments"
LICENSE = "GPL-2.0-only"
LIC_FILES_CHKSUM = "file://COPYING;md5=6bc538ed5bd9a7fc9398086aedcd7e46"

FILESEXTRAPATHS:prepend := "${THISDIR}/files:"
SRC_URI = "https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-${PV}.tar.xz \
    file://0001-iio-adc-xilinx-xadc-expose-vaux-extend-names.patch \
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
    for sym in \
        CONFIG_FPGA_MGR_ZYNQ_FPGA \
        CONFIG_OF_FPGA_REGION \
        CONFIG_OF_OVERLAY \
        CONFIG_STRICT_DEVMEM \
        CONFIG_IO_STRICT_DEVMEM \
        CONFIG_EXPERT \
        CONFIG_PREEMPT_RT \
        CONFIG_HIGH_RES_TIMERS \
        CONFIG_IIO \
        CONFIG_XILINX_XADC \
        CONFIG_IIO_BUFFER \
        CONFIG_IIO_KFIFO_BUF \
        CONFIG_IIO_TRIGGERED_BUFFER \
        CONFIG_SPI_SPIDEV \
        CONFIG_I2C_CHARDEV \
        CONFIG_GPIO_CDEV \
        CONFIG_PTP_1588_CLOCK \
        CONFIG_PPS \
        CONFIG_PPS_CLIENT_GPIO
    do
        grep -q "^${sym}=y" ${B}/.config || \
            bbfatal "${sym} was not enabled in final kernel .config"
    done
}
