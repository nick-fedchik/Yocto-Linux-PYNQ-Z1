FILESEXTRAPATHS:prepend := "${THISDIR}/files:"

SRC_URI:append = " file://pynq-chrony.conf"
PACKAGECONFIG:remove = "editline"

do_install:append() {
    install -m 0644 ${WORKDIR}/pynq-chrony.conf ${D}${sysconfdir}/chrony.conf
}
