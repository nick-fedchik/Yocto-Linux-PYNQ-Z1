require recipes-core/images/pynq-z1-mainline-image.bb

SUMMARY = "Hardened PYNQ-Z1 image without debug-tweaks, with custom SPL, DT overlays and sysctl policy"

IMAGE_FEATURES:remove = "debug-tweaks empty-root-password allow-empty-password allow-root-login serial-autologin-root post-install-logging"

IMAGE_INSTALL:append = " \
    pynq-axi-check-sysfs pynq-axi-led pynq-z1-axi-led-fpga \
    pynq-sdr-ring pynq-z1-sdr-fpga pynq-z1-linux-dtb pynq-hardening \
    pynq-ab-update sudo memtester \
    libiio libiio-iiod libiio-tests linuxptp libgpiod-tools \
    i2c-tools spidev-test ethtool rt-tests \
"

IMAGE_FSTYPES += "wic"
IMAGE_BOOT_FILES = "pynq-z1-spl-release/boot.bin;BOOT.BIN \
    pynq-z1-spl-release/u-boot.img;u-boot.img \
    pynq-z1-fit-signed/image.ub;image.ub"
do_image_wic[depends] += "pynq-u-boot-spl-release:do_deploy \
    pynq-z1-fit-signed:do_deploy"
do_image_wic[file-checksums] = ""

inherit extrausers

EXTRA_USERS_PARAMS = "\
    groupadd -g 1000 pynq; \
    useradd -u 1000 -g 1000 -m -s /bin/sh -p '*' pynq; \
    usermod -p '*' root; \
"

PYNQ_RELEASE_SSH_PUBKEY_FILE ?= ""
do_rootfs[file-checksums] += "${@'${PYNQ_RELEASE_SSH_PUBKEY_FILE}:True' if d.getVar('PYNQ_RELEASE_SSH_PUBKEY_FILE') else ''}"

pynq_configure_release_security() {
    printf '# Disallow root and password logins; allow SSH public-key auth only\nDROPBEAR_EXTRA_ARGS="-w -s -g"\n' \
        > "${IMAGE_ROOTFS}${sysconfdir}/default/dropbear"
    chmod 0700 "${IMAGE_ROOTFS}/home/pynq"

    if [ -n "${PYNQ_RELEASE_SSH_PUBKEY_FILE}" ]; then
        test -r "${PYNQ_RELEASE_SSH_PUBKEY_FILE}" || \
            bbfatal "Unreadable PYNQ_RELEASE_SSH_PUBKEY_FILE: ${PYNQ_RELEASE_SSH_PUBKEY_FILE}"
        op_ids=$(awk -F: '$1 == "pynq" { print $3 ":" $4 }' "${IMAGE_ROOTFS}${sysconfdir}/passwd")
        test -n "$op_ids" || bbfatal "Missing pynq user in /etc/passwd"
        install -d -m 0700 "${IMAGE_ROOTFS}/home/pynq/.ssh"
        install -m 0600 "${PYNQ_RELEASE_SSH_PUBKEY_FILE}" \
            "${IMAGE_ROOTFS}/home/pynq/.ssh/authorized_keys"
        chown -R "$op_ids" "${IMAGE_ROOTFS}/home/pynq/.ssh"
    fi

    if grep -qE '^[^:]*::' "${IMAGE_ROOTFS}${sysconfdir}/passwd"; then
        bbfatal "Empty password field found in /etc/passwd"
    fi
    if [ -e "${IMAGE_ROOTFS}${sysconfdir}/shadow" ]; then
        if grep -qE '^[^:]*::' "${IMAGE_ROOTFS}${sysconfdir}/shadow"; then
            bbfatal "Empty password field found in /etc/shadow"
        fi
        grep -q '^root:\*:' "${IMAGE_ROOTFS}${sysconfdir}/shadow" || \
            bbfatal "root password is not locked with '*' in /etc/shadow"
        grep -q '^pynq:\*:' "${IMAGE_ROOTFS}${sysconfdir}/shadow" || \
            bbfatal "pynq password is not locked with '*' in /etc/shadow"
    fi
    grep -qx 'DROPBEAR_EXTRA_ARGS="-w -s -g"' "${IMAGE_ROOTFS}${sysconfdir}/default/dropbear" || \
        bbfatal "Unexpected /etc/default/dropbear configuration"
    test ! -e "${IMAGE_ROOTFS}${bindir}/pynq-axi-check" || \
        bbfatal "/dev/mem bench tool pynq-axi-check must not be in release image"
    test -x "${IMAGE_ROOTFS}${bindir}/pynq-axi-sysfs-check" || \
        bbfatal "Missing pynq-axi-sysfs-check in release image"
    test -x "${IMAGE_ROOTFS}${bindir}/pynq-sdr-check" || \
        bbfatal "Missing pynq-sdr-check in release image"
    if find "${IMAGE_ROOTFS}${bindir}" "${IMAGE_ROOTFS}${libdir}" -maxdepth 2 -name 'python3*' 2>/dev/null | grep -q .; then
        bbfatal "python3 must not be present in release SDR rootfs"
    fi
}

ROOTFS_POSTPROCESS_COMMAND:append = "; pynq_configure_release_security;"
