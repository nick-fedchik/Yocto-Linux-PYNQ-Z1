# Custom and Modified Linux 7.3.7 Kernel Sources (`GPL-2.0-only`)

All Linux kernel modifications, loadable kernel modules, configuration
fragments, and Device Tree sources used by the **pynq-z1-mainline** Yocto
distribution are published in this directory under the license of the Linux
kernel (**GNU General Public License v2.0 only**, `SPDX-License-Identifier:
GPL-2.0-only`, with the standard `Linux-syscall-note` exception on userspace API
headers — see [`COPYING`](COPYING), [`../LICENSES/GPL-2.0-only.txt`](../LICENSES/GPL-2.0-only.txt),
and [`../LICENSES/Linux-syscall-note.txt`](../LICENSES/Linux-syscall-note.txt)).

## Upstream baseline

- **Kernel release:** `linux-7.3.7.tar.xz` (`https://cdn.kernel.org/pub/linux/kernel/v7.x/linux-7.3.7.tar.xz`)
- **Archive SHA-256:** `c4cbb90c12f90d59e49320b9ab0b5e7b7de0c15dd56ede5bc0c81ba16b30e59d`
- **Base defconfig:** `arch/arm/configs/multi_v7_defconfig` merged with [`config/pynq-fpga.cfg`](config/pynq-fpga.cfg) (`CONFIG_PREEMPT_RT=y`, `CONFIG_HIGH_RES_TIMERS=y`, `CONFIG_IO_STRICT_DEVMEM=y`, IIO triggered buffers, PTP/PPS, SPI/I2C/GPIO character devices)

## Contents

| Path | Description | SPDX License |
|---|---|---|
| [`drivers/iio/adc/xilinx-xadc-core.c`](drivers/iio/adc/xilinx-xadc-core.c) | Complete modified Linux 7.3.7 Zynq XADC IIO driver exposing canonical `vaux0..15` names and fixing simultaneous-mode upper-channel scan masks | `GPL-2.0-only` |
| [`patches/0001-iio-adc-xilinx-xadc-expose-vaux-extend-names.patch`](patches/0001-iio-adc-xilinx-xadc-expose-vaux-extend-names.patch) | Unified diff applied by `linux-pynq-mainline_7.3.7.bb` onto upstream `linux-7.3.7` | `GPL-2.0-only` |
| [`arch/arm/boot/dts/xilinx/`](arch/arm/boot/dts/xilinx/) | Mainline Zynq-7020 Device Trees for Digilent PYNQ-Z1 (`ps-draft`, `ps-slota`, `ps-slotb`) and runtime FPGA overlays (`axi-led`, `axi-led-ext`, `sdr`) | `GPL-2.0-only` |
| [`modules/pynq-axi-led/`](modules/pynq-axi-led/) | `pynq_axi_led.c` (M_AXI_GP0 general I/O & `IRQ_F2P[0]` driver) and `pynq_fpga_ovl.c` (runtime `.dtbo` loader with XADC `PROG_B` reprobe and synchronous child driver loading) | `GPL-2.0-only` |
| [`modules/pynq-sdr-ring/`](modules/pynq-sdr-ring/) | `pynq_sdr_ring.c` (65 MHz `FCLK1`, 64-bit `S_AXI_HP0` 32 MiB `mmap` DMA ring, `IRQ_F2P[1]` `poll`, and `/dev/ptp0` IEEE-1588 PHC driver) and `pynq_sdr_ring_uapi.h` | `GPL-2.0-only` / `GPL-2.0-only WITH Linux-syscall-note` |
| [`config/pynq-fpga.cfg`](config/pynq-fpga.cfg) | Kernel configuration fragment merged atop `multi_v7_defconfig` | `GPL-2.0-only` |

Byte-identical copies consumed directly by BitBake reside in
[`../meta-pynq-z1-mainline/recipes-kernel/`](../meta-pynq-z1-mainline/recipes-kernel/)
and [`../meta-pynq-z1-mainline/recipes-bsp/devicetree/`](../meta-pynq-z1-mainline/recipes-bsp/devicetree/).
