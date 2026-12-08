#!/usr/bin/env python3
# SPDX-License-Identifier: MIT
"""Enable Bank 35 RIOB33 analog VAUX pass-transistors in OpenXC7 frames.

OpenXC7's precompiled xc7z020clg400 chipdb omits the XADC BEL, and
prjxray-db/zynq7 does not emit FASM bits for the Bank 35 RIOB33.IOB_PADOUT ->
RIOB_MONITOR_P/N analog CMOS transmission gates. Without those configuration
words in frames 0x000024a6 (+0x26) and 0x000024a7 (+0x27), external analog
inputs on PYNQ-Z1 Arduino A0..A5 remain open-circuited at the IOB pad ring.

This deterministic post-fasm2frames pass enables the analog input mode words on
the six PYNQ-Z1 Arduino VAUX differential pairs in Bank 35 (base 0x00002480):
  - A0 -> VAUX1  (E17/D18, RIOB33_X73Y143, word offset 87)
  - A1 -> VAUX9  (E18/E19, RIOB33_X73Y139, word offset 79)
  - A4 -> VAUX5  (J20/H20, RIOB33_X73Y115, word offset 30)
  - A5 -> VAUX13 (G19/G20, RIOB33_X73Y113, word offset 26)
  - A2 -> VAUX6  (K14/J14, RIOB33_X73Y109, word offset 18)
  - A3 -> VAUX15 (K16/J16, RIOB33_X73Y101, word offset  2)
"""

import sys

BANK35_VAUX_OFFSETS = (87, 79, 30, 26, 18, 2)
ANALOG_FRAME_WORDS = (
    (0x000024A6, (0x00004104, 0x00000000, 0x41000000, 0x00400000)),
    (0x000024A7, (0x00000200, 0x00000082, 0x00000000, 0x20820000)),
)


def main() -> int:
    if len(sys.argv) != 3:
        sys.stderr.write(f"Usage: {sys.argv[0]} INPUT.frames OUTPUT.frames\n")
        return 2

    in_path, out_path = sys.argv[1], sys.argv[2]
    frames: dict[int, list[int]] = {}
    with open(in_path, "r", encoding="utf-8") as f:
        for line in f:
            s = line.strip()
            if not s:
                continue
            fa_str, words_str = s.split(None, 1)
            fa = int(fa_str, 16)
            frames[fa] = [int(w, 16) for w in words_str.split(",")]

    for faddr, pat in ANALOG_FRAME_WORDS:
        if faddr not in frames:
            frames[faddr] = [0] * 101
        row = frames[faddr]
        for woff in BANK35_VAUX_OFFSETS:
            for i in range(4):
                row[woff + i] |= pat[i]

    with open(out_path, "w", encoding="utf-8") as out:
        for fa in sorted(frames):
            words_hex = ",".join(f"0x{w:08x}" for w in frames[fa])
            out.write(f"0x{fa:08x} {words_hex}\n")

    return 0


if __name__ == "__main__":
    sys.exit(main())
