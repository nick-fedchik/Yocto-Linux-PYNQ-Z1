SUMMARY = "Atomic A/B slot manager and Verified-Boot updater for PYNQ-Z1"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

SRC_URI = "file://pynq-ab-update.c"
S = "${WORKDIR}"

do_compile() {
    ${CC} ${CFLAGS} ${LDFLAGS} -O2 -Wall -Wextra \
        ${WORKDIR}/pynq-ab-update.c -o ${B}/pynq-ab-update
}

do_install() {
    install -Dm 0755 ${B}/pynq-ab-update ${D}${sbindir}/pynq-ab-update
}
