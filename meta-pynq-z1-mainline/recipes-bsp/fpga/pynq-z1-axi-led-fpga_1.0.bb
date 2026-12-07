SUMMARY = "OpenXC7 RTL synthesis and deterministic zynq-fpga firmware for PYNQ-Z1"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"
COMPATIBLE_MACHINE = "^pynq-z1$"
PACKAGE_ARCH = "${MACHINE_ARCH}"
INHIBIT_DEFAULT_DEPS = "1"

python () {
    if d.getVar("BUILD_ARCH") != "x86_64":
        raise bb.parse.SkipRecipe("Pinned OpenXC7 Linux x86_64 binary archives require an x86_64 build host")
}

SRC_URI = " \
    https://github.com/FPGAwars/tools-openxc7/releases/download/2026-09-24/apio-openxc7-linux-x86-64-20260924.tgz;name=openxc7;subdir=tools/openxc7 \
    https://github.com/FPGAwars/tools-openxc7/releases/download/2026-09-24/apio-xilinx-chipdb-xc7z020clg400-20260924.bin.tgz;name=chipdb;subdir=tools/chipdb \
    https://github.com/FPGAwars/tools-oss-cad-suite/releases/download/2026-09-15/apio-oss-cad-suite-linux-x86-64-20260915.tgz;name=osscad;subdir=tools/oss-cad-suite \
    file://axi_led_ctrl.v;subdir=rtl \
    file://main.v;subdir=rtl \
    file://pynq-z1.xdc;subdir=rtl \
    file://axi_led_ctrl_tb.v;subdir=rtl \
    file://bit2zynqbin.py;subdir=rtl \
"
SRC_URI[openxc7.sha256sum] = "45849f8d282cc0220f8f0ba39c43a11236b4ea3aceb75575cdc2ac75b165393e"
SRC_URI[chipdb.sha256sum] = "cbe3cf3a4e26a6d4911c6b88468eccb1bb75d4e0e8a7059edcc578b9be95357b"
SRC_URI[osscad.sha256sum] = "538eb0636adea1682bdf1b3e709e2fc5e41deb7595c742f86b43137a55fbcb6d"

S = "${WORKDIR}/rtl"
B = "${WORKDIR}/build"
SOURCE_DATE_EPOCH = "${SOURCE_DATE_EPOCH_FALLBACK}"

inherit deploy

PYNQ_AXI_LED_CHIPDB_SHA256 = "36fdf6659c87fa0e5958e1f417181fc3658440d51fd60f4b43b094a86c0b9492"
PYNQ_AXI_LED_RAW_SHA256 = "e85819ff5e43f06e07d8c520cd81788a0d490570e41da97508c391fb68f2b757"
PYNQ_AXI_LED_BIN_SHA256 = "cc840c36764d3262a927ef3f6fcfe91ae881e67212e87972d2ab83ab890e037f"

do_compile[dirs] = "${B}"
do_compile() {
    OPENXC7_DIR=$(dirname "$(dirname "$(find "${WORKDIR}/tools/openxc7" -path '*/bin/nextpnr-xilinx' | head -n 1)")")
    OSSCAD_DIR=$(dirname "$(dirname "$(find "${WORKDIR}/tools/oss-cad-suite" -path '*/bin/yosys' | head -n 1)")")
    CHIPDB_FILE=$(find "${WORKDIR}/tools/chipdb" -name 'xc7z020clg400.bin' | head -n 1)

    test -x "${OPENXC7_DIR}/bin/nextpnr-xilinx" || bbfatal "nextpnr-xilinx not found in unpacked openxc7"
    test -x "${OSSCAD_DIR}/bin/yosys" || bbfatal "yosys not found in unpacked oss-cad-suite"
    test -r "${CHIPDB_FILE}" || bbfatal "xc7z020clg400.bin not found in unpacked chipdb"
    echo "${PYNQ_AXI_LED_CHIPDB_SHA256}  ${CHIPDB_FILE}" | sha256sum -c -

    "${OSSCAD_DIR}/bin/iverilog" -g2012 -o "${B}/axi_led_ctrl_tb.out" \
        "${S}/axi_led_ctrl.v" "${S}/axi_led_ctrl_tb.v"
    "${OSSCAD_DIR}/bin/vvp" "${B}/axi_led_ctrl_tb.out"

    "${OSSCAD_DIR}/bin/yosys" \
        -p "synth_xilinx -arch xc7 -top main ; write_json ${B}/hardware.json" \
        -q -DSYNTHESIZE "${S}/axi_led_ctrl.v" "${S}/main.v"
    "${OPENXC7_DIR}/bin/nextpnr-xilinx" \
        --chipdb "${CHIPDB_FILE}" \
        --xdc "${S}/pynq-z1.xdc" \
        --json "${B}/hardware.json" \
        --fasm "${B}/hardware.fasm" \
        --report "${B}/hardware.pnr" \
        -q --freq 100
    "${OPENXC7_DIR}/bin/fasm2frames" \
        --part xc7z020clg400-1 \
        --db-root "${OPENXC7_DIR}/share/nextpnr/external/prjxray-db/zynq7" \
        "${B}/hardware.fasm" > "${B}/hardware.frames"
    "${OPENXC7_DIR}/bin/xc7frames2bit" \
        --part_file "${OPENXC7_DIR}/share/nextpnr/external/prjxray-db/zynq7/xc7z020clg400-1/part.yaml" \
        --part_name xc7z020clg400-1 \
        --frm_file "${B}/hardware.frames" \
        --output_file "${B}/hardware.bit"

    PYTHONDONTWRITEBYTECODE=1 python3 "${S}/bit2zynqbin.py" \
        "${B}/hardware.bit" \
        "${B}/pynq-z1-axi-led.bin" \
        "${PYNQ_AXI_LED_RAW_SHA256}" \
        "${PYNQ_AXI_LED_BIN_SHA256}"
}

do_install() {
    install -Dm 0644 ${B}/pynq-z1-axi-led.bin \
        ${D}${nonarch_base_libdir}/firmware/pynq-z1-axi-led.bin
}

do_deploy() {
    install -Dm 0644 ${B}/hardware.bit ${DEPLOYDIR}/pynq-z1-axi-led/fpga.bit
    install -Dm 0644 ${B}/hardware.pnr ${DEPLOYDIR}/pynq-z1-axi-led/hardware.pnr
}
addtask deploy after do_compile before do_build

FILES:${PN} = "${nonarch_base_libdir}/firmware/pynq-z1-axi-led.bin"
