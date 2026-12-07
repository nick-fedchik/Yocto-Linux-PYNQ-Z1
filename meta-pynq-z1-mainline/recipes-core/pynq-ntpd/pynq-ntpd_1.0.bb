SUMMARY = "NTP client startup for PYNQ-Z1"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

SRC_URI = "file://pynq-ntpd \
           file://pynq-ntpd.default"

S = "${WORKDIR}"

inherit update-rc.d

INITSCRIPT_NAME = "pynq-ntpd"
INITSCRIPT_PARAMS = "start 60 2 3 4 5 . stop 20 0 1 6 ."

RDEPENDS:${PN} = "busybox"
CONFFILES:${PN} = "${sysconfdir}/default/pynq-ntpd"

do_install() {
    install -d ${D}${sysconfdir}/init.d ${D}${sysconfdir}/default
    install -m 0755 ${WORKDIR}/pynq-ntpd ${D}${sysconfdir}/init.d/pynq-ntpd
    install -m 0644 ${WORKDIR}/pynq-ntpd.default ${D}${sysconfdir}/default/pynq-ntpd
}
