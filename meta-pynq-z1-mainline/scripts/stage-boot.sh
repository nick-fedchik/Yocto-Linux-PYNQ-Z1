#!/bin/sh
set -eu

if [ "$#" -ne 2 ]; then
    echo "Usage: $0 PUBLIC_BOOT_DIR DEPLOY_DIR_IMAGE" >&2
    exit 2
fi

boot_dir=$(cd "$1" && pwd)
deploy_dir=$(cd "$2" && pwd)
test -r "$deploy_dir/zImage"

(
    cd "$boot_dir"
    sha256sum -c <<'EOF'
b1c6a83331f60e1be6da1bc37cad023a1a7f7fe033c632a59dc73829b99325c8  BOOT.BIN
3b9b939dfab95e26e69855ab23fc84e6e2ab9431ab71998aece3db7f2a8c37cd  boot.scr
b4e9acf9b05066a8a215b05100fe87cd5c24433d64a6c97f4e4a4da0895263ea  image.ub
EOF
)

mkdir "$deploy_dir/pynq-mainline"
cd "$deploy_dir/pynq-mainline"
install -m 0644 "$boot_dir/BOOT.BIN" BOOT.BIN
install -m 0644 "$boot_dir/boot.scr" boot.scr
dumpimage -T flat_dt -p 1 -o system.dtb "$boot_dir/image.ub"
cp "$deploy_dir/zImage" zImage

cat > image.its <<'EOF'
/dts-v1/;
/ {
    description = "Experimental PYNQ-Z1 mainline kernel";
    #address-cells = <1>;
    images {
        kernel-0 {
            description = "Linux 7.3.7";
            data = /incbin/("zImage");
            type = "kernel";
            arch = "arm";
            os = "linux";
            compression = "none";
            load = <0x00080000>;
            entry = <0x00080000>;
            hash-0 { algo = "sha1"; };
        };
        fdt-0 {
            description = "PYNQ v3.1.1 device tree";
            data = /incbin/("system.dtb");
            type = "flat_dt";
            arch = "arm";
            compression = "none";
            hash-0 { algo = "sha1"; };
        };
    };
    configurations {
        default = "conf-1";
        conf-1 {
            kernel = "kernel-0";
            fdt = "fdt-0";
        };
    };
};
EOF
mkimage -f image.its image.ub
dumpimage -l image.ub
