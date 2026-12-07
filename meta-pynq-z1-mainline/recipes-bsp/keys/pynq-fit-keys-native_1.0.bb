SUMMARY = "Build-local RSA-2048 signing keypair and public-key DTSI for PYNQ-Z1 Verified Boot"
LICENSE = "MIT"
LIC_FILES_CHKSUM = "file://${COMMON_LICENSE_DIR}/MIT;md5=0835ade698e0bcf8506ecda2f7b4f302"

inherit native

DEPENDS = "openssl-native u-boot-mkimage-native dtc-native"
S = "${WORKDIR}"
B = "${WORKDIR}/build"

PYNQ_FIT_KEY_DIR ?= ""
do_compile[file-checksums] += "${@'${PYNQ_FIT_KEY_DIR}/pynq-fit.key:True ${PYNQ_FIT_KEY_DIR}/pynq-fit.crt:True' if d.getVar('PYNQ_FIT_KEY_DIR') else ''}"

do_compile[dirs] = "${B}"
do_compile() {
    if [ -n "${PYNQ_FIT_KEY_DIR}" ]; then
        test -r "${PYNQ_FIT_KEY_DIR}/pynq-fit.key" || \
            bbfatal "Missing ${PYNQ_FIT_KEY_DIR}/pynq-fit.key"
        test -r "${PYNQ_FIT_KEY_DIR}/pynq-fit.crt" || \
            bbfatal "Missing ${PYNQ_FIT_KEY_DIR}/pynq-fit.crt"
        install -m 0600 "${PYNQ_FIT_KEY_DIR}/pynq-fit.key" "${B}/pynq-fit.key"
        install -m 0644 "${PYNQ_FIT_KEY_DIR}/pynq-fit.crt" "${B}/pynq-fit.crt"
    else
        openssl genpkey -algorithm RSA \
            -pkeyopt rsa_keygen_bits:2048 \
            -pkeyopt rsa_keygen_pubexp:65537 \
            -out "${B}/pynq-fit.key"
        chmod 0600 "${B}/pynq-fit.key"
        openssl req -batch -new -x509 \
            -key "${B}/pynq-fit.key" \
            -out "${B}/pynq-fit.crt" \
            -days 3650 \
            -subj "/CN=PYNQ-Z1 Local Build FIT Key/"
    fi

    printf '/dts-v1/;\n/ {\n};\n' | dtc -I dts -O dtb -o "${B}/pubkey.dtb"
    printf 'dummy' > "${B}/dummy.bin"
    printf '/dts-v1/;\n/ { model = "dummy"; };\n' | dtc -I dts -O dtb -o "${B}/dummy.dtb"
    cat > "${B}/probe.its" <<'ITS_EOF'
/dts-v1/;
/ {
    description = "Key extraction probe";
    #address-cells = <1>;
    images {
        kernel-0 {
            data = /incbin/("dummy.bin");
            type = "kernel";
            arch = "arm";
            os = "linux";
            compression = "none";
            load = <0x00080000>;
            entry = <0x00080000>;
            hash-0 { algo = "sha256"; };
        };
        fdt-0 {
            data = /incbin/("dummy.dtb");
            type = "flat_dt";
            arch = "arm";
            compression = "none";
            hash-0 { algo = "sha256"; };
        };
    };
    configurations {
        default = "conf-1";
        conf-1 {
            kernel = "kernel-0";
            fdt = "fdt-0";
            signature-0 {
                algo = "sha256,rsa2048";
                key-name-hint = "pynq-fit";
                sign-images = "fdt", "kernel";
            };
        };
    };
};
ITS_EOF
    (cd "${B}" && mkimage -f probe.its -K pubkey.dtb -k "${B}" -r probe.itb >/dev/null)
    test "$(fdtget "${B}/pubkey.dtb" /signature/key-pynq-fit required)" = "conf" || \
        bbfatal "Generated pubkey.dtb missing required = conf"
    dtc -I dtb -O dts "${B}/pubkey.dtb" | sed '/^\/dts-v1\/;/d' > "${B}/pubkey.dtsi"
}

do_install() {
    install -d -m 0700 "${D}${datadir}/pynq-fit-keys"
    install -m 0600 "${B}/pynq-fit.key" "${D}${datadir}/pynq-fit-keys/pynq-fit.key"
    install -m 0644 "${B}/pynq-fit.crt" "${D}${datadir}/pynq-fit-keys/pynq-fit.crt"
    install -m 0644 "${B}/pubkey.dtsi" "${D}${datadir}/pynq-fit-keys/pubkey.dtsi"
}
