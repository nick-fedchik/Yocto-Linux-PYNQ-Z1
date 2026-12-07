FILESEXTRAPATHS:prepend := "${THISDIR}/files:"

SRC_URI:append:class-native = "${@'' if 'pynqz1' in d.getVar('BBFILE_COLLECTIONS').split() else ' file://0001-cdo-load-cast-raw-data-to-char-pointer.patch'}"
