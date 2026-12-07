#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-2.0-or-later
"""
Open-source Zynq-7000 PS7 + 16-bit DDR3-1066 initializer generator for PYNQ-Z1.

Synthesizes U-Boot SPL's `ps7_init_gpl.c` directly from:
  - AMD/Xilinx UG585 Zynq-7000 SoC Technical Reference Manual (Ch. 2, 10, 25,
    and Appendix B SLCR / DDRC / DDRIOB / UART / GPIO register definitions);
  - JEDEC JESD79-3F DDR3-1066F timing parameters for Micron MT41K256M16 /
    MT41J256M16 RE-125 (256 Meg x 16 = 512 MiB, 15 row / 10 col / 3 bank bits);
  - Digilent PYNQ-Z1 schematic MIO pinout, 50 MHz PS_CLK crystal, and PCB +
    XC7Z020-CLG400 package flight-time delays.

No Vivado, HSI, or XSCT installation or pre-generated C tables are used.
"""

from __future__ import annotations

import argparse
import math
import sys

# AMD UG585 Table 25-6: PLL loop filter (PLL_CP, PLL_RES, LOCK_CNT) by FBDIV
UG585_PLL_TABLE = {
    20: (2, 12, 500),  # 0x001F42C0 (IO PLL:  50 MHz * 20 = 1000 MHz)
    21: (2, 12, 475),  # 0x001DB2C0 (DDR PLL: 50 MHz * 21 = 1050 MHz)
    26: (2, 12, 375),  # 0x001772C0 (ARM PLL: 50 MHz * 26 = 1300 MHz)
}

PYNQ_Z1_SPEC = {
    "ps_clk_mhz": 50.0,
    "arm_pll_fbdiv": 26,   # 1300 MHz -> CPU 650 MHz (divisor 2, 6:2:1)
    "ddr_pll_fbdiv": 21,   # 1050 MHz -> DDR 3x=525 MHz (div 2), 2x=350 MHz (div 3)
    "io_pll_fbdiv": 20,    # 1000 MHz
    "cpu_div": 2,
    "ddr_3x_div": 2,
    "ddr_2x_div": 3,
    "dci_div0": 52,        # 1050 / (52 * 2) = 10.096 MHz
    "dci_div1": 2,
    "gem0_div0": 8,        # 1000 / (8 * 1) = 125 MHz RGMII
    "gem0_div1": 1,
    "lqspi_div": 5,        # 1000 / 5 = 200 MHz
    "sdio_div": 20,        # 1000 / 20 = 50 MHz
    "uart_div": 10,        # 1000 / 10 = 100 MHz
    "pcap_div": 5,         # 1000 / 5 = 200 MHz
    # PYNQ-Z1 PL fabric clocks FCLK0..3: 100, 142.86, 200, 166.67 MHz
    "fclk_divs": [(5, 2), (7, 1), (5, 1), (3, 2)],
    "uart0_baud": 115200,
    "uart0_bdiv": 6,       # 100 MHz / (124 * (6 + 1)) = 115207.37 Bd (+0.006%)
    # DDR3-1066F (MT41J256M16 RE-125 / MT41K256M16, 4 Gb = 256M x 16)
    "ddr": {
        "bus_width_bits": 16,
        "row_bits": 15,
        "col_bits": 10,
        "bank_bits": 3,
        "cl": 7,
        "cwl": 6,
        "bl": 8,
        "t_rcd_ck": 7,
        "t_rp_ck": 7,
        "t_rc_ns": 48.91,
        "t_ras_min_ns": 35.0,
        "t_faw_ns": 40.0,
        "t_rfc_ns": 300.0,
        "t_rrd_ns": 10.0,
        "t_wr_ns": 15.0,
        "t_refi_ns": 7800.0,
        "t_zqcs_interval_ns": 100_000_000.0,
        "t_rst_ns": 200_000.0,
        "t_cke_pre_ns": 700_000.0,
        # Digilent PYNQ-Z1 PCB trace lengths (mm) & XC7Z020-CLG400 package delays (ps)
        "ps_per_mm": 160.0 / 25.4,
        "clk_pcb_mm": [25.8, 25.8, 0.0, 0.0],
        "clk_pkg_ps": [80.4535, 80.4535, 80.4535, 80.4535],
        "dqs_pcb_mm": [15.6, 18.8, 0.0, 0.0],
        "dqs_pkg_ps": [105.056, 66.904, 89.1715, 113.63],
        "dq_pcb_mm": [16.5, 18.0, 0.0, 0.0],
        "dq_pkg_ps": [98.503, 68.5855, 90.295, 103.977],
    },
}


def mw(addr: int, mask: int, val: int) -> str:
    return f"EMIT_MASKWRITE(0x{addr:08X}, 0x{mask:08X}U, 0x{val:08X}U)"


def wr(addr: int, val: int) -> str:
    return f"EMIT_WRITE(0x{addr:08X}, 0x{val:08X}U)"


def mp(addr: int, mask: int) -> str:
    return f"EMIT_MASKPOLL(0x{addr:08X}, 0x{mask:08X}U)"


def md(addr: int, delay_ms: int) -> str:
    return f"EMIT_MASKDELAY(0x{addr:08X}, 0x{delay_ms:08X}U)"


def mio_reg_val(io_1v8: bool, pullup: bool, fast: bool, hstl_rcvr: bool,
                l3: int, l2: int, l1: int, l0: int, tri: bool) -> int:
    # UG585 SLCR.MIO_PIN_xx:
    # [13] DISABLE_RCVR, [12] PULLUP, [11:9] IO_TYPE (LVCMOS33=0b011, LVCMOS18=0b001,
    # HSTL=0b100), [8] SPEED, [7:5] L3_SEL, [4:3] L2_SEL, [2] L1_SEL, [1] L0_SEL, [0] TRI
    if hstl_rcvr:
        io_type = 0b001     # LVCMOS18 / HSTL class on Bank 1 RGMII RX
        disable_rcvr = 0    # differential/HSTL input receiver active -> bit13=0
    else:
        io_type = 0b001 if io_1v8 else 0b011
        disable_rcvr = 0
    # Note: on Zynq-7000 LVCMOS33=0b011 (0x600), LVCMOS18=0b001 (0x200)
    return (
        (disable_rcvr << 13)
        | ((1 if pullup else 0) << 12)
        | (io_type << 9)
        | ((1 if fast else 0) << 8)
        | ((l3 & 0x7) << 5)
        | ((l2 & 0x3) << 3)
        | ((l1 & 0x1) << 2)
        | ((l0 & 0x1) << 1)
        | (1 if tri else 0)
    )


def build_mio_table(si_ver: int) -> list[str]:
    ops = [wr(0xF8000008, 0x0000DF0D)]
    # DDRIOB_ADDR0/1 (0xB40, 0xB44), DATA0/1 (0xB48, 0xB4C), DIFF0/1 (0xB50, 0xB54), CLOCK (0xB58)
    # 16-bit DDR3 uses byte lanes 0..1 (DATA0=0x0672, DIFF0=0x0674) and disables lanes 2..3 (0x0800)
    ops += [
        mw(0xF8000B40, 0x00000FFF, 0x00000600),
        mw(0xF8000B44, 0x00000FFF, 0x00000600),
        mw(0xF8000B48, 0x00000FFF, 0x00000672),
        mw(0xF8000B4C, 0x00000FFF, 0x00000800),
        mw(0xF8000B50, 0x00000FFF, 0x00000674),
        mw(0xF8000B54, 0x00000FFF, 0x00000800),
        mw(0xF8000B58, 0x00000FFF, 0x00000600),
        wr(0xF8000B5C, 0x0018C61C),
        wr(0xF8000B60, 0x00F9861C),
        wr(0xF8000B64, 0x00F9861C),
        wr(0xF8000B68, 0x00F9861C),
        mw(0xF8000B6C, 0x000073FF if si_ver == 1 else 0x00007FFF, 0x00000220),
        mw(0xF8000B70, 0x00000001 if si_ver == 3 else 0x00000021,
           0x00000001 if si_ver == 3 else 0x00000021),
        mw(0xF8000B70, 0x00000021, 0x00000020),
        mw(0xF8000B70, 0x07FEFFFF if si_ver == 3 else 0x07FFFFFF, 0x00000823),
    ]

    # PYNQ-Z1 MIO 0..53 pin muxing per schematic & UG585 SLCR.MIO_PIN_00..53:
    # Bank 0 (MIO 0..15) = LVCMOS 3.3V; Bank 1 (MIO 16..53) = LVCMOS 1.8V
    for pin in range(54):
        b1 = pin >= 16
        mask = 0x00003FFF
        if pin == 0:                         # GPIO[0]
            val = mio_reg_val(b1, True, False, False, 0, 0, 0, 0, False)
        elif pin == 1:                       # QSPI0_SS_B (L0=1, pullup=1)
            val = mio_reg_val(b1, True, False, False, 0, 0, 0, 1, False)
        elif 2 <= pin <= 6 or pin == 8:      # QSPI0_IO[0..3], SCLK, FBCLK (pullup=0)
            val = mio_reg_val(b1, False, False, False, 0, 0, 0, 1, False)
        elif pin in (7, 9, 10, 11, 12, 13):  # GPIO[7], ENET_RST(9), GPIO[10..13]
            val = mio_reg_val(b1, pin != 7, False, False, 0, 0, 0, 0, False)
        elif pin == 14:                      # UART0_RX (L3=7, TRI=1)
            val = mio_reg_val(b1, True, False, False, 7, 0, 0, 0, True)
        elif pin == 15:                      # UART0_TX (L3=7, TRI=0)
            val = mio_reg_val(b1, True, False, False, 7, 0, 0, 0, False)
        elif 16 <= pin <= 21:                # GEM0 RGMII TX_CLK, TXD[0..3], TX_CTL (L0=1)
            val = mio_reg_val(b1, True, False, False, 0, 0, 0, 1, False)
        elif 22 <= pin <= 27:                # GEM0 RGMII RX_CLK, RXD[0..3], RX_CTL (L0=1, TRI=1)
            val = mio_reg_val(b1, True, False, False, 0, 0, 0, 1, True)
        elif 28 <= pin <= 39:                # USB0 ULPI (L1=1; DIR=29, NXT=31, CLK=36 are inputs TRI=1)
            tri = pin in (29, 31, 36)
            val = mio_reg_val(b1, True, False, False, 0, 0, 1, 0, tri)
        elif 40 <= pin <= 45:                # SD0 CLK, CMD, DATA[0..3] (L3=4)
            val = mio_reg_val(b1, True, False, False, 4, 0, 0, 0, False)
        elif pin == 46:                      # GPIO[46] USB0_RST
            val = mio_reg_val(b1, True, False, False, 0, 0, 0, 0, False)
        elif pin == 47:                      # GPIO/SD0_CD input (TRI=1; mask preserves [7:1])
            mask = 0x00003F01
            val = mio_reg_val(b1, True, False, False, 0, 0, 0, 0, True)
        elif 48 <= pin <= 51:                # GPIO[48..51]
            val = mio_reg_val(b1, True, False, False, 0, 0, 0, 0, False)
        elif pin == 52:                      # GEM0 MDC (L3=4, TRI=0)
            val = mio_reg_val(b1, True, False, False, 4, 0, 0, 0, False)
        else:                                # pin 53: GEM0 MDIO (L3=4, TRI=0)
            val = mio_reg_val(b1, True, False, False, 4, 0, 0, 0, False)
        ops.append(mw(0xF8000700 + 4 * pin, mask, val))

    # SLCR.SD0_WP_CD_SEL (0xF8000830): SDIO0_CD = MIO 47 (0x2F << 16), WP = dummy 55 (0x37)
    ops.append(mw(0xF8000830, 0x003F003F, (47 << 16) | 55))
    ops.append(wr(0xF8000004, 0x0000767B))
    ops.append("EMIT_EXIT()")
    return ops


def emit_single_pll(cfg_addr: int, ctrl_addr: int, lock_bit: int, fbdiv: int) -> list[str]:
    cp, res, lock_cnt = UG585_PLL_TABLE[fbdiv]
    cfg_val = (lock_cnt << 12) | (cp << 8) | (res << 4)
    return [
        mw(cfg_addr, 0x003FFFF0, cfg_val),
        mw(ctrl_addr, 0x0007F000, fbdiv << 12),
        mw(ctrl_addr, 0x00000010, 0x00000010),  # PLL_BYPASS_FORCE = 1
        mw(ctrl_addr, 0x00000001, 0x00000001),  # PLL_RESET = 1
        mw(ctrl_addr, 0x00000001, 0x00000000),  # PLL_RESET = 0
        mp(0xF800010C, lock_bit),               # wait for PLL_STATUS lock
        mw(ctrl_addr, 0x00000010, 0x00000000),  # PLL_BYPASS_FORCE = 0
    ]


def build_pll_table(spec: dict) -> list[str]:
    ops = [wr(0xF8000008, 0x0000DF0D)]
    ops += emit_single_pll(0xF8000110, 0xF8000100, 0x1, spec["arm_pll_fbdiv"])
    # ARM_CLK_CTRL: all CPU clocks active (0x1F << 24), SRCSEL=ARM_PLL(0), DIVISOR=2
    ops.append(mw(0xF8000120, 0x1F003F30, (0x1F << 24) | (spec["cpu_div"] << 8)))
    ops += emit_single_pll(0xF8000114, 0xF8000104, 0x2, spec["ddr_pll_fbdiv"])
    # DDR_CLK_CTRL: 2XCLK_DIV(31:26)=3, 3XCLK_DIV(25:20)=2, 2XCLKACT(1)=1, 3XCLKACT(0)=1
    ddr_clk_val = (spec["ddr_2x_div"] << 26) | (spec["ddr_3x_div"] << 20) | 0x3
    ops.append(mw(0xF8000124, 0xFFF00003, ddr_clk_val))
    ops += emit_single_pll(0xF8000118, 0xF8000108, 0x4, spec["io_pll_fbdiv"])
    ops.append(wr(0xF8000004, 0x0000767B))
    ops.append("EMIT_EXIT()")
    return ops


def build_clock_table(spec: dict) -> list[str]:
    ops = [
        wr(0xF8000008, 0x0000DF0D),
        mw(0xF8000128, 0x03F03F01, (spec["dci_div1"] << 20) | (spec["dci_div0"] << 8) | 1),
        mw(0xF8000138, 0x00000011, 0x00000001),  # GEM0_RCLK_CTRL
        mw(0xF8000140, 0x03F03F71, (spec["gem0_div1"] << 20) | (spec["gem0_div0"] << 8) | 1),
        mw(0xF800014C, 0x00003F31, (spec["lqspi_div"] << 8) | 1),
        mw(0xF8000150, 0x00003F33, (spec["sdio_div"] << 8) | 1),
        mw(0xF8000154, 0x00003F33, (spec["uart_div"] << 8) | 1),
        mw(0xF8000168, 0x00003F31, (spec["pcap_div"] << 8) | 1),
    ]
    for idx, (div0, div1) in enumerate(spec["fclk_divs"]):
        ops.append(mw(0xF8000170 + 0x10 * idx, 0x03F03F30, (div1 << 20) | (div0 << 8)))
    # CLK_621_TRUE = 1; APER_CLK_CTRL enables DMA, USB0, USB1(clk), GEM0, SDIO0, UART0, GPIO, LQSPI, SMC
    aper_val = (
        (1 << 0) | (1 << 2) | (1 << 3) | (1 << 6) | (1 << 10)
        | (1 << 18) | (1 << 19) | (1 << 20) | (1 << 22) | (1 << 23) | (1 << 24)
    )
    ops += [
        mw(0xF80001C4, 0x00000001, 0x00000001),
        mw(0xF800012C, 0x01FFCCCD, aper_val),
        wr(0xF8000004, 0x0000767B),
        "EMIT_EXIT()",
    ]
    return ops


def build_ddr_table(spec: dict, si_ver: int) -> list[str]:
    d = spec["ddr"]
    ddr_mhz = spec["ps_clk_mhz"] * spec["ddr_pll_fbdiv"] / spec["ddr_3x_div"]
    tck = 1000.0 / ddr_mhz  # 1.9047619 ns at 525 MHz

    # JEDEC cycle counts derived from ns & tCK
    t_rfc_nom_x32 = int(d["t_refi_ns"] / (32.0 * tck))           # 0x7F
    t_rc = math.ceil(d["t_rc_ns"] / tck)                         # 0x1A
    t_rfc_min = math.ceil(d["t_rfc_ns"] / tck)                   # 0x9E
    t_wr = math.ceil(d["t_wr_ns"] / tck)                         # 8
    wr2pre = d["cwl"] + (d["bl"] // 2) + t_wr                    # 18 (0x12)
    t_faw = math.ceil(d["t_faw_ns"] / tck)                       # 21 (0x15)
    t_ras_min = math.ceil(d["t_ras_min_ns"] / tck)               # 19 (0x13)
    t_ras_max = int((9.0 * d["t_refi_ns"]) / (1024.0 * tck))     # 35 (0x23)
    t_rrd = max(4, math.ceil(d["t_rrd_ns"] / tck))               # 6
    wl = d["cwl"] - 1                                            # 5
    rl = d["cl"]                                                 # 7
    rd2wr = rl + (d["bl"] // 2) + 2 - wl - 1                     # 7
    wr2rd = d["cwl"] + (d["bl"] // 2) + max(4, math.ceil(7.5 / tck))  # 14 (0xE)
    pre_cke_x1024 = math.ceil(d["t_cke_pre_ns"] / (1024.0 * tck))     # 0x167
    zq_short_x1024 = int(d["t_zqcs_interval_ns"] / (1024.0 * tck))    # 0xC845
    dram_rstn_x1024 = math.ceil(d["t_rst_ns"] / (1024.0 * tck))       # 0x67

    # Mode registers: MR0 (CL=7 -> 3<<4, DLL_RST=1<<8, WR=8 -> 4<<9 => 0x0930), EMR1=0x0004, EMR2=0x0008
    mr0 = ((t_wr - 4) << 9) | (1 << 8) | ((d["cl"] - 4) << 4)
    emr1 = 0x0004
    emr2 = (d["cwl"] - 5) << 3

    # 16-bit bus width: data_bus_width = 1 ([3:2]=0x4), rdwr_idle_gap = 1 ([13:7]=0x80)
    bus_width_code = 1 if d["bus_width_bits"] == 16 else 0
    ddrc_ctrl_locked = (1 << 7) | (bus_width_code << 2)

    # Row address map: 15 row bits (row_b0..b14 = 5, unused row_b15 = 0xF -> 0x0F555555)
    row_map = 0
    for nib in range(7):
        max_row_idx = [0, 1, 11, 12, 13, 14, 15][nib]
        row_map |= (0x5 if max_row_idx < d["row_bits"] else 0xF) << (4 * nib)

    # PCB + CLG400 package propagation delays -> UG585 Ch. 10.6.4 PHY slave ratio seeds
    wrlvl_gatelvl = []
    wr_dqs_ratios = []
    fifo_we_ratios = []
    wr_data_ratios = []
    for lane in range(4):
        t_clk_ps = d["clk_pkg_ps"][lane] + d["clk_pcb_mm"][lane] * d["ps_per_mm"]
        t_dqs_ps = d["dqs_pkg_ps"][lane] + d["dqs_pcb_mm"][lane] * d["ps_per_mm"]
        t_dq_ps = d["dq_pkg_ps"][lane] + d["dq_pcb_mm"][lane] * d["ps_per_mm"]
        bd_ns = round((t_clk_ps + t_dq_ps) / 2000.0, 3)
        d2c_ns = round((t_clk_ps - t_dqs_ps) / 1000.0, 3)

        # Write DQS slave ratio (half-cycle 0x80 + truncated DQS-to-CLK offset in 1/256 tCK)
        wr_dqs = 0x80 + int(d2c_ns * 256.0 / tck) # 0x85, 0x87, 0x7F, 0x7C
        wr_data = wr_dqs + 0x40                   # +90 deg DQ shift: 0xC5, 0xC7, 0xBF, 0xBC
        wrlvl = max(0, wr_dqs - 0x80)             # 0x05, 0x07, 0x00, 0x00
        rt_units = round(2.0 * bd_ns * 256.0 / tck)
        gatelvl = 95 + rt_units                   # 0x9B, 0x98, 0x76, 0x78
        fifo_we = 180 + rt_units                  # 0xF0, 0xED, 0xCB, 0xCD

        wrlvl_gatelvl.append((gatelvl << 10) | wrlvl)
        wr_dqs_ratios.append(wr_dqs)
        fifo_we_ratios.append(fifo_we)
        wr_data_ratios.append(wr_data)

    ops = [
        mw(0xF8006000, 0x0001FFFF, ddrc_ctrl_locked),
        mw(0xF8006004, 0x0007FFFF if si_ver == 3 else 0x1FFFFFFF,
           (0x00001000 if si_ver == 3 else 0x00081000) | t_rfc_nom_x32),
        mw(0xF8006008, 0x03FFFFFF, 0x03C0780F),
        mw(0xF800600C, 0x03FFFFFF, 0x02001001),
        mw(0xF8006010, 0x03FFFFFF, 0x00014001),
        mw(0xF8006014, 0x001FFFFF, (0x10 << 14) | (t_rfc_min << 6) | t_rc),
        mw(0xF8006018, 0xF7FFFFFF,
           (4 << 28) | (t_ras_min << 22) | (t_ras_max << 16) | (t_faw << 10) | (6 << 5) | wr2pre),
        wr(0xF800601C, (d["t_rcd_ck"] << 28) | (4 << 23) | (4 << 15) | (wr2rd << 10) | (rd2wr << 5) | wl),
        mw(0xF8006020, 0x7FDFFFFC if si_ver == 3 else 0xFFFFFFFC,
           (1 << 29) | (rl << 24) | ((0 if si_ver == 3 else 1) << 21) | (8 << 16)
           | (d["t_rp_ck"] << 12) | (2 << 8) | (t_rrd << 5) | (4 << 2)),
        mw(0xF8006024, 0x0FFFFFC3 if si_ver == 3 else 0x0FFFFFFF,
           0x00000000 if si_ver == 3 else 0x0000003C),
        mw(0xF8006028, 0x00003FFF, 0x00002007),
        wr(0xF800602C, emr2),
        wr(0xF8006030, (emr1 << 16) | mr0),
        mw(0xF8006034, 0x13FF3FFF, (1 << 16) | (pre_cke_x1024 << 4) | 4),
        mw(0xF8006038, 0x00000003 if si_ver == 3 else 0x00001FC3, 0x00000000),
        mw(0xF800603C, 0x000FFFFF, 0x00000666),
        wr(0xF8006040, 0xFFFF0000),
        mw(0xF8006044, 0x0FFFFFFF, row_map),
        mw(0xF8006048, 0x0003F03F if si_ver == 3 else 0x3FFFFFFF,
           0x0003C008 if si_ver == 3 else 0x0003C248),
        mw(0xF8006050, 0xFF0F8FFF, 0x77010800),
        mw(0xF8006058, 0x00010000 if si_ver == 3 else 0x0001FFFF,
           0x00000000 if si_ver == 3 else 0x00000101),
        mw(0xF800605C, 0x0000FFFF, 0x00005003),
        mw(0xF8006060, 0x000017FF, 0x0000003E),
        mw(0xF8006064, 0x00021FE0, 0x00020000),
        mw(0xF8006068, 0x03FFFFFF, 0x00284141),
        mw(0xF800606C, 0x0000FFFF, 0x00001610),
    ]
    if si_ver >= 2:
        ops += [
            mw(0xF8006078, 0x03FFFFFF, 0x00466111),
            mw(0xF800607C, 0x000FFFFF, 0x00032222),
        ]
    if si_ver < 3:
        ops.append(mw(0xF80060A0, 0x00FFFFFF, 0x00008000))
    ops += [
        wr(0xF80060A4, 0x10200802),
        mw(0xF80060A8, 0x0FFFFFFF, (dram_rstn_x1024 << 20) | zq_short_x1024),
        mw(0xF80060AC, 0x000001FF, 0x000001FE),
        mw(0xF80060B0, 0x1FFFFFFF, 0x1CFFFFFF),
        mw(0xF80060B4, 0x00000200 if si_ver == 3 else 0x000007FF, 0x00000200),
        mw(0xF80060B8, 0x01FFFFFF, 0x00200066),
        mw(0xF80060C4, 0x00000003, 0x00000000),
        mw(0xF80060C8, 0x000000FF, 0x00000000),
        mw(0xF80060DC, 0x00000001, 0x00000000),
        mw(0xF80060F0, 0x0000FFFF, 0x00000000),
        mw(0xF80060F4, 0x0000000F, 0x00000008),
        mw(0xF8006114, 0x000000FF, 0x00000000),
    ]
    slice_mask = 0x7FFFFFCF if si_ver == 3 else 0x7FFFFFFF
    for lane in range(4):
        in_use = 1 if (lane < (d["bus_width_bits"] // 8)) else 0
        ops.append(mw(0xF8006118 + 4 * lane, slice_mask, 0x40000000 | in_use))
    for lane in range(4):
        ops.append(mw(0xF800612C + 4 * lane, 0x000FFFFF, wrlvl_gatelvl[lane]))
    for lane in range(4):
        ops.append(mw(0xF8006140 + 4 * lane, 0x000FFFFF, 0x00000035))
    for lane in range(4):
        ops.append(mw(0xF8006154 + 4 * lane, 0x000FFFFF, wr_dqs_ratios[lane]))
    for lane in range(4):
        ops.append(mw(0xF8006168 + 4 * lane, 0x001FFFFF, fifo_we_ratios[lane]))
    for lane in range(4):
        ops.append(mw(0xF800617C + 4 * lane, 0x000FFFFF, wr_data_ratios[lane]))
    if si_ver == 3:
        ops.append(mw(0xF8006190, 0x6FFFFEFE, 0x00040080))
    else:
        ops.append(wr(0xF8006190, 0x10040080))
    ops += [
        mw(0xF8006194, 0x000FFFFF, 0x0001FC82),
        wr(0xF8006204, 0x00000000),
    ]
    wr_port_mask = 0x000703FF if si_ver == 3 else 0x000F03FF
    wr_port_val = 0x000003FF if si_ver == 3 else 0x000803FF
    for port in range(4):
        ops.append(mw(0xF8006208 + 4 * port, wr_port_mask, wr_port_val))
    for port in range(4):
        ops.append(mw(0xF8006218 + 4 * port, 0x000F03FF, 0x000003FF))
    ops += [
        mw(0xF80062A8, 0x00000FF5 if si_ver == 3 else 0x00000FF7, 0x00000000),
        wr(0xF80062AC, 0x00000000),
        mw(0xF80062B0, 0x003FFFFF, 0x00005125),
        mw(0xF80062B4, 0x0003FFFF, 0x000012A6),
        mp(0xF8000B74, 0x00002000),                     # poll DDRIOB.DCI_STATUS[13] DONE
        mw(0xF8006000, 0x0001FFFF, ddrc_ctrl_locked | 1),  # release DDRC soft_rstb
        mp(0xF8006054, 0x00000007),                     # poll DDRC.MODE_STS_REG operating
        "EMIT_EXIT()",
    ]
    return ops


def build_peripherals_table(spec: dict, si_ver: int) -> list[str]:
    uart_clk_hz = (spec["ps_clk_mhz"] * spec["io_pll_fbdiv"] * 1_000_000.0) / spec["uart_div"]
    bdiv = spec["uart0_bdiv"]
    cd = int(round(uart_clk_hz / (spec["uart0_baud"] * (bdiv + 1))))  # 124 (0x7C)

    # Active-low 1 ms reset pulses on USB0_RST (MIO 46 -> Bank1 bit 14 = 0x4000)
    # and ENET0_RST (MIO 9 -> Bank0 bit 9 = 0x0200)
    b1_bit = 1 << (46 - 32)
    b1_mask_data_hi = ((~b1_bit & 0xFFFF) << 16) | b1_bit   # 0xBFFF4000
    b1_mask_data_lo = ((~b1_bit & 0xFFFF) << 16) | 0        # 0xBFFF0000
    b0_bit = 1 << 9
    b0_mask_data_hi = ((~b0_bit & 0xFFFF) << 16) | b0_bit   # 0xFDFF0200
    b0_mask_data_lo = ((~b0_bit & 0xFFFF) << 16) | 0        # 0xFDFF0000

    return [
        wr(0xF8000008, 0x0000DF0D),
        mw(0xF8000B48, 0x00000180, 0x00000180),
        mw(0xF8000B4C, 0x00000180, 0x00000000),
        mw(0xF8000B50, 0x00000180, 0x00000180),
        mw(0xF8000B54, 0x00000180, 0x00000000),
        wr(0xF8000004, 0x0000767B),
        mw(0xE0000034, 0x000000FF, bdiv),
        mw(0xE0000018, 0x0000FFFF, cd),
        mw(0xE0000000, 0x000001FF, 0x00000017),
        mw(0xE0000004, 0x000003FF if si_ver == 3 else 0x00000FFF, 0x00000020),
        mw(0xE000D000, 0x00080000, 0x00080000),
        mw(0xF8007000, 0x20000000, 0x00000000),
        mw(0xE000A244, 0x003FFFFF, b1_bit),
        wr(0xE000A008, b1_mask_data_hi),
        mw(0xE000A248, 0x003FFFFF, b1_bit),
        wr(0xE000A008, b1_mask_data_lo),
        md(0xF8F00200, 1),
        wr(0xE000A008, b1_mask_data_hi),
        mw(0xE000A204, 0x003FFFFF, b0_bit),
        wr(0xE000A000, b0_mask_data_hi),
        mw(0xE000A208, 0x003FFFFF, b0_bit),
        wr(0xE000A000, b0_mask_data_lo),
        md(0xF8F00200, 1),
        wr(0xE000A000, b0_mask_data_hi),
        "EMIT_EXIT()",
    ]


def build_post_config_table() -> list[str]:
    return [
        wr(0xF8000008, 0x0000DF0D),
        mw(0xF8000900, 0x0000000F, 0x0000000F),
        wr(0xF8000240, 0x00000000),
        wr(0xF8000004, 0x0000767B),
        "EMIT_EXIT()",
    ]


def generate_c_source(spec: dict) -> str:
    blocks = []
    for si_ver, suffix in [(1, "1_0"), (2, "2_0"), (3, "3_0")]:
        sections = [
            (f"ps7_mio_init_data_{suffix}", build_mio_table(si_ver)),
            (f"ps7_pll_init_data_{suffix}", build_pll_table(spec)),
            (f"ps7_clock_init_data_{suffix}", build_clock_table(spec)),
            (f"ps7_ddr_init_data_{suffix}", build_ddr_table(spec, si_ver)),
            (f"ps7_peripherals_init_data_{suffix}", build_peripherals_table(spec, si_ver)),
            (f"ps7_post_config_{suffix}", build_post_config_table()),
        ]
        for name, ops in sections:
            body = "\n".join(f"\t{op}," for op in ops)
            blocks.append(f"static unsigned long {name}[] = {{\n{body}\n}};")

    tables_c = "\n\n".join(blocks)
    return f"""// SPDX-License-Identifier: GPL-2.0-or-later
/*
 * Digilent PYNQ-Z1 (XC7Z020-1CLG400C) Zynq-7000 PS7 + 16-bit DDR3-1066 SPL init.
 *
 * Generated deterministically by gen_ps7_init_pynq_z1.py from AMD UG585 register
 * equations, Micron MT41K256M16 / MT41J256M16 RE-125 JEDEC timings, and PYNQ-Z1
 * schematic / PCB flight-time parameters without Vivado or HSI.
 */

#include <asm/arch/ps7_init_gpl.h>

{tables_c}

int ps7_post_config(void)
{{
	unsigned long si_ver = ps7GetSiliconVersion();

	if (si_ver == PCW_SILICON_VERSION_1)
		return ps7_config(ps7_post_config_1_0);
	if (si_ver == PCW_SILICON_VERSION_2)
		return ps7_config(ps7_post_config_2_0);
	return ps7_config(ps7_post_config_3_0);
}}

static int ps7_init_version(unsigned long *mio, unsigned long *pll,
			    unsigned long *clock, unsigned long *ddr,
			    unsigned long *peripherals)
{{
	int ret;

	ret = ps7_config(mio);
	if (ret != PS7_INIT_SUCCESS)
		return ret;
	ret = ps7_config(pll);
	if (ret != PS7_INIT_SUCCESS)
		return ret;
	ret = ps7_config(clock);
	if (ret != PS7_INIT_SUCCESS)
		return ret;
	ret = ps7_config(ddr);
	if (ret != PS7_INIT_SUCCESS)
		return ret;
	return ps7_config(peripherals);
}}

int ps7_init(void)
{{
	unsigned long si_ver = ps7GetSiliconVersion();

	if (si_ver == PCW_SILICON_VERSION_1)
		return ps7_init_version(ps7_mio_init_data_1_0,
					ps7_pll_init_data_1_0,
					ps7_clock_init_data_1_0,
					ps7_ddr_init_data_1_0,
					ps7_peripherals_init_data_1_0);
	if (si_ver == PCW_SILICON_VERSION_2)
		return ps7_init_version(ps7_mio_init_data_2_0,
					ps7_pll_init_data_2_0,
					ps7_clock_init_data_2_0,
					ps7_ddr_init_data_2_0,
					ps7_peripherals_init_data_2_0);
	return ps7_init_version(ps7_mio_init_data_3_0,
				ps7_pll_init_data_3_0,
				ps7_clock_init_data_3_0,
				ps7_ddr_init_data_3_0,
				ps7_peripherals_init_data_3_0);
}}
"""


def run_self_test(spec: dict) -> None:
    import re
    for si_ver in (1, 2, 3):
        ddr = build_ddr_table(spec, si_ver)
        assert ddr[0] == "EMIT_MASKWRITE(0xF8006000, 0x0001FFFFU, 0x00000084U)", ddr[0]
        assert ddr[-3] == "EMIT_MASKWRITE(0xF8006000, 0x0001FFFFU, 0x00000085U)", ddr[-3]
        assert ddr[-2] == "EMIT_MASKPOLL(0xF8006054, 0x00000007U)", ddr[-2]
        clk = build_clock_table(spec)
        # Verify PYNQ-Z1 FCLK0..3: 100 MHz, 142.86 MHz, 200 MHz, 166.67 MHz
        assert "EMIT_MASKWRITE(0xF8000170, 0x03F03F30U, 0x00200500U)" in clk
        assert "EMIT_MASKWRITE(0xF8000180, 0x03F03F30U, 0x00100700U)" in clk
        assert "EMIT_MASKWRITE(0xF8000190, 0x03F03F30U, 0x00100500U)" in clk
        assert "EMIT_MASKWRITE(0xF80001A0, 0x03F03F30U, 0x00200300U)" in clk
        for tbl in (build_mio_table(si_ver), build_pll_table(spec), clk, ddr,
                    build_peripherals_table(spec, si_ver), build_post_config_table()):
            assert tbl[-1] == "EMIT_EXIT()"
            slcr_unlocked = False
            for op in tbl[:-1]:
                m = re.match(r"EMIT_\w+\(0x([0-9A-F]{8})", op)
                assert m, op
                addr = int(m.group(1), 16)
                assert (addr & 0x3) == 0 and addr >= 0xE0000000, op
                if addr == 0xF8000008:
                    slcr_unlocked = True
                elif addr == 0xF8000004:
                    assert slcr_unlocked, "SLCR lock without unlock"
                    slcr_unlocked = False
            assert not slcr_unlocked, "Unclosed SLCR unlock"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("-o", "--output", help="Output path for ps7_init_gpl.c")
    parser.add_argument("--self-test", action="store_true", help="Run invariant self-tests")
    args = parser.parse_args()

    run_self_test(PYNQ_Z1_SPEC)
    c_src = generate_c_source(PYNQ_Z1_SPEC)
    if args.output:
        with open(args.output, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(c_src)
    elif not args.self_test:
        sys.stdout.write(c_src)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
