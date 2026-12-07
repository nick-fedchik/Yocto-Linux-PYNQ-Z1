// SPDX-License-Identifier: GPL-2.0-only
/*
 * Platform driver for the PYNQ-Z1 OpenXC7 M_AXI_GP0 register peripheral.
 */

#include <linux/clk.h>
#include <linux/device.h>
#include <linux/interrupt.h>
#include <linux/io.h>
#include <linux/kernel.h>
#include <linux/leds.h>
#include <linux/mod_devicetable.h>
#include <linux/module.h>
#include <linux/platform_device.h>
#include <linux/spinlock.h>
#include <linux/sysfs.h>

#define PYNQ_AXI_REG_ID       0x00U
#define PYNQ_AXI_REG_CTRL     0x04U
#define PYNQ_AXI_REG_STATUS   0x08U
#define PYNQ_AXI_REG_COUNT    0x0CU
#define PYNQ_AXI_REG_SCRATCH  0x10U
#define PYNQ_AXI_REG_IRQ_EN   0x14U
#define PYNQ_AXI_REG_IRQ_STAT 0x18U
#define PYNQ_AXI_REG_IRQ_TRIG 0x1CU

#define PYNQ_AXI_ID_EXPECTED  0x50594E31U
#define PYNQ_AXI_NUM_LEDS     4
#define PYNQ_AXI_IRQ_ALL      0x7fU

struct pynq_axi_led_chan {
	struct led_classdev cdev;
	struct pynq_axi_led_priv *priv;
	unsigned int idx;
	char name[32];
};

struct pynq_axi_led_priv {
	struct device *dev;
	void __iomem *base;
	struct clk *clk;
	spinlock_t lock;
	int irq;
	u32 id_val;
	u64 irq_count;
	u32 last_irq_events;
	struct pynq_axi_led_chan leds[PYNQ_AXI_NUM_LEDS];
};

static void pynq_axi_led_brightness_set(struct led_classdev *led_cdev,
					enum led_brightness value)
{
	struct pynq_axi_led_chan *chan =
		container_of(led_cdev, struct pynq_axi_led_chan, cdev);
	struct pynq_axi_led_priv *priv = chan->priv;
	unsigned long flags;
	u32 bit = BIT(chan->idx);
	u32 ovr = BIT(chan->idx + 4);
	u32 ctrl;

	spin_lock_irqsave(&priv->lock, flags);
	ctrl = readl(priv->base + PYNQ_AXI_REG_CTRL);
	ctrl |= ovr;
	if (value != LED_OFF)
		ctrl |= bit;
	else
		ctrl &= ~bit;
	writel(ctrl, priv->base + PYNQ_AXI_REG_CTRL);
	spin_unlock_irqrestore(&priv->lock, flags);
}

static enum led_brightness
pynq_axi_led_brightness_get(struct led_classdev *led_cdev)
{
	struct pynq_axi_led_chan *chan =
		container_of(led_cdev, struct pynq_axi_led_chan, cdev);
	u32 st = readl(chan->priv->base + PYNQ_AXI_REG_STATUS);

	return (st & BIT(chan->idx)) ? LED_ON : LED_OFF;
}

static ssize_t device_id_show(struct device *dev, struct device_attribute *attr,
			      char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	u32 id = priv->id_val;

	return sysfs_emit(buf, "0x%08x (%c%c%c%c)\n", id,
			  (id >> 24) & 0xff, (id >> 16) & 0xff,
			  (id >> 8) & 0xff, id & 0xff);
}
static DEVICE_ATTR_RO(device_id);

static ssize_t fclk_hz_show(struct device *dev, struct device_attribute *attr,
			    char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);

	return sysfs_emit(buf, "%lu\n", clk_get_rate(priv->clk));
}
static DEVICE_ATTR_RO(fclk_hz);

static ssize_t cycle_count_show(struct device *dev,
				struct device_attribute *attr, char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);

	return sysfs_emit(buf, "%u\n", readl(priv->base + PYNQ_AXI_REG_COUNT));
}
static DEVICE_ATTR_RO(cycle_count);

static ssize_t led_state_show(struct device *dev, struct device_attribute *attr,
			      char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);

	return sysfs_emit(buf, "0x%x\n",
			  readl(priv->base + PYNQ_AXI_REG_STATUS) & 0xfU);
}
static DEVICE_ATTR_RO(led_state);

static ssize_t switches_show(struct device *dev, struct device_attribute *attr,
			     char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	u32 st = readl(priv->base + PYNQ_AXI_REG_STATUS);

	return sysfs_emit(buf, "0x%x\n", (st >> 4) & 0x3U);
}
static DEVICE_ATTR_RO(switches);

static ssize_t buttons_show(struct device *dev, struct device_attribute *attr,
			    char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	u32 st = readl(priv->base + PYNQ_AXI_REG_STATUS);

	return sysfs_emit(buf, "0x%x\n", (st >> 6) & 0xfU);
}
static DEVICE_ATTR_RO(buttons);

static ssize_t led_hw_mode_show(struct device *dev,
				struct device_attribute *attr, char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	u32 ctrl = readl(priv->base + PYNQ_AXI_REG_CTRL);

	return sysfs_emit(buf, "0x%x\n", (~(ctrl >> 4)) & 0xfU);
}

static ssize_t led_hw_mode_store(struct device *dev,
				 struct device_attribute *attr,
				 const char *buf, size_t count)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	unsigned long flags;
	u32 hw_mask, ctrl;
	int ret;

	ret = kstrtou32(buf, 0, &hw_mask);
	if (ret)
		return ret;
	if (hw_mask > 0xfU)
		return -EINVAL;

	spin_lock_irqsave(&priv->lock, flags);
	ctrl = readl(priv->base + PYNQ_AXI_REG_CTRL);
	ctrl &= ~0xf0U;
	ctrl |= ((~hw_mask) & 0xfU) << 4;
	writel(ctrl, priv->base + PYNQ_AXI_REG_CTRL);
	spin_unlock_irqrestore(&priv->lock, flags);

	return count;
}
static DEVICE_ATTR_RW(led_hw_mode);

static ssize_t scratch_show(struct device *dev, struct device_attribute *attr,
			    char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);

	return sysfs_emit(buf, "0x%08x\n",
			  readl(priv->base + PYNQ_AXI_REG_SCRATCH));
}

static ssize_t scratch_store(struct device *dev, struct device_attribute *attr,
			     const char *buf, size_t count)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	u32 val;
	int ret;

	ret = kstrtou32(buf, 0, &val);
	if (ret)
		return ret;
	writel(val, priv->base + PYNQ_AXI_REG_SCRATCH);
	return count;
}
static DEVICE_ATTR_RW(scratch);

static ssize_t irq_count_show(struct device *dev, struct device_attribute *attr,
			      char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	unsigned long flags;
	u64 cnt;

	spin_lock_irqsave(&priv->lock, flags);
	cnt = priv->irq_count;
	spin_unlock_irqrestore(&priv->lock, flags);

	return sysfs_emit(buf, "%llu\n", cnt);
}
static DEVICE_ATTR_RO(irq_count);

static ssize_t irq_last_events_show(struct device *dev,
				    struct device_attribute *attr, char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	unsigned long flags;
	u32 ev;

	spin_lock_irqsave(&priv->lock, flags);
	ev = priv->last_irq_events;
	spin_unlock_irqrestore(&priv->lock, flags);

	return sysfs_emit(buf, "0x%02x\n", ev);
}
static DEVICE_ATTR_RO(irq_last_events);

static ssize_t irq_enable_show(struct device *dev,
			       struct device_attribute *attr, char *buf)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);

	return sysfs_emit(buf, "0x%02x\n",
			  readl(priv->base + PYNQ_AXI_REG_IRQ_EN) & PYNQ_AXI_IRQ_ALL);
}

static ssize_t irq_enable_store(struct device *dev,
				struct device_attribute *attr,
				const char *buf, size_t count)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	unsigned long flags;
	u32 val;
	int ret;

	ret = kstrtou32(buf, 0, &val);
	if (ret)
		return ret;
	if (val > PYNQ_AXI_IRQ_ALL)
		return -EINVAL;

	spin_lock_irqsave(&priv->lock, flags);
	writel(val, priv->base + PYNQ_AXI_REG_IRQ_EN);
	spin_unlock_irqrestore(&priv->lock, flags);
	return count;
}
static DEVICE_ATTR_RW(irq_enable);

static ssize_t irq_trigger_store(struct device *dev,
				 struct device_attribute *attr,
				 const char *buf, size_t count)
{
	struct pynq_axi_led_priv *priv = dev_get_drvdata(dev);
	unsigned long flags;
	u32 val;
	int ret;

	ret = kstrtou32(buf, 0, &val);
	if (ret)
		return ret;
	if (val == 0 || val > PYNQ_AXI_IRQ_ALL)
		return -EINVAL;

	spin_lock_irqsave(&priv->lock, flags);
	writel(val, priv->base + PYNQ_AXI_REG_IRQ_TRIG);
	spin_unlock_irqrestore(&priv->lock, flags);
	return count;
}
static DEVICE_ATTR_WO(irq_trigger);

static struct attribute *pynq_axi_led_attrs[] = {
	&dev_attr_device_id.attr,
	&dev_attr_fclk_hz.attr,
	&dev_attr_cycle_count.attr,
	&dev_attr_led_state.attr,
	&dev_attr_switches.attr,
	&dev_attr_buttons.attr,
	&dev_attr_led_hw_mode.attr,
	&dev_attr_scratch.attr,
	&dev_attr_irq_count.attr,
	&dev_attr_irq_last_events.attr,
	&dev_attr_irq_enable.attr,
	&dev_attr_irq_trigger.attr,
	NULL,
};
ATTRIBUTE_GROUPS(pynq_axi_led);

static irqreturn_t pynq_axi_led_isr_hard(int irq, void *data)
{
	struct pynq_axi_led_priv *priv = data;
	u32 enabled, pending;

	spin_lock(&priv->lock);
	enabled = readl(priv->base + PYNQ_AXI_REG_IRQ_EN) & PYNQ_AXI_IRQ_ALL;
	pending = readl(priv->base + PYNQ_AXI_REG_IRQ_STAT) & enabled;
	if (!pending) {
		spin_unlock(&priv->lock);
		return IRQ_NONE;
	}
	writel(pending, priv->base + PYNQ_AXI_REG_IRQ_STAT);
	/* Readback flushes posted M_AXI_GP0 write so IRQF2P[0] drops before GIC EOI */
	(void)readl(priv->base + PYNQ_AXI_REG_IRQ_STAT);
	priv->irq_count++;
	priv->last_irq_events = pending;
	spin_unlock(&priv->lock);

	return IRQ_WAKE_THREAD;
}

static irqreturn_t pynq_axi_led_isr_thread(int irq, void *data)
{
	struct pynq_axi_led_priv *priv = data;

	sysfs_notify(&priv->dev->kobj, NULL, "irq_count");
	return IRQ_HANDLED;
}

static void pynq_axi_led_disable_irq_hw(void *data)
{
	struct pynq_axi_led_priv *priv = data;

	writel(0, priv->base + PYNQ_AXI_REG_IRQ_EN);
	writel(PYNQ_AXI_IRQ_ALL, priv->base + PYNQ_AXI_REG_IRQ_STAT);
	(void)readl(priv->base + PYNQ_AXI_REG_IRQ_EN);
}

static void pynq_axi_led_reset_ctrl(void *data)
{
	struct pynq_axi_led_priv *priv = data;

	writel(0, priv->base + PYNQ_AXI_REG_CTRL);
}

static int pynq_axi_led_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct pynq_axi_led_priv *priv;
	unsigned int i;
	int ret;

	priv = devm_kzalloc(dev, sizeof(*priv), GFP_KERNEL);
	if (!priv)
		return -ENOMEM;

	priv->dev = dev;
	spin_lock_init(&priv->lock);

	priv->clk = devm_clk_get_enabled(dev, "s_axi_aclk");
	if (IS_ERR(priv->clk))
		return dev_err_probe(dev, PTR_ERR(priv->clk),
				     "failed to enable s_axi_aclk\n");

	priv->base = devm_platform_ioremap_resource(pdev, 0);
	if (IS_ERR(priv->base))
		return PTR_ERR(priv->base);

	priv->id_val = readl(priv->base + PYNQ_AXI_REG_ID);
	if (priv->id_val != PYNQ_AXI_ID_EXPECTED) {
		dev_err(dev, "unexpected peripheral ID 0x%08x (expected 0x%08x)\n",
			priv->id_val, PYNQ_AXI_ID_EXPECTED);
		return -ENODEV;
	}

	platform_set_drvdata(pdev, priv);

	ret = devm_add_action_or_reset(dev, pynq_axi_led_reset_ctrl, priv);
	if (ret)
		return ret;

	priv->irq = platform_get_irq_optional(pdev, 0);
	if (priv->irq == -EPROBE_DEFER)
		return -EPROBE_DEFER;
	if (priv->irq > 0) {
		writel(0, priv->base + PYNQ_AXI_REG_IRQ_EN);
		writel(PYNQ_AXI_IRQ_ALL, priv->base + PYNQ_AXI_REG_IRQ_STAT);
		(void)readl(priv->base + PYNQ_AXI_REG_IRQ_STAT);

		ret = devm_request_threaded_irq(dev, priv->irq,
						pynq_axi_led_isr_hard,
						pynq_axi_led_isr_thread,
						IRQF_ONESHOT,
						dev_name(dev), priv);
		if (ret)
			return dev_err_probe(dev, ret,
					     "failed to request IRQ %d\n",
					     priv->irq);

		writel(PYNQ_AXI_IRQ_ALL, priv->base + PYNQ_AXI_REG_IRQ_EN);
		ret = devm_add_action_or_reset(dev, pynq_axi_led_disable_irq_hw,
					       priv);
		if (ret)
			return ret;
	}

	for (i = 0; i < PYNQ_AXI_NUM_LEDS; i++) {
		struct pynq_axi_led_chan *chan = &priv->leds[i];

		chan->priv = priv;
		chan->idx = i;
		snprintf(chan->name, sizeof(chan->name), "pynq-z1:green:ld%u", i);
		chan->cdev.name = chan->name;
		chan->cdev.max_brightness = LED_ON;
		chan->cdev.brightness_set = pynq_axi_led_brightness_set;
		chan->cdev.brightness_get = pynq_axi_led_brightness_get;

		ret = devm_led_classdev_register(dev, &chan->cdev);
		if (ret)
			return dev_err_probe(dev, ret,
					     "failed to register %s\n",
					     chan->name);
	}

	dev_info(dev, "probed OpenXC7 M_AXI_GP0 peripheral ('PYN1', FCLK0=%lu Hz, irq=%d)\n",
		 clk_get_rate(priv->clk), priv->irq);
	return 0;
}

static const struct of_device_id pynq_axi_led_of_match[] = {
	{ .compatible = "openxc7,pynq-z1-axi-led-1.0" },
	{ }
};
MODULE_DEVICE_TABLE(of, pynq_axi_led_of_match);

static struct platform_driver pynq_axi_led_driver = {
	.probe = pynq_axi_led_probe,
	.driver = {
		.name = "pynq-axi-led",
		.of_match_table = pynq_axi_led_of_match,
		.dev_groups = pynq_axi_led_groups,
	},
};
module_platform_driver(pynq_axi_led_driver);

MODULE_DESCRIPTION("PYNQ-Z1 OpenXC7 M_AXI_GP0 LED and status peripheral driver");
MODULE_LICENSE("GPL");
