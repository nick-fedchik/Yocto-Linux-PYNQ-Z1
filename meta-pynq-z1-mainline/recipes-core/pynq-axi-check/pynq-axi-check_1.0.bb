SUMMARY = "Diagnostic tool for the experimental PYNQ-Z1 OpenXC7 M_AXI_GP0 peripheral"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

SRC_URI = "file://pynq-axi-check.c \
    file://pynq-axi-sysfs-check.c"
S = "${WORKDIR}"

do_compile() {
    ${CC} ${CFLAGS} ${LDFLAGS} -O2 -Wall -Wextra \
        ${WORKDIR}/pynq-axi-check.c -o ${B}/pynq-axi-check
    ${CC} ${CFLAGS} ${LDFLAGS} -O2 -Wall -Wextra \
        ${WORKDIR}/pynq-axi-sysfs-check.c -o ${B}/pynq-axi-sysfs-check
}

PACKAGES =+ "${PN}-sysfs"
FILES:${PN}-sysfs = "${bindir}/pynq-axi-sysfs-check"
RDEPENDS:${PN} += "${PN}-sysfs"

do_install() {
    install -Dm 0755 ${B}/pynq-axi-check ${D}${bindir}/pynq-axi-check
    install -Dm 0755 ${B}/pynq-axi-sysfs-check ${D}${bindir}/pynq-axi-sysfs-check
}
