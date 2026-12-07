# Monochromatic LEDs, Slide Switches, and Pushbuttons
set_property -dict { PACKAGE_PIN R14 IOSTANDARD LVCMOS33 } [get_ports {leds[0]}]
set_property -dict { PACKAGE_PIN P14 IOSTANDARD LVCMOS33 } [get_ports {leds[1]}]
set_property -dict { PACKAGE_PIN N16 IOSTANDARD LVCMOS33 } [get_ports {leds[2]}]
set_property -dict { PACKAGE_PIN M14 IOSTANDARD LVCMOS33 } [get_ports {leds[3]}]
set_property -dict { PACKAGE_PIN M20 IOSTANDARD LVCMOS33 } [get_ports {sw[0]}]
set_property -dict { PACKAGE_PIN M19 IOSTANDARD LVCMOS33 } [get_ports {sw[1]}]
set_property -dict { PACKAGE_PIN D19 IOSTANDARD LVCMOS33 } [get_ports {btns[0]}]
set_property -dict { PACKAGE_PIN D20 IOSTANDARD LVCMOS33 } [get_ports {btns[1]}]
set_property -dict { PACKAGE_PIN L20 IOSTANDARD LVCMOS33 } [get_ports {btns[2]}]
set_property -dict { PACKAGE_PIN L19 IOSTANDARD LVCMOS33 } [get_ports {btns[3]}]

# Tri-color RGB LEDs LD4 (B,G,R) and LD5 (B,G,R)
set_property -dict { PACKAGE_PIN L15 IOSTANDARD LVCMOS33 } [get_ports {rgb_leds[0]}]
set_property -dict { PACKAGE_PIN G17 IOSTANDARD LVCMOS33 } [get_ports {rgb_leds[1]}]
set_property -dict { PACKAGE_PIN N15 IOSTANDARD LVCMOS33 } [get_ports {rgb_leds[2]}]
set_property -dict { PACKAGE_PIN G14 IOSTANDARD LVCMOS33 } [get_ports {rgb_leds[3]}]
set_property -dict { PACKAGE_PIN L14 IOSTANDARD LVCMOS33 } [get_ports {rgb_leds[4]}]
set_property -dict { PACKAGE_PIN M15 IOSTANDARD LVCMOS33 } [get_ports {rgb_leds[5]}]

# Mono Audio Out & Onboard PDM MEMS Microphone
set_property -dict { PACKAGE_PIN R18 IOSTANDARD LVCMOS33 } [get_ports {aud_pwm}]
set_property -dict { PACKAGE_PIN T17 IOSTANDARD LVCMOS33 } [get_ports {aud_sd}]
set_property -dict { PACKAGE_PIN F17 IOSTANDARD LVCMOS33 } [get_ports {m_clk}]
set_property -dict { PACKAGE_PIN G18 IOSTANDARD LVCMOS33 } [get_ports {m_data}]

# PMOD JA (EMIO GPIO 0..7 -> Linux GPIO 54..61)
set_property -dict { PACKAGE_PIN Y18 IOSTANDARD LVCMOS33 } [get_ports {ja[0]}]
set_property -dict { PACKAGE_PIN Y19 IOSTANDARD LVCMOS33 } [get_ports {ja[1]}]
set_property -dict { PACKAGE_PIN Y16 IOSTANDARD LVCMOS33 } [get_ports {ja[2]}]
set_property -dict { PACKAGE_PIN Y17 IOSTANDARD LVCMOS33 } [get_ports {ja[3]}]
set_property -dict { PACKAGE_PIN U18 IOSTANDARD LVCMOS33 } [get_ports {ja[4]}]
set_property -dict { PACKAGE_PIN U19 IOSTANDARD LVCMOS33 } [get_ports {ja[5]}]
set_property -dict { PACKAGE_PIN W18 IOSTANDARD LVCMOS33 } [get_ports {ja[6]}]
set_property -dict { PACKAGE_PIN W19 IOSTANDARD LVCMOS33 } [get_ports {ja[7]}]

# PMOD JB (EMIO GPIO 8..15 -> Linux GPIO 62..69)
set_property -dict { PACKAGE_PIN W14 IOSTANDARD LVCMOS33 } [get_ports {jb[0]}]
set_property -dict { PACKAGE_PIN Y14 IOSTANDARD LVCMOS33 } [get_ports {jb[1]}]
set_property -dict { PACKAGE_PIN T11 IOSTANDARD LVCMOS33 } [get_ports {jb[2]}]
set_property -dict { PACKAGE_PIN T10 IOSTANDARD LVCMOS33 } [get_ports {jb[3]}]
set_property -dict { PACKAGE_PIN V16 IOSTANDARD LVCMOS33 } [get_ports {jb[4]}]
set_property -dict { PACKAGE_PIN W16 IOSTANDARD LVCMOS33 } [get_ports {jb[5]}]
set_property -dict { PACKAGE_PIN V12 IOSTANDARD LVCMOS33 } [get_ports {jb[6]}]
set_property -dict { PACKAGE_PIN W13 IOSTANDARD LVCMOS33 } [get_ports {jb[7]}]

# ChipKIT/Arduino UART1 (D0 RX, D1 TX -> /dev/ttyPS1)
set_property -dict { PACKAGE_PIN T14 IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports {ck_uart_rx}]
set_property -dict { PACKAGE_PIN U12 IOSTANDARD LVCMOS33 } [get_ports {ck_uart_tx}]

# ChipKIT/Arduino Digital Low D2..D13 (EMIO GPIO 16..27 -> Linux GPIO 70..81)
set_property -dict { PACKAGE_PIN U13 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[0]}]
set_property -dict { PACKAGE_PIN V13 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[1]}]
set_property -dict { PACKAGE_PIN V15 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[2]}]
set_property -dict { PACKAGE_PIN T15 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[3]}]
set_property -dict { PACKAGE_PIN R16 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[4]}]
set_property -dict { PACKAGE_PIN U17 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[5]}]
set_property -dict { PACKAGE_PIN V17 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[6]}]
set_property -dict { PACKAGE_PIN V18 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[7]}]
set_property -dict { PACKAGE_PIN T16 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[8]}]
set_property -dict { PACKAGE_PIN R17 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[9]}]
set_property -dict { PACKAGE_PIN P18 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[10]}]
set_property -dict { PACKAGE_PIN N17 IOSTANDARD LVCMOS33 } [get_ports {ck_io_low[11]}]

# ChipKIT/Arduino Outer Analog-as-Digital A0..A5 (EMIO GPIO 28..33 -> Linux GPIO 82..87)
set_property -dict { PACKAGE_PIN Y11 IOSTANDARD LVCMOS33 } [get_ports {ck_a[0]}]
set_property -dict { PACKAGE_PIN Y12 IOSTANDARD LVCMOS33 } [get_ports {ck_a[1]}]
set_property -dict { PACKAGE_PIN W11 IOSTANDARD LVCMOS33 } [get_ports {ck_a[2]}]
set_property -dict { PACKAGE_PIN V11 IOSTANDARD LVCMOS33 } [get_ports {ck_a[3]}]
set_property -dict { PACKAGE_PIN T5  IOSTANDARD LVCMOS33 } [get_ports {ck_a[4]}]
set_property -dict { PACKAGE_PIN U10 IOSTANDARD LVCMOS33 } [get_ports {ck_a[5]}]

# ChipKIT/Arduino Digital High IO26..IO42 (EMIO GPIO 34..50 -> Linux GPIO 88..104)
set_property -dict { PACKAGE_PIN U5  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[0]}]
set_property -dict { PACKAGE_PIN V5  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[1]}]
set_property -dict { PACKAGE_PIN V6  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[2]}]
set_property -dict { PACKAGE_PIN U7  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[3]}]
set_property -dict { PACKAGE_PIN V7  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[4]}]
set_property -dict { PACKAGE_PIN U8  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[5]}]
set_property -dict { PACKAGE_PIN V8  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[6]}]
set_property -dict { PACKAGE_PIN V10 IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[7]}]
set_property -dict { PACKAGE_PIN W10 IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[8]}]
set_property -dict { PACKAGE_PIN W6  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[9]}]
set_property -dict { PACKAGE_PIN Y6  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[10]}]
set_property -dict { PACKAGE_PIN Y7  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[11]}]
set_property -dict { PACKAGE_PIN W8  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[12]}]
set_property -dict { PACKAGE_PIN Y8  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[13]}]
set_property -dict { PACKAGE_PIN W9  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[14]}]
set_property -dict { PACKAGE_PIN Y9  IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[15]}]
set_property -dict { PACKAGE_PIN Y13 IOSTANDARD LVCMOS33 } [get_ports {ck_io_high[16]}]

# Crypto SDA (EMIO GPIO 51 -> Linux GPIO 105)
set_property -dict { PACKAGE_PIN J15 IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports {crypto_sda}]

# ChipKIT/Arduino SPI0 (/dev/spidev0.0)
set_property -dict { PACKAGE_PIN W15 IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports {ck_miso}]
set_property -dict { PACKAGE_PIN T12 IOSTANDARD LVCMOS33 } [get_ports {ck_mosi}]
set_property -dict { PACKAGE_PIN H15 IOSTANDARD LVCMOS33 } [get_ports {ck_sck}]
set_property -dict { PACKAGE_PIN F16 IOSTANDARD LVCMOS33 } [get_ports {ck_ss}]

# ChipKIT/Arduino I2C0 (/dev/i2c-0) & HDMI TX DDC I2C1 (/dev/i2c-1)
set_property -dict { PACKAGE_PIN P16 IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports {ck_scl}]
set_property -dict { PACKAGE_PIN P15 IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports {ck_sda}]
set_property -dict { PACKAGE_PIN M17 IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports {hdmi_tx_scl}]
set_property -dict { PACKAGE_PIN M18 IOSTANDARD LVCMOS33 PULLUP TRUE } [get_ports {hdmi_tx_sda}]
