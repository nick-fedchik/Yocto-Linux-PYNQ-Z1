#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Extract Xilinx 7-series .bit 'e' payload and 32-bit byte-swap for zynq-fpga."""

import hashlib
import struct
import sys


def extract_bit_e_payload(data: bytes) -> bytes:
    pos = 0
    hdr_len = struct.unpack_from(">H", data, pos)[0]
    pos += 2 + hdr_len
    pos += 2  # skip format version word (0x0001)
    while pos < len(data):
        key = chr(data[pos])
        pos += 1
        if key == "e":
            plen = struct.unpack_from(">I", data, pos)[0]
            pos += 4
            if pos + plen != len(data):
                raise ValueError(f"Unexpected trailing bytes: {len(data) - (pos + plen)}")
            return data[pos : pos + plen]
        flen = struct.unpack_from(">H", data, pos)[0]
        pos += 2 + flen
    raise ValueError("Missing 'e' bitstream payload field")


def main() -> int:
    if len(sys.argv) != 5:
        print(
            "Usage: bit2zynqbin.py INPUT.bit OUTPUT.bin EXPECTED_RAW_SHA256 EXPECTED_BIN_SHA256",
            file=sys.stderr,
        )
        return 2

    in_bit, out_bin, exp_raw, exp_bin = sys.argv[1:]
    with open(in_bit, "rb") as f:
        raw = extract_bit_e_payload(f.read())

    if len(raw) % 4 != 0:
        raise ValueError(f"Payload length {len(raw)} is not 32-bit word aligned")

    raw_sha = hashlib.sha256(raw).hexdigest()
    if exp_raw != "auto" and raw_sha != exp_raw:
        raise ValueError(f"Raw payload SHA-256 mismatch: {raw_sha} != {exp_raw}")

    swapped = bytearray(len(raw))
    swapped[0::4] = raw[3::4]
    swapped[1::4] = raw[2::4]
    swapped[2::4] = raw[1::4]
    swapped[3::4] = raw[0::4]

    if b"\x66\x55\x99\xaa" not in swapped[:128]:
        raise ValueError("Swapped sync word 66 55 99 aa not found in header window")

    bin_sha = hashlib.sha256(swapped).hexdigest()
    if exp_bin != "auto" and bin_sha != exp_bin:
        raise ValueError(f"Swapped .bin SHA-256 mismatch: {bin_sha} != {exp_bin}")

    with open(out_bin, "wb") as f:
        f.write(swapped)
    print(f"RAW_SHA256={raw_sha} BIN_SHA256={bin_sha}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
