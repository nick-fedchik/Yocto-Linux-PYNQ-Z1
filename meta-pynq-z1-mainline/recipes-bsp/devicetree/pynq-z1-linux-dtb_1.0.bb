SUMMARY = "Mainline Linux Device Trees and Overlays for Digilent PYNQ-Z1"
LICENSE = "GPL-2.0-only"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/GPL-2.0-only;md5=801f80980d171dd6425610833a22dbe6"
COMPATIBLE_MACHINE = "^pynq-z1$"

SRC_URI = "file://zynq-pynq-z1-ps-draft.dts \
    file://zynq-pynq-z1-ps-slota.dts \
    file://zynq-pynq-z1-ps-slotb.dts \
    file://zynq-pynq-z1-axi-led.dtso \
    file://zynq-pynq-z1-axi-led-ext.dtso \
    file://zynq-pynq-z1-sdr.dtso"
DT_FILES = "zynq-pynq-z1-ps-draft.dts \
    zynq-pynq-z1-ps-slota.dts \
    zynq-pynq-z1-ps-slotb.dts \
    zynq-pynq-z1-axi-led.dtso \
    zynq-pynq-z1-axi-led-ext.dtso \
    zynq-pynq-z1-sdr.dtso"

inherit devicetree

SOURCE_DATE_EPOCH = "${SOURCE_DATE_EPOCH_FALLBACK}"
PROVIDES = ""

do_install:append() {
    install -Dm 0644 ${B}/zynq-pynq-z1-axi-led.dtbo \
        ${D}${nonarch_base_libdir}/firmware/pynq-z1-axi-led.dtbo
    install -Dm 0644 ${B}/zynq-pynq-z1-sdr.dtbo \
        ${D}${nonarch_base_libdir}/firmware/pynq-z1-sdr.dtbo
}

FILES:${PN} += " \
    ${nonarch_base_libdir}/firmware/pynq-z1-axi-led.dtbo \
    ${nonarch_base_libdir}/firmware/pynq-z1-sdr.dtbo \
"
