#!/bin/sh
set -eu

if [ "$#" -ne 2 ]; then
    echo "Usage: $0 REFERENCE_STAGE NEW_OUTPUT_DIR" >&2
    exit 2
fi

reference=$(cd "$1" && pwd -P)
output=$2
node=/axi/ethernet@e000b000
phy=$node/ethernet-phy@0
handle=7fffabcd

for file in system.dtb image.its zImage; do
    test -r "$reference/$file"
done
test "$(fdtget -t s "$reference/system.dtb" /aliases ethernet0)" = "$node"
test "$(fdtget -t x "$reference/system.dtb" "$node" '#address-cells')" = 1
test "$(fdtget -t x "$reference/system.dtb" "$node" '#size-cells')" = 0
if fdtget "$reference/system.dtb" "$node" phy-handle >/dev/null 2>&1 ||
   fdtget -p "$reference/system.dtb" "$phy" >/dev/null 2>&1; then
    echo "Reference already has a PHY handle or node; inspect it first" >&2
    exit 1
fi

mkdir -- "$output"
output=$(cd "$output" && pwd -P)
dtc -q -I dtb -O dts "$reference/system.dtb" > "$output/reference.dts"
if grep -Eq '(^|[[:space:]])(linux,)?phandle = <0x7fffabcd>;' "$output/reference.dts"; then
    echo "Chosen PHY phandle is already in use" >&2
    exit 1
fi
cp -- "$reference/system.dtb" "$output/system.dtb"
cp -- "$reference/image.its" "$output/image.its"
cp -- "$reference/zImage" "$output/zImage"

fdtput -c "$output/system.dtb" "$phy"
fdtput -t x "$output/system.dtb" "$phy" reg 0
fdtput -t x "$output/system.dtb" "$phy" phandle "$handle"
fdtput -t x "$output/system.dtb" "$node" phy-handle "$handle"
cd "$output"
mkimage -f image.its image.ub
echo "PHY address and handle:"
fdtget -t x system.dtb "$phy" reg
fdtget -t x system.dtb "$node" phy-handle
dumpimage -l image.ub
