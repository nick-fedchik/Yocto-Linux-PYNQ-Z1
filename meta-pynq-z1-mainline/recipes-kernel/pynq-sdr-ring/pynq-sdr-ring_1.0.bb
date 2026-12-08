SUMMARY = "Zynq-7000 DIY FPGA SDR S_AXI_HP0 DMA ring buffer and IEEE-1588 PHC kernel module"
LICENSE = "GPL-2.0-only"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/GPL-2.0-only;md5=801f80980d171dd6425610833a22dbe6"
COMPATIBLE_MACHINE = "^pynq-z1$"

inherit module

SRC_URI = "file://Makefile \
    file://pynq_sdr_ring_uapi.h \
    file://pynq_sdr_ring.c"

S = "${WORKDIR}"
SOURCE_DATE_EPOCH = "${SOURCE_DATE_EPOCH_FALLBACK}"

RPROVIDES:${PN} += "kernel-module-pynq-sdr-ring"
