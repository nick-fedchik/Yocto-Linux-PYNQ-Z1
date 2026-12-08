# Strip any Python helper scripts so file-rdeps never pulls python3 into target rootfs.
EXTRA_OEMAKE += "PYLIB=''"
PTEST_ENABLED = "0"
RDEPENDS:${PN}-ptest = ""

do_install:append() {
    rm -rf "${D}${libdir}/python"*
    rm -f "${D}${bindir}"/*.py "${D}${sbindir}"/*.py
    rm -f "${D}${bindir}/hwlatdetect" "${D}${sbindir}/hwlatdetect"
    rm -f "${D}${bindir}/get_cyclictest_snapshot" "${D}${sbindir}/get_cyclictest_snapshot"
    for f in "${D}${bindir}"/* "${D}${sbindir}"/*; do
        [ -f "$f" ] || continue
        if head -n 1 "$f" | grep -qi 'python'; then
            rm -f "$f"
        fi
    done
}
