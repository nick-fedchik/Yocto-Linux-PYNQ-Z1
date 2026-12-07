#!/bin/sh
set -eu

if [ "$#" -ne 4 ]; then
    echo "Usage: $0 KERNEL_SOURCE REFERENCE_STAGE NEW_OUTPUT_DIR MAC" >&2
    exit 2
fi

script_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
kernel=$(cd "$1" && pwd -P)
reference=$(cd "$2" && pwd -P)
output=$3
mac=$4

if [ "$(make -s -C "$kernel" kernelversion)" != "7.3.7" ]; then
    echo "Expected Linux 7.3.7 sources" >&2
    exit 1
fi
test -r "$reference/image.its"
test -r "$reference/zImage"
if ! grep -Fq 'description = "PYNQ v3.1.1 device tree";' "$reference/image.its"; then
    echo "Unexpected FIT description; inspect reference ITS before proceeding" >&2
    exit 1
fi

mkdir -- "$output"
output=$(cd "$output" && pwd -P)
mkdir "$output/input"
gcc -E -nostdinc -I "$kernel/arch/arm/boot/dts/xilinx" \
    -I "$kernel/include" -undef -D__DTS__ -x assembler-with-cpp \
    "$script_dir/zynq-pynq-z1-ps-draft.dts" -o "$output/input/system.dts"
dtc -I dts -O dtb -o "$output/input/system.dtb" "$output/input/system.dts"
sed 's/description = "PYNQ v3.1.1 device tree";/description = "Experimental PYNQ-Z1 source device tree";/' \
    "$reference/image.its" > "$output/input/image.its"
cp -- "$reference/zImage" "$output/input/zImage"
sh "$script_dir/stage-board-fit.sh" "$output/input" "$output/fit" "$mac"
