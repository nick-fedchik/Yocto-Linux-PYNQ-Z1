// SPDX-License-Identifier: GPL-2.0-only
/*
 * Zynq-7000 DIY FPGA SDR S_AXI_HP0 DMA ring buffer & IEEE-1588 PHC driver.
 *
 * - Reparents FCLK1 (<&clkc 16>) to ARMPLL (1300 MHz) and sets exact 65.000 MHz
 * - Deasserts S_AXI_HP0 resets in SLCR and configures 64-bit bus width in AFI0
 * - Exposes /dev/pynq-sdr-ring with uncached mmap of sdr_dma_ring (0x1c000000,
 *   32 MiB), poll(POLLIN) woken by IRQ_F2P[1] (GIC SPI 30), and ioctl control
 *   of M_AXI_GP0 registers without /dev/mem
 * - Registers /dev/ptp0 hardware clock backed by the 64-bit Q5.27 PHC in PL
 */

#include <linux/atomic.h>
#include <linux/clk.h>
#include <linux/delay.h>
#include <linux/device.h>
#include <linux/fs.h>
#include <linux/interrupt.h>
#include <linux/io.h>
#include <linux/ioport.h>
#include <linux/kernel.h>
#include <linux/math64.h>
#include <linux/mfd/syscon.h>
#include <linux/miscdevice.h>
#include <linux/mm.h>
#include <linux/mod_devicetable.h>
#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/of.h>
#include <linux/of_address.h>
#include <linux/platform_device.h>
#include <linux/poll.h>
#include <linux/ptp_clock_kernel.h>
#include <linux/regmap.h>
#include <linux/slab.h>
#include <linux/spinlock.h>
#include <linux/uaccess.h>
#include <linux/wait.h>

#include "pynq_sdr_ring_uapi.h"

#define SDR_REG_ID              0x00U
#define SDR_REG_CTRL            0x04U
#define SDR_REG_STATUS          0x08U
#define SDR_REG_CLK_COUNT       0x0CU
#define SDR_REG_RING_BASE       0x10U
#define SDR_REG_RING_MASK       0x14U
#define SDR_REG_IRQ_EN          0x18U
#define SDR_REG_IRQ_STAT        0x1CU
#define SDR_REG_IRQ_TRIG        0x20U
#define SDR_REG_TARGET_BURSTS   0x24U
#define SDR_REG_WR_OFFSET       0x28U
#define SDR_REG_BURST_COUNT     0x2CU
#define SDR_REG_RATE_DIV        0x30U
#define SDR_REG_PTP_NS_LO       0x34U
#define SDR_REG_PTP_NS_HI       0x38U
#define SDR_REG_PTP_ADDEND      0x3CU
#define SDR_REG_MAX_OFFSET      0x3CU

#define SDR_CTRL_DMA_ENABLE     BIT(0)
#define SDR_CTRL_ONESHOT        BIT(1)
#define SDR_CTRL_SOFT_RESET     BIT(2)
#define SDR_STATUS_DMA_BUSY     BIT(0)

#define SDR_IRQ_BLOCK_DONE      BIT(0)
#define SDR_IRQ_DMA_ERR         BIT(1)
#define SDR_IRQ_SW_TRIG         BIT(6)
#define SDR_IRQ_ALL             0x7FU

#define SDR_TARGET_FCLK1_HZ     65000000UL
#define SDR_NOMINAL_ADDEND      0x7B13B13BU /* 15.38461538 ns in Q5.27 */

/* Zynq-7000 SLCR & AFI0 (S_AXI_HP0) offsets per AMD UG585 */
#define SLCR_FPGA_RST_CTRL_OFF  0x240U
#define SLCR_AWDT_RST_CTRL_OFF  0x24CU
#define SLCR_FPGA_AFI0_RST_MASK (BIT(16) | BIT(12) | BIT(1) | BIT(0))

#define AFI_RDCHAN_CTRL_OFF     0x000U
#define AFI_WRCHAN_CTRL_OFF     0x014U
#define AFI_FABRIC_WIDTH_32B    BIT(0) /* 0 = 64-bit enabled, 1 = 32-bit */

struct pynq_sdr_ring_priv {
	struct device *dev;
	void __iomem *axi_base;
	void __iomem *afi0_base;
	struct regmap *slcr;
	struct clk *axi_clk;
	struct clk *sdr_clk;
	phys_addr_t ring_phys;
	resource_size_t ring_size;
	int irq;
	u32 hw_id;
	u64 instance_id;
	raw_spinlock_t reg_lock;
	atomic64_t irq_count;
	struct ptp_clock_info ptp_info;
	struct ptp_clock *ptp_clk;
	struct miscdevice miscdev;
	bool misc_registered;
};

struct pynq_sdr_file_ctx {
	u64 instance_id;
	u64 seen_irq_count;
};

static DEFINE_MUTEX(pynq_sdr_inst_lock);
static DECLARE_WAIT_QUEUE_HEAD(pynq_sdr_wq);
static struct pynq_sdr_ring_priv *pynq_sdr_active;
static u64 pynq_sdr_next_inst_id = 1;

static u64 pynq_sdr_read_ptp_ns_locked(struct pynq_sdr_ring_priv *priv)
{
	u32 lo = readl(priv->axi_base + SDR_REG_PTP_NS_LO);
	u32 hi = readl(priv->axi_base + SDR_REG_PTP_NS_HI);

	return ((u64)hi << 32) | lo;
}

static void pynq_sdr_write_ptp_ns_locked(struct pynq_sdr_ring_priv *priv,
					 u64 ns)
{
	writel((u32)(ns & 0xffffffffULL), priv->axi_base + SDR_REG_PTP_NS_LO);
	writel((u32)(ns >> 32), priv->axi_base + SDR_REG_PTP_NS_HI);
}

static int pynq_sdr_ptp_adjfine(struct ptp_clock_info *ptp, long scaled_ppm)
{
	struct pynq_sdr_ring_priv *priv =
		container_of(ptp, struct pynq_sdr_ring_priv, ptp_info);
	bool neg = scaled_ppm < 0;
	u64 sppm = neg ? (u64)(-(s64)scaled_ppm) : (u64)scaled_ppm;
	u64 delta, addend;
	unsigned long flags;

	/*
	 * scaled_ppm is ppm << 16:
	 *   delta = (sppm * SDR_NOMINAL_ADDEND) / (1000000 * 65536)
	 * Compute (sppm * SDR_NOMINAL_ADDEND) >> 16 via 128-bit helper first,
	 * then divide by 1,000,000 (u32) with zero 32-bit divisor truncation.
	 */
	delta = div_u64(mul_u64_u32_shr(sppm, SDR_NOMINAL_ADDEND, 16),
			1000000U);
	if (neg)
		addend = (delta < SDR_NOMINAL_ADDEND) ?
			 (SDR_NOMINAL_ADDEND - delta) : 1ULL;
	else
		addend = min_t(u64, SDR_NOMINAL_ADDEND + delta, 0xffffffffULL);

	raw_spin_lock_irqsave(&priv->reg_lock, flags);
	writel((u32)addend, priv->axi_base + SDR_REG_PTP_ADDEND);
	raw_spin_unlock_irqrestore(&priv->reg_lock, flags);
	return 0;
}

static int pynq_sdr_ptp_adjtime(struct ptp_clock_info *ptp, s64 delta)
{
	struct pynq_sdr_ring_priv *priv =
		container_of(ptp, struct pynq_sdr_ring_priv, ptp_info);
	unsigned long flags;
	s64 now;

	raw_spin_lock_irqsave(&priv->reg_lock, flags);
	now = (s64)pynq_sdr_read_ptp_ns_locked(priv);
	now = max_t(s64, 0, now + delta);
	pynq_sdr_write_ptp_ns_locked(priv, (u64)now);
	raw_spin_unlock_irqrestore(&priv->reg_lock, flags);
	return 0;
}

static int pynq_sdr_ptp_gettime64(struct ptp_clock_info *ptp,
				  struct timespec64 *ts)
{
	struct pynq_sdr_ring_priv *priv =
		container_of(ptp, struct pynq_sdr_ring_priv, ptp_info);
	unsigned long flags;
	u64 ns;

	raw_spin_lock_irqsave(&priv->reg_lock, flags);
	ns = pynq_sdr_read_ptp_ns_locked(priv);
	raw_spin_unlock_irqrestore(&priv->reg_lock, flags);

	*ts = ns_to_timespec64((s64)ns);
	return 0;
}

static int pynq_sdr_ptp_settime64(struct ptp_clock_info *ptp,
				  const struct timespec64 *ts)
{
	struct pynq_sdr_ring_priv *priv =
		container_of(ptp, struct pynq_sdr_ring_priv, ptp_info);
	unsigned long flags;
	s64 ns = timespec64_to_ns(ts);

	if (ns < 0)
		return -EINVAL;

	raw_spin_lock_irqsave(&priv->reg_lock, flags);
	pynq_sdr_write_ptp_ns_locked(priv, (u64)ns);
	raw_spin_unlock_irqrestore(&priv->reg_lock, flags);
	return 0;
}

static irqreturn_t pynq_sdr_isr_hard(int irq, void *data)
{
	struct pynq_sdr_ring_priv *priv = data;
	u32 en, pending;

	raw_spin_lock(&priv->reg_lock);
	en = readl(priv->axi_base + SDR_REG_IRQ_EN) & SDR_IRQ_ALL;
	pending = readl(priv->axi_base + SDR_REG_IRQ_STAT) & en;
	if (!pending) {
		raw_spin_unlock(&priv->reg_lock);
		return IRQ_NONE;
	}
	writel(pending, priv->axi_base + SDR_REG_IRQ_STAT);
	/* Flush posted M_AXI_GP0 write so level-high IRQF2P[1] drops before EOI */
	(void)readl(priv->axi_base + SDR_REG_IRQ_STAT);
	raw_spin_unlock(&priv->reg_lock);

	atomic64_inc(&priv->irq_count);
	return IRQ_WAKE_THREAD;
}

static irqreturn_t pynq_sdr_isr_thread(int irq, void *data)
{
	(void)irq;
	(void)data;
	wake_up_interruptible(&pynq_sdr_wq);
	return IRQ_HANDLED;
}

static void pynq_sdr_quiesce_dma(struct pynq_sdr_ring_priv *priv)
{
	unsigned long flags;
	unsigned int tries;

	raw_spin_lock_irqsave(&priv->reg_lock, flags);
	writel(0U, priv->axi_base + SDR_REG_CTRL);
	raw_spin_unlock_irqrestore(&priv->reg_lock, flags);

	/* Allow any in-flight 16-beat S_AXI_HP0 burst (~250 ns) to complete */
	for (tries = 0; tries < 200; tries++) {
		if (!(readl(priv->axi_base + SDR_REG_STATUS) & SDR_STATUS_DMA_BUSY))
			break;
		udelay(5);
	}
}

static int pynq_sdr_open(struct inode *inode, struct file *filp)
{
	struct pynq_sdr_file_ctx *ctx;

	(void)inode;
	ctx = kzalloc(sizeof(*ctx), GFP_KERNEL);
	if (!ctx)
		return -ENOMEM;

	mutex_lock(&pynq_sdr_inst_lock);
	if (!pynq_sdr_active) {
		mutex_unlock(&pynq_sdr_inst_lock);
		kfree(ctx);
		return -ENODEV;
	}
	ctx->instance_id = pynq_sdr_active->instance_id;
	ctx->seen_irq_count = (u64)atomic64_read(&pynq_sdr_active->irq_count);
	filp->private_data = ctx;
	mutex_unlock(&pynq_sdr_inst_lock);
	return 0;
}

static int pynq_sdr_release(struct inode *inode, struct file *filp)
{
	(void)inode;
	kfree(filp->private_data);
	filp->private_data = NULL;
	return 0;
}

static __poll_t pynq_sdr_poll(struct file *filp, poll_table *wait)
{
	struct pynq_sdr_file_ctx *ctx = filp->private_data;
	struct pynq_sdr_ring_priv *priv;
	__poll_t mask = 0;

	/*
	 * Register on static module-lifetime waitqueue so unbinding the DT
	 * overlay while a task sleeps in poll/epoll can never touch freed devm
	 * memory.
	 */
	poll_wait(filp, &pynq_sdr_wq, wait);

	mutex_lock(&pynq_sdr_inst_lock);
	priv = pynq_sdr_active;
	if (!priv || priv->instance_id != ctx->instance_id) {
		mutex_unlock(&pynq_sdr_inst_lock);
		return EPOLLERR | EPOLLHUP;
	}
	if ((u64)atomic64_read(&priv->irq_count) != ctx->seen_irq_count)
		mask |= EPOLLIN | EPOLLRDNORM;
	mutex_unlock(&pynq_sdr_inst_lock);

	return mask;
}

static int pynq_sdr_mmap(struct file *filp, struct vm_area_struct *vma)
{
	struct pynq_sdr_file_ctx *ctx = filp->private_data;
	struct pynq_sdr_ring_priv *priv;
	unsigned long vsize = vma->vm_end - vma->vm_start;
	unsigned long byte_off;
	phys_addr_t ring_phys;
	resource_size_t ring_size;

	if (vsize == 0)
		return -EINVAL;

	mutex_lock(&pynq_sdr_inst_lock);
	priv = pynq_sdr_active;
	if (!priv || priv->instance_id != ctx->instance_id) {
		mutex_unlock(&pynq_sdr_inst_lock);
		return -ENODEV;
	}
	ring_phys = priv->ring_phys;
	ring_size = priv->ring_size;
	mutex_unlock(&pynq_sdr_inst_lock);

	if (vma->vm_pgoff > (ring_size >> PAGE_SHIFT))
		return -EINVAL;
	byte_off = vma->vm_pgoff << PAGE_SHIFT;
	if (vsize > ring_size - byte_off)
		return -EINVAL;

	vm_flags_set(vma, VM_IO | VM_DONTEXPAND | VM_DONTDUMP);
	vma->vm_page_prot = pgprot_writecombine(vma->vm_page_prot);

	return remap_pfn_range(vma, vma->vm_start,
			       (ring_phys >> PAGE_SHIFT) + vma->vm_pgoff,
			       vsize, vma->vm_page_prot);
}

static long pynq_sdr_ioctl(struct file *filp, unsigned int cmd,
			   unsigned long arg)
{
	struct pynq_sdr_file_ctx *ctx = filp->private_data;
	struct pynq_sdr_ring_priv *priv;
	unsigned long flags;

	/*
	 * Perform all copy_from_user / copy_to_user outside pynq_sdr_inst_lock
	 * to prevent ABBA lock inversion against current->mm->mmap_lock.
	 */
	switch (cmd) {
	case PYNQ_SDR_IOC_GET_INFO: {
		struct pynq_sdr_ring_info info;

		memset(&info, 0, sizeof(info));
		mutex_lock(&pynq_sdr_inst_lock);
		priv = pynq_sdr_active;
		if (!priv || priv->instance_id != ctx->instance_id) {
			mutex_unlock(&pynq_sdr_inst_lock);
			return -ENODEV;
		}
		info.hw_id = priv->hw_id;
		info.fclk1_hz = (u32)clk_get_rate(priv->sdr_clk);
		info.ring_phys_base = (u32)priv->ring_phys;
		info.ring_size_bytes = (u32)priv->ring_size;
		info.afi0_rdchan_ctrl = readl(priv->afi0_base + AFI_RDCHAN_CTRL_OFF);
		info.afi0_wrchan_ctrl = readl(priv->afi0_base + AFI_WRCHAN_CTRL_OFF);
		info.phc_index = priv->ptp_clk ? ptp_clock_index(priv->ptp_clk) : -1;
		mutex_unlock(&pynq_sdr_inst_lock);

		if (copy_to_user((void __user *)arg, &info, sizeof(info)))
			return -EFAULT;
		return 0;
	}

	case PYNQ_SDR_IOC_START: {
		struct pynq_sdr_ring_start cfg;
		u32 rsize, rmask, ctrl;

		if (copy_from_user(&cfg, (const void __user *)arg, sizeof(cfg)))
			return -EFAULT;
		if (cfg.target_bursts == 0U)
			return -EINVAL;

		mutex_lock(&pynq_sdr_inst_lock);
		priv = pynq_sdr_active;
		if (!priv || priv->instance_id != ctx->instance_id) {
			mutex_unlock(&pynq_sdr_inst_lock);
			return -ENODEV;
		}
		rsize = cfg.ring_size_bytes ? cfg.ring_size_bytes :
			(u32)priv->ring_size;
		if (rsize < 256U || rsize > (u32)priv->ring_size ||
		    (rsize & (rsize - 1U)) != 0U) {
			mutex_unlock(&pynq_sdr_inst_lock);
			return -EINVAL;
		}
		rmask = (rsize - 1U) & ~0x7fU;

		pynq_sdr_quiesce_dma(priv);
		raw_spin_lock_irqsave(&priv->reg_lock, flags);
		writel(SDR_CTRL_SOFT_RESET, priv->axi_base + SDR_REG_CTRL);
		writel(SDR_IRQ_ALL, priv->axi_base + SDR_REG_IRQ_STAT);
		writel((u32)priv->ring_phys, priv->axi_base + SDR_REG_RING_BASE);
		writel(rmask, priv->axi_base + SDR_REG_RING_MASK);
		writel(cfg.target_bursts, priv->axi_base + SDR_REG_TARGET_BURSTS);
		writel(cfg.rate_div, priv->axi_base + SDR_REG_RATE_DIV);
		writel(SDR_IRQ_BLOCK_DONE | SDR_IRQ_DMA_ERR | SDR_IRQ_SW_TRIG,
		       priv->axi_base + SDR_REG_IRQ_EN);
		ctx->seen_irq_count = (u64)atomic64_read(&priv->irq_count);
		ctrl = SDR_CTRL_DMA_ENABLE |
		       (cfg.oneshot ? SDR_CTRL_ONESHOT : 0U);
		writel(ctrl, priv->axi_base + SDR_REG_CTRL);
		raw_spin_unlock_irqrestore(&priv->reg_lock, flags);
		mutex_unlock(&pynq_sdr_inst_lock);
		return 0;
	}

	case PYNQ_SDR_IOC_STOP:
		mutex_lock(&pynq_sdr_inst_lock);
		priv = pynq_sdr_active;
		if (!priv || priv->instance_id != ctx->instance_id) {
			mutex_unlock(&pynq_sdr_inst_lock);
			return -ENODEV;
		}
		pynq_sdr_quiesce_dma(priv);
		mutex_unlock(&pynq_sdr_inst_lock);
		return 0;

	case PYNQ_SDR_IOC_GET_STATUS: {
		struct pynq_sdr_ring_status st;

		memset(&st, 0, sizeof(st));
		mutex_lock(&pynq_sdr_inst_lock);
		priv = pynq_sdr_active;
		if (!priv || priv->instance_id != ctx->instance_id) {
			mutex_unlock(&pynq_sdr_inst_lock);
			return -ENODEV;
		}
		raw_spin_lock_irqsave(&priv->reg_lock, flags);
		st.status_reg = readl(priv->axi_base + SDR_REG_STATUS);
		st.wr_offset = readl(priv->axi_base + SDR_REG_WR_OFFSET);
		st.burst_count = readl(priv->axi_base + SDR_REG_BURST_COUNT);
		st.clk_counter = readl(priv->axi_base + SDR_REG_CLK_COUNT);
		st.ptp_ns = pynq_sdr_read_ptp_ns_locked(priv);
		raw_spin_unlock_irqrestore(&priv->reg_lock, flags);
		st.irq_count = (u64)atomic64_read(&priv->irq_count);
		ctx->seen_irq_count = st.irq_count;
		mutex_unlock(&pynq_sdr_inst_lock);

		if (copy_to_user((void __user *)arg, &st, sizeof(st)))
			return -EFAULT;
		return 0;
	}

	case PYNQ_SDR_IOC_REG_READ: {
		struct pynq_sdr_reg_io rio;

		if (copy_from_user(&rio, (const void __user *)arg, sizeof(rio)))
			return -EFAULT;
		if ((rio.offset & 0x3U) != 0U || rio.offset > SDR_REG_MAX_OFFSET)
			return -EINVAL;

		mutex_lock(&pynq_sdr_inst_lock);
		priv = pynq_sdr_active;
		if (!priv || priv->instance_id != ctx->instance_id) {
			mutex_unlock(&pynq_sdr_inst_lock);
			return -ENODEV;
		}
		raw_spin_lock_irqsave(&priv->reg_lock, flags);
		rio.value = readl(priv->axi_base + rio.offset);
		raw_spin_unlock_irqrestore(&priv->reg_lock, flags);
		mutex_unlock(&pynq_sdr_inst_lock);

		if (copy_to_user((void __user *)arg, &rio, sizeof(rio)))
			return -EFAULT;
		return 0;
	}

	case PYNQ_SDR_IOC_REG_WRITE: {
		struct pynq_sdr_reg_io rio;

		if (copy_from_user(&rio, (const void __user *)arg, sizeof(rio)))
			return -EFAULT;
		if ((rio.offset & 0x3U) != 0U || rio.offset > SDR_REG_MAX_OFFSET ||
		    rio.offset == SDR_REG_ID || rio.offset == SDR_REG_STATUS ||
		    rio.offset == SDR_REG_CLK_COUNT ||
		    rio.offset == SDR_REG_RING_BASE ||
		    rio.offset == SDR_REG_RING_MASK ||
		    rio.offset == SDR_REG_WR_OFFSET ||
		    rio.offset == SDR_REG_BURST_COUNT)
			return -EINVAL;

		mutex_lock(&pynq_sdr_inst_lock);
		priv = pynq_sdr_active;
		if (!priv || priv->instance_id != ctx->instance_id) {
			mutex_unlock(&pynq_sdr_inst_lock);
			return -ENODEV;
		}
		if (rio.offset == SDR_REG_CTRL && (rio.value & SDR_CTRL_SOFT_RESET))
			pynq_sdr_quiesce_dma(priv);
		raw_spin_lock_irqsave(&priv->reg_lock, flags);
		writel(rio.value, priv->axi_base + rio.offset);
		raw_spin_unlock_irqrestore(&priv->reg_lock, flags);
		mutex_unlock(&pynq_sdr_inst_lock);
		return 0;
	}

	default:
		return -ENOTTY;
	}
}

static const struct file_operations pynq_sdr_fops = {
	.owner          = THIS_MODULE,
	.open           = pynq_sdr_open,
	.release        = pynq_sdr_release,
	.poll           = pynq_sdr_poll,
	.mmap           = pynq_sdr_mmap,
	.unlocked_ioctl = pynq_sdr_ioctl,
	.llseek         = noop_llseek,
};

static int pynq_sdr_configure_fclk1(struct device *dev,
				    struct pynq_sdr_ring_priv *priv)
{
	struct clk *armpll, *div1, *div0, *mux;
	unsigned long rate;
	int ret;

	priv->axi_clk = devm_clk_get_enabled(dev, "s_axi_aclk");
	if (IS_ERR(priv->axi_clk))
		return dev_err_probe(dev, PTR_ERR(priv->axi_clk),
				     "failed to enable s_axi_aclk\n");

	priv->sdr_clk = devm_clk_get(dev, "sdr_clk");
	if (IS_ERR(priv->sdr_clk))
		return dev_err_probe(dev, PTR_ERR(priv->sdr_clk),
				     "failed to get sdr_clk (fclk1)\n");

	/*
	 * Zynq FCLK muxes register with CLK_SET_RATE_NO_REPARENT. Reparent
	 * fclk1_mux (fclk1 -> fclk1_div1 -> fclk1_div0 -> fclk1_mux) to ARMPLL
	 * (1300 MHz) so 1300 MHz / 20 yields an exact 65,000,000 Hz clock.
	 */
	armpll = devm_clk_get_optional(dev, "armpll");
	if (IS_ERR(armpll))
		return dev_err_probe(dev, PTR_ERR(armpll),
				     "failed to get armpll\n");
	if (armpll) {
		div1 = clk_get_parent(priv->sdr_clk);
		div0 = div1 ? clk_get_parent(div1) : NULL;
		mux = div0 ? clk_get_parent(div0) : NULL;
		if (mux) {
			ret = clk_set_parent(mux, armpll);
			if (ret)
				return dev_err_probe(dev, ret,
						     "failed to reparent fclk1_mux to armpll\n");
		}
	}

	ret = clk_set_rate(priv->sdr_clk, SDR_TARGET_FCLK1_HZ);
	if (ret)
		return dev_err_probe(dev, ret,
				     "failed to set FCLK1 rate to %lu Hz\n",
				     SDR_TARGET_FCLK1_HZ);

	ret = clk_prepare_enable(priv->sdr_clk);
	if (ret)
		return dev_err_probe(dev, ret, "failed to enable sdr_clk\n");

	rate = clk_get_rate(priv->sdr_clk);
	if (rate != SDR_TARGET_FCLK1_HZ) {
		clk_disable_unprepare(priv->sdr_clk);
		return dev_err_probe(dev, -EINVAL,
				     "unexpected FCLK1 rate %lu Hz (expected %lu Hz)\n",
				     rate, SDR_TARGET_FCLK1_HZ);
	}
	return 0;
}

static int pynq_sdr_configure_afi0(struct device *dev,
				   struct pynq_sdr_ring_priv *priv)
{
	u32 rd_ctrl, wr_ctrl;
	int ret;

	priv->slcr = syscon_regmap_lookup_by_phandle(dev->of_node, "syscon");
	if (IS_ERR(priv->slcr))
		return dev_err_probe(dev, PTR_ERR(priv->slcr),
				     "failed to lookup SLCR syscon\n");

	/*
	 * Per AMD UG585, S_AXI_HP0 (AFI0) AXI/interconnect resets reside in
	 * SLCR.FPGA_RST_CTRL (0x240) and must be cleared before accessing AFI0
	 * registers at 0xF8008000; also ensure 0x24C bit 0 stays deasserted.
	 */
	ret = regmap_update_bits(priv->slcr, SLCR_FPGA_RST_CTRL_OFF,
				 SLCR_FPGA_AFI0_RST_MASK, 0U);
	if (ret)
		return ret;
	ret = regmap_update_bits(priv->slcr, SLCR_AWDT_RST_CTRL_OFF, 0x1U, 0U);
	if (ret)
		return ret;

	/* Configure S_AXI_HP0 (AFI0) read & write channels for 64-bit width (bit 0 = 0) */
	rd_ctrl = readl(priv->afi0_base + AFI_RDCHAN_CTRL_OFF);
	rd_ctrl &= ~AFI_FABRIC_WIDTH_32B;
	writel(rd_ctrl, priv->afi0_base + AFI_RDCHAN_CTRL_OFF);

	wr_ctrl = readl(priv->afi0_base + AFI_WRCHAN_CTRL_OFF);
	wr_ctrl &= ~AFI_FABRIC_WIDTH_32B;
	writel(wr_ctrl, priv->afi0_base + AFI_WRCHAN_CTRL_OFF);

	rd_ctrl = readl(priv->afi0_base + AFI_RDCHAN_CTRL_OFF);
	wr_ctrl = readl(priv->afi0_base + AFI_WRCHAN_CTRL_OFF);
	if ((rd_ctrl & AFI_FABRIC_WIDTH_32B) || (wr_ctrl & AFI_FABRIC_WIDTH_32B))
		return dev_err_probe(dev, -EIO,
				     "AFI0 64-bit width config failed (rd=0x%x wr=0x%x)\n",
				     rd_ctrl, wr_ctrl);

	return 0;
}

static int pynq_sdr_ring_probe(struct platform_device *pdev)
{
	struct device *dev = &pdev->dev;
	struct pynq_sdr_ring_priv *priv;
	struct device_node *mem_np;
	struct resource mem_res;
	struct timespec64 now;
	int ret;

	priv = devm_kzalloc(dev, sizeof(*priv), GFP_KERNEL);
	if (!priv)
		return -ENOMEM;

	priv->dev = dev;
	raw_spin_lock_init(&priv->reg_lock);
	atomic64_set(&priv->irq_count, 0);

	mem_np = of_parse_phandle(dev->of_node, "memory-region", 0);
	if (!mem_np)
		return dev_err_probe(dev, -ENODEV, "missing memory-region phandle\n");
	ret = of_address_to_resource(mem_np, 0, &mem_res);
	of_node_put(mem_np);
	if (ret)
		return dev_err_probe(dev, ret, "failed to parse memory-region\n");

	priv->ring_phys = mem_res.start;
	priv->ring_size = resource_size(&mem_res);
	if ((priv->ring_phys & ~PAGE_MASK) || (priv->ring_size & ~PAGE_MASK) ||
	    priv->ring_phys < 0x1c000000ULL ||
	    priv->ring_phys + priv->ring_size > 0x1e000000ULL)
		return dev_err_probe(dev, -EINVAL,
				     "unexpected sdr_dma_ring region %pa size %pa\n",
				     &priv->ring_phys, &priv->ring_size);

	priv->axi_base = devm_platform_ioremap_resource_byname(pdev, "axi_ctrl");
	if (IS_ERR(priv->axi_base))
		return PTR_ERR(priv->axi_base);

	priv->afi0_base = devm_platform_ioremap_resource_byname(pdev, "afi0");
	if (IS_ERR(priv->afi0_base))
		return PTR_ERR(priv->afi0_base);

	ret = pynq_sdr_configure_fclk1(dev, priv);
	if (ret)
		return ret;

	ret = pynq_sdr_configure_afi0(dev, priv);
	if (ret)
		goto err_clk;

	udelay(5);
	priv->hw_id = readl(priv->axi_base + SDR_REG_ID);
	if (priv->hw_id != PYNQ_SDR_RING_MAGIC_ID) {
		ret = dev_err_probe(dev, -ENODEV,
				    "unexpected SDR ID 0x%08x (expected 0x%08x)\n",
				    priv->hw_id, PYNQ_SDR_RING_MAGIC_ID);
		goto err_clk;
	}

	/* Quiesce DMA and initialize hardware PHC to current CLOCK_REALTIME */
	writel(0U, priv->axi_base + SDR_REG_CTRL);
	writel(SDR_CTRL_SOFT_RESET, priv->axi_base + SDR_REG_CTRL);
	writel(0U, priv->axi_base + SDR_REG_IRQ_EN);
	writel(SDR_IRQ_ALL, priv->axi_base + SDR_REG_IRQ_STAT);
	writel((u32)priv->ring_phys, priv->axi_base + SDR_REG_RING_BASE);
	writel(((u32)priv->ring_size - 1U) & ~0x7fU,
	       priv->axi_base + SDR_REG_RING_MASK);
	writel(SDR_NOMINAL_ADDEND, priv->axi_base + SDR_REG_PTP_ADDEND);
	ktime_get_real_ts64(&now);
	pynq_sdr_write_ptp_ns_locked(priv, (u64)timespec64_to_ns(&now));

	priv->irq = platform_get_irq(pdev, 0);
	if (priv->irq < 0) {
		ret = priv->irq;
		goto err_clk;
	}

	ret = devm_request_threaded_irq(dev, priv->irq,
					pynq_sdr_isr_hard,
					pynq_sdr_isr_thread,
					IRQF_ONESHOT,
					dev_name(dev), priv);
	if (ret) {
		dev_err_probe(dev, ret, "failed to request IRQ %d\n", priv->irq);
		goto err_clk;
	}

	priv->ptp_info.owner = THIS_MODULE;
	strscpy(priv->ptp_info.name, "pynq-sdr-phc", sizeof(priv->ptp_info.name));
	priv->ptp_info.max_adj = 50000000;
	priv->ptp_info.adjfine = pynq_sdr_ptp_adjfine;
	priv->ptp_info.adjtime = pynq_sdr_ptp_adjtime;
	priv->ptp_info.gettime64 = pynq_sdr_ptp_gettime64;
	priv->ptp_info.settime64 = pynq_sdr_ptp_settime64;

	priv->ptp_clk = ptp_clock_register(&priv->ptp_info, dev);
	if (IS_ERR(priv->ptp_clk)) {
		ret = dev_err_probe(dev, PTR_ERR(priv->ptp_clk),
				    "failed to register PTP clock\n");
		priv->ptp_clk = NULL;
		goto err_clk;
	}

	mutex_lock(&pynq_sdr_inst_lock);
	if (pynq_sdr_active) {
		mutex_unlock(&pynq_sdr_inst_lock);
		ret = -EBUSY;
		goto err_ptp;
	}
	priv->instance_id = pynq_sdr_next_inst_id++;
	pynq_sdr_active = priv;
	mutex_unlock(&pynq_sdr_inst_lock);

	priv->miscdev.minor = MISC_DYNAMIC_MINOR;
	priv->miscdev.name = "pynq-sdr-ring";
	priv->miscdev.fops = &pynq_sdr_fops;
	priv->miscdev.parent = dev;

	ret = misc_register(&priv->miscdev);
	if (ret) {
		dev_err_probe(dev, ret, "failed to register /dev/pynq-sdr-ring\n");
		goto err_active;
	}
	priv->misc_registered = true;
	platform_set_drvdata(pdev, priv);

	dev_info(dev,
		 "probed OpenXC7 SDR ring ('SDR1', FCLK1=%lu Hz, ring=%pa+%pa, AFI0=64-bit, ptp%d, irq=%d)\n",
		 clk_get_rate(priv->sdr_clk), &priv->ring_phys, &priv->ring_size,
		 priv->ptp_clk ? ptp_clock_index(priv->ptp_clk) : -1, priv->irq);
	return 0;

err_active:
	mutex_lock(&pynq_sdr_inst_lock);
	pynq_sdr_active = NULL;
	mutex_unlock(&pynq_sdr_inst_lock);
err_ptp:
	if (priv->ptp_clk)
		ptp_clock_unregister(priv->ptp_clk);
err_clk:
	clk_disable_unprepare(priv->sdr_clk);
	return ret;
}

static void pynq_sdr_ring_remove(struct platform_device *pdev)
{
	struct pynq_sdr_ring_priv *priv = platform_get_drvdata(pdev);
	unsigned long flags;

	/*
	 * Unpublish instance under pynq_sdr_inst_lock FIRST so all in-flight
	 * ioctls drain and no subsequent fops call can re-enable DMA.
	 */
	mutex_lock(&pynq_sdr_inst_lock);
	pynq_sdr_active = NULL;
	mutex_unlock(&pynq_sdr_inst_lock);

	pynq_sdr_quiesce_dma(priv);
	raw_spin_lock_irqsave(&priv->reg_lock, flags);
	writel(0U, priv->axi_base + SDR_REG_IRQ_EN);
	writel(SDR_IRQ_ALL, priv->axi_base + SDR_REG_IRQ_STAT);
	(void)readl(priv->axi_base + SDR_REG_IRQ_STAT);
	raw_spin_unlock_irqrestore(&priv->reg_lock, flags);

	wake_up_interruptible_all(&pynq_sdr_wq);

	if (priv->misc_registered)
		misc_deregister(&priv->miscdev);
	if (priv->ptp_clk)
		ptp_clock_unregister(priv->ptp_clk);

	/* Free IRQ before stopping sdr_clk (which clocks both GP0 and HP0) */
	devm_free_irq(&pdev->dev, priv->irq, priv);
	clk_disable_unprepare(priv->sdr_clk);
}

static const struct of_device_id pynq_sdr_ring_of_match[] = {
	{ .compatible = "openxc7,pynq-z1-sdr-ring-1.0" },
	{ }
};
MODULE_DEVICE_TABLE(of, pynq_sdr_ring_of_match);

static struct platform_driver pynq_sdr_ring_driver = {
	.probe  = pynq_sdr_ring_probe,
	.remove = pynq_sdr_ring_remove,
	.driver = {
		.name           = "pynq-sdr-ring",
		.of_match_table = pynq_sdr_ring_of_match,
	},
};
module_platform_driver(pynq_sdr_ring_driver);

MODULE_DESCRIPTION("Zynq-7000 DIY FPGA SDR S_AXI_HP0 ring DMA and PHC driver");
MODULE_LICENSE("GPL");
