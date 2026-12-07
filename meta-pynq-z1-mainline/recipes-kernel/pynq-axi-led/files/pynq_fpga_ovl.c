// SPDX-License-Identifier: GPL-2.0-only
/*
 * Runtime Device Tree Overlay loader for Zynq-7000 of-fpga-region.
 *
 * Loading this module applies /lib/firmware/<dtbo> (default:
 * pynq-z1-axi-led.dtbo), causing of-fpga-region and zynq-fpga to program the
 * OpenXC7 bitstream over PCAP DMA, open PL<->PS level shifters, and populate
 * child AXI platform devices. Unloading removes the overlay cleanly.
 */

#include <linux/firmware.h>
#include <linux/init.h>
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/of.h>

static char *dtbo = "pynq-z1-axi-led.dtbo";
module_param(dtbo, charp, 0444);
MODULE_PARM_DESC(dtbo, "DT overlay firmware filename under /lib/firmware");

static int ovcs_id;

static int __init pynq_fpga_ovl_init(void)
{
	const struct firmware *fw;
	struct device_node *existing;
	int ret;

	existing = of_find_node_by_path("/fpga-region/axi-led-ctrl@40000000");
	if (existing) {
		of_node_put(existing);
		pr_err("pynq_fpga_ovl: /fpga-region/axi-led-ctrl@40000000 already present\n");
		return -EEXIST;
	}

	ret = request_firmware(&fw, dtbo, NULL);
	if (ret) {
		pr_err("pynq_fpga_ovl: request_firmware(%s) failed: %d\n",
		       dtbo, ret);
		return ret;
	}

	ovcs_id = 0;
	ret = of_overlay_fdt_apply(fw->data, fw->size, &ovcs_id, NULL);
	release_firmware(fw);

	if (ret) {
		pr_err("pynq_fpga_ovl: of_overlay_fdt_apply(%s) failed: %d\n",
		       dtbo, ret);
		if (ovcs_id > 0) {
			of_overlay_remove(&ovcs_id);
			ovcs_id = 0;
		}
		return ret;
	}

	pr_info("pynq_fpga_ovl: applied overlay %s (changeset %d)\n",
		dtbo, ovcs_id);
	return 0;
}

static void __exit pynq_fpga_ovl_exit(void)
{
	if (ovcs_id > 0) {
		int ret = of_overlay_remove(&ovcs_id);

		if (ret)
			pr_err("pynq_fpga_ovl: of_overlay_remove failed: %d\n",
			       ret);
		else
			pr_info("pynq_fpga_ovl: removed overlay changeset\n");
		ovcs_id = 0;
	}
}

module_init(pynq_fpga_ovl_init);
module_exit(pynq_fpga_ovl_exit);

MODULE_DESCRIPTION("Runtime DT overlay loader for PYNQ-Z1 OpenXC7 of-fpga-region");
MODULE_LICENSE("GPL");
