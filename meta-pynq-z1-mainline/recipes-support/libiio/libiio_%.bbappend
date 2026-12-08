FILESEXTRAPATHS:prepend := "${THISDIR}/files:"

SRC_URI:append = " file://iiod.init"

# Strictly disable Python bindings and DNS-SD bloat so python3 never enters target rootfs
PACKAGECONFIG:remove = "libiio-python3 dnssd"
EXTRA_OECMAKE:append = " -DPYTHON_BINDINGS=OFF -DCPP_BINDINGS=OFF"
RDEPENDS:${PN}-python3 = ""
ALLOW_EMPTY:${PN}-python3 = "1"

inherit update-rc.d

INITSCRIPT_PACKAGES = "${PN}-iiod"
INITSCRIPT_NAME:${PN}-iiod = "iiod"
INITSCRIPT_PARAMS:${PN}-iiod = "defaults 90 10"

FILES:${PN}-iiod += "${sysconfdir}/init.d/iiod"

do_install:append() {
    if [ -n "${PYTHON_SITEPACKAGES_DIR}" ]; then
        rm -rf "${D}${PYTHON_SITEPACKAGES_DIR}"
    fi
    rm -rf "${D}${libdir}/python"*
    install -Dm 0755 "${WORKDIR}/iiod.init" "${D}${sysconfdir}/init.d/iiod"
}
