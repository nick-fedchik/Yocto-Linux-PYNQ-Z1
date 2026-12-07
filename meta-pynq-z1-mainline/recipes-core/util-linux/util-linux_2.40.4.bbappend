FILESEXTRAPATHS:prepend := "${THISDIR}/files:"

SRC_URI:append:class-native = "${@'' if 'pynqz1' in d.getVar('BBFILE_COLLECTIONS').split() else ' file://0001-lsfd-parenthesize-bsearch-key.patch'}"
