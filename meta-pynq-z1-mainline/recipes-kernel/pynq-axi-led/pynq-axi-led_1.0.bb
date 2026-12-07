SUMMARY = "Kernel driver and runtime DT overlay loader for PYNQ-Z1 OpenXC7 M_AXI_GP0"
LICENSE = "GPL-2.0-only"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/GPL-2.0-only;md5=801f80980d171dd6425610833a22dbe6"
COMPATIBLE_MACHINE = "^pynq-z1$"

inherit module

SRC_URI = "file://Makefile \
    file://pynq_axi_led.c \
    file://pynq_fpga_ovl.c"

S = "${WORKDIR}"

RPROVIDES:${PN} += "kernel-module-pynq-axi-led kernel-module-pynq-fpga-ovl"
