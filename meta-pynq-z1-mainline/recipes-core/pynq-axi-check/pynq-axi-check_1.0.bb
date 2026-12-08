SUMMARY = "Diagnostic tools for PYNQ-Z1 OpenXC7 M_AXI_GP0 and DIY SDR S_AXI_HP0 peripherals"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

FILESEXTRAPATHS:prepend := "${THISDIR}/files:${THISDIR}/../../recipes-kernel/pynq-sdr-ring/files:"

SRC_URI = "file://pynq-axi-check.c \
    file://pynq-axi-sysfs-check.c \
    file://pynq-sdr-check.c \
    file://pynq_sdr_ring_uapi.h"
S = "${WORKDIR}"
SOURCE_DATE_EPOCH = "${SOURCE_DATE_EPOCH_FALLBACK}"

do_compile() {
    ${CC} ${CFLAGS} ${LDFLAGS} -O2 -Wall -Wextra \
        ${WORKDIR}/pynq-axi-check.c -o ${B}/pynq-axi-check
    ${CC} ${CFLAGS} ${LDFLAGS} -O2 -Wall -Wextra \
        ${WORKDIR}/pynq-axi-sysfs-check.c -o ${B}/pynq-axi-sysfs-check
    ${CC} ${CFLAGS} ${LDFLAGS} -I${WORKDIR} -O2 -Wall -Wextra \
        ${WORKDIR}/pynq-sdr-check.c -o ${B}/pynq-sdr-check
}

PACKAGES =+ "${PN}-sysfs"
FILES:${PN}-sysfs = "${bindir}/pynq-axi-sysfs-check ${bindir}/pynq-sdr-check"
RDEPENDS:${PN} += "${PN}-sysfs"

do_install() {
    install -Dm 0755 ${B}/pynq-axi-check ${D}${bindir}/pynq-axi-check
    install -Dm 0755 ${B}/pynq-axi-sysfs-check ${D}${bindir}/pynq-axi-sysfs-check
    install -Dm 0755 ${B}/pynq-sdr-check ${D}${bindir}/pynq-sdr-check
}
