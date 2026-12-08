# Load optional per-board MAC and optional PL bitstream, then boot FIT.
# Keep relocated FDT below 0x0f000000 so reserved-memory 0x1c000000..0x1dffffff stays free.
setenv fdt_high 0x0f000000
setenv bootargs
setenv board_ethaddr
setenv pl_enable_axi
setenv pl_bit_loaded 0
if fatload mmc 0:1 0x03100000 uEnv.txt; then
    if env import -t -r 0x03100000 ${filesize} board_ethaddr pl_enable_axi; then
        if test -n "${board_ethaddr}"; then
            env set -f ethaddr "${board_ethaddr}"
        fi
    fi
fi
if fatload mmc 0:1 0x04000000 fpga.bit; then
    if fpga loadb 0 0x04000000 ${filesize}; then
        setenv pl_bit_loaded 1
    fi
fi
if test "${pl_enable_axi}" = "1" && test "${pl_bit_loaded}" = "1"; then
    if fatload mmc 0:1 0x10000000 image.ub; then
        bootm 0x10000000#conf-axi
    fi
else
    mw.l 0xf8000008 0xdf0d
    mw.l 0xf8000240 0xf
    mw.l 0xf8000900 0x0
    mw.l 0xf8000900 0xa
    mw.l 0xf8000004 0x767b
    if fatload mmc 0:1 0x10000000 image.ub; then
        bootm 0x10000000
    fi
fi
echo "PYNQ-Z1 SD boot failed"
