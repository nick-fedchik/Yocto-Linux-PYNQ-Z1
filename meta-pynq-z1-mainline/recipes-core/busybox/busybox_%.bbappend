FILESEXTRAPATHS:prepend := "${THISDIR}/files:"

SRC_URI:append:class-target:pynq-z1 = " file://pynq-ntpd.cfg"
