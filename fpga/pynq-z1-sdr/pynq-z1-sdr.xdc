# SPDX-License-Identifier: MIT
# Digilent PYNQ-Z1 Rev.C XDC for OpenXC7 DIY SDR profile (pynq-z1-sdr.bin):
#   - ck_a[5:0] (Y11, Y12, W11, V11, T5, U10) and Bank 35 VAUX pairs
#     (E17/D18, E18/E19, K14/J14, K16/J16, J20/H20, G19/G20) intentionally
#     omitted so Arduino A0..A5 feed unshunted analog signals into PS-XADC.
#   - PMOD JA[7:0] and PMOD JB[7:0] freed for 12-bit 65 MSPS AD9226 bus.

# Slide switches SW0..SW1
set_property -dict {PACKAGE_PIN M20 IOSTANDARD LVCMOS33} [get_ports {sw[0]}]
set_property -dict {PACKAGE_PIN M19 IOSTANDARD LVCMOS33} [get_ports {sw[1]}]

# Push-buttons BTN0..BTN3
set_property -dict {PACKAGE_PIN D19 IOSTANDARD LVCMOS33} [get_ports {btns[0]}]
set_property -dict {PACKAGE_PIN D20 IOSTANDARD LVCMOS33} [get_ports {btns[1]}]
set_property -dict {PACKAGE_PIN L20 IOSTANDARD LVCMOS33} [get_ports {btns[2]}]
set_property -dict {PACKAGE_PIN L19 IOSTANDARD LVCMOS33} [get_ports {btns[3]}]

# User LEDs LD0..LD3
set_property -dict {PACKAGE_PIN R14 IOSTANDARD LVCMOS33} [get_ports {leds[0]}]
set_property -dict {PACKAGE_PIN P14 IOSTANDARD LVCMOS33} [get_ports {leds[1]}]
set_property -dict {PACKAGE_PIN N16 IOSTANDARD LVCMOS33} [get_ports {leds[2]}]
set_property -dict {PACKAGE_PIN M14 IOSTANDARD LVCMOS33} [get_ports {leds[3]}]

# ChipKIT / Arduino Shield: UART1 (D0=RX, D1=TX)
set_property -dict {PACKAGE_PIN T14 IOSTANDARD LVCMOS33 PULLUP TRUE} [get_ports ck_uart_rx]
set_property -dict {PACKAGE_PIN U12 IOSTANDARD LVCMOS33} [get_ports ck_uart_tx]

# ChipKIT / Arduino Shield: Digital D2..D13 -> EMIO GPIO[16..27]
set_property -dict {PACKAGE_PIN U13 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[0]}]
set_property -dict {PACKAGE_PIN V13 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[1]}]
set_property -dict {PACKAGE_PIN V15 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[2]}]
set_property -dict {PACKAGE_PIN T15 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[3]}]
set_property -dict {PACKAGE_PIN R16 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[4]}]
set_property -dict {PACKAGE_PIN U17 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[5]}]
set_property -dict {PACKAGE_PIN V17 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[6]}]
set_property -dict {PACKAGE_PIN V18 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[7]}]
set_property -dict {PACKAGE_PIN T16 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[8]}]
set_property -dict {PACKAGE_PIN R17 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[9]}]
set_property -dict {PACKAGE_PIN P18 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[10]}]
set_property -dict {PACKAGE_PIN N17 IOSTANDARD LVCMOS33} [get_ports {ck_io_low[11]}]

# ChipKIT inner header IO26..IO42 -> EMIO GPIO[34..50]
set_property -dict {PACKAGE_PIN U5  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[0]}]
set_property -dict {PACKAGE_PIN V5  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[1]}]
set_property -dict {PACKAGE_PIN V6  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[2]}]
set_property -dict {PACKAGE_PIN U7  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[3]}]
set_property -dict {PACKAGE_PIN V7  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[4]}]
set_property -dict {PACKAGE_PIN U8  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[5]}]
set_property -dict {PACKAGE_PIN V8  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[6]}]
set_property -dict {PACKAGE_PIN V10 IOSTANDARD LVCMOS33} [get_ports {ck_io_high[7]}]
set_property -dict {PACKAGE_PIN W10 IOSTANDARD LVCMOS33} [get_ports {ck_io_high[8]}]
set_property -dict {PACKAGE_PIN W6  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[9]}]
set_property -dict {PACKAGE_PIN Y6  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[10]}]
set_property -dict {PACKAGE_PIN Y7  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[11]}]
set_property -dict {PACKAGE_PIN W8  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[12]}]
set_property -dict {PACKAGE_PIN Y8  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[13]}]
set_property -dict {PACKAGE_PIN W9  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[14]}]
set_property -dict {PACKAGE_PIN Y9  IOSTANDARD LVCMOS33} [get_ports {ck_io_high[15]}]
set_property -dict {PACKAGE_PIN Y13 IOSTANDARD LVCMOS33} [get_ports {ck_io_high[16]}]

# CryptoAuth SDA -> EMIO GPIO[51]
set_property -dict {PACKAGE_PIN J15 IOSTANDARD LVCMOS33 PULLUP TRUE} [get_ports crypto_sda]

# ChipKIT / Arduino SPI0 header (synthesizer LO control)
set_property -dict {PACKAGE_PIN W15 IOSTANDARD LVCMOS33 PULLUP TRUE} [get_ports ck_miso]
set_property -dict {PACKAGE_PIN T12 IOSTANDARD LVCMOS33} [get_ports ck_mosi]
set_property -dict {PACKAGE_PIN H15 IOSTANDARD LVCMOS33} [get_ports ck_sck]
set_property -dict {PACKAGE_PIN F16 IOSTANDARD LVCMOS33 PULLUP TRUE} [get_ports ck_ss]

# ChipKIT / Arduino I2C0 (Si5351 synthesizer control) & HDMI TX DDC I2C1
set_property -dict {PACKAGE_PIN P16 IOSTANDARD LVCMOS33 PULLUP TRUE} [get_ports ck_scl]
set_property -dict {PACKAGE_PIN P15 IOSTANDARD LVCMOS33 PULLUP TRUE} [get_ports ck_sda]
set_property -dict {PACKAGE_PIN M17 IOSTANDARD LVCMOS33 PULLUP TRUE} [get_ports hdmi_tx_scl]
set_property -dict {PACKAGE_PIN M18 IOSTANDARD LVCMOS33 PULLUP TRUE} [get_ports hdmi_tx_sda]
