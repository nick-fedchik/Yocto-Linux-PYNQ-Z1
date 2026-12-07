SUMMARY = "SysVinit kernel and network sysctl hardening for PYNQ-Z1 release profile"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

SRC_URI = "file://90-pynq-hardening.conf \
    file://pynq-sysctl \
    file://pynq-operator.sudoers"

S = "${WORKDIR}"

inherit update-rc.d

INITSCRIPT_NAME = "pynq-sysctl"
INITSCRIPT_PARAMS = "start 38 S ."

CONFFILES:${PN} = "${sysconfdir}/sysctl.d/90-pynq-hardening.conf \
    ${sysconfdir}/sudoers.d/pynq-operator"

do_install() {
    install -Dm 0644 ${WORKDIR}/90-pynq-hardening.conf \
        ${D}${sysconfdir}/sysctl.d/90-pynq-hardening.conf
    install -Dm 0755 ${WORKDIR}/pynq-sysctl \
        ${D}${sysconfdir}/init.d/pynq-sysctl
    install -d -m 0750 ${D}${sysconfdir}/sudoers.d
    install -m 0440 ${WORKDIR}/pynq-operator.sudoers \
        ${D}${sysconfdir}/sudoers.d/pynq-operator
}
