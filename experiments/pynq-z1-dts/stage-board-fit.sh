#!/bin/sh
set -eu

if [ "$#" -ne 3 ]; then
    echo "Usage: $0 REFERENCE_STAGE NEW_OUTPUT_DIR MAC" >&2
    exit 2
fi

reference=$(cd "$1" && pwd -P)
output=$2
mac=$3

if ! printf '%s\n' "$mac" | grep -Eq '^([[:xdigit:]]{2}:){5}[[:xdigit:]]{2}$'; then
    echo "Expected a six-octet colon-separated MAC address" >&2
    exit 2
fi
first=$(printf '%s' "$mac" | cut -c 2 | tr 'A-F' 'a-f')
case "$first" in
    0|2|4|6|8|a|c|e) ;;
    *) echo "MAC must be unicast" >&2; exit 2 ;;
esac
if [ "$mac" = "00:00:00:00:00:00" ]; then
    echo "MAC must not be all zero" >&2
    exit 2
fi

for file in system.dtb image.its zImage; do
    test -r "$reference/$file"
done
node=$(fdtget -t s "$reference/system.dtb" /aliases ethernet0)
if [ "$node" != "/axi/ethernet@e000b000" ]; then
    echo "Unexpected ethernet0 alias: $node" >&2
    exit 1
fi
if fdtget "$reference/system.dtb" "$node" mac-address >/dev/null 2>&1; then
    echo "Reference DTB has mac-address; inspect its precedence before proceeding" >&2
    exit 1
fi

mkdir -- "$output"
output=$(cd "$output" && pwd -P)
cp -- "$reference/system.dtb" "$output/system.dtb"
cp -- "$reference/image.its" "$output/image.its"
cp -- "$reference/zImage" "$output/zImage"

set -f
old_ifs=$IFS
IFS=:
set -- $mac
IFS=$old_ifs
fdtput -t bx "$output/system.dtb" "$node" local-mac-address "$@"
cd "$output"
mkimage -f image.its image.ub
echo "MAC in staged DTB:"
fdtget -t bx system.dtb "$node" local-mac-address
dumpimage -l image.ub
