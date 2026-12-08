// SPDX-License-Identifier: GPL-2.0-only
/*
 * Runtime Device Tree Overlay loader for Zynq-7000 of-fpga-region.
 *
 * Loading this module applies /lib/firmware/<dtbo> (default:
 * pynq-z1-axi-led.dtbo), causing of-fpga-region and zynq-fpga to program the
 * OpenXC7 bitstream over PCAP DMA, open PL<->PS level shifters, and populate
 * child AXI platform devices. Unloading removes the overlay cleanly.
 */

#include <linux/device.h>
#include <linux/firmware.h>
#include <linux/init.h>
#include <linux/kernel.h>
#include <linux/kmod.h>
#include <linux/module.h>
#include <linux/of.h>
#include <linux/of_platform.h>
#include <linux/platform_device.h>

static char *dtbo = "pynq-z1-axi-led.dtbo";
module_param(dtbo, charp, 0444);
MODULE_PARM_DESC(dtbo, "DT overlay firmware filename under /lib/firmware");

static int ovcs_id;

/*
 * Zynq PCAP full reconfiguration asserts PROG_B, resetting the hard XADC DRP
 * configuration and external VAUX sequencer registers (0x40..0x49). Reprobing
 * f8007100.adc restores the PS-XADC bridge and DT xlnx,channels sequencer.
 */
static void pynq_fpga_ovl_reprobe_xadc(void)
{
	struct device_node *adc_np;
	struct platform_device *adc_pdev;
	int ret;

	adc_np = of_find_compatible_node(NULL, NULL, "xlnx,zynq-xadc-1.00.a");
	if (!adc_np)
		return;

	adc_pdev = of_find_device_by_node(adc_np);
	of_node_put(adc_np);
	if (!adc_pdev)
		return;

	ret = device_reprobe(&adc_pdev->dev);
	if (ret)
		pr_warn("pynq_fpga_ovl: XADC reprobe returned %d\n", ret);
	put_device(&adc_pdev->dev);
}

static int __init pynq_fpga_ovl_init(void)
{
	const struct firmware *fw;
	struct device_node *region_np;
	struct device_node *child;
	int ret;

	if (!dtbo || !dtbo[0]) {
		pr_err("pynq_fpga_ovl: empty dtbo parameter\n");
		return -EINVAL;
	}

	region_np = of_find_node_by_path("/fpga-region");
	if (region_np) {
		for_each_available_child_of_node(region_np, child) {
			pr_err("pynq_fpga_ovl: /fpga-region already has active child %pOFn\n",
			       child);
			of_node_put(child);
			of_node_put(region_np);
			return -EEXIST;
		}
		of_node_put(region_np);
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

	pynq_fpga_ovl_reprobe_xadc();

	/*
	 * Synchronously load child platform drivers (e.g. pynq-axi-led or
	 * pynq-sdr-ring) before returning to userspace so device nodes such as
	 * /dev/pynq-sdr-ring and /dev/ptp0 are immediately ready without racing
	 * asynchronous udevd MODALIAS workers.
	 */
	region_np = of_find_node_by_path("/fpga-region");
	if (region_np) {
		for_each_available_child_of_node(region_np, child) {
			const char *compat = NULL;

			if (of_property_read_string(child, "compatible", &compat) == 0 &&
			    compat && compat[0])
				(void)request_module("of:N*T*C%s", compat);
		}
		of_node_put(region_np);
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
