/* SPDX-License-Identifier: GPL-2.0-only WITH Linux-syscall-note */
#ifndef _PYNQ_SDR_RING_UAPI_H
#define _PYNQ_SDR_RING_UAPI_H

#include <linux/ioctl.h>
#include <linux/types.h>

#define PYNQ_SDR_RING_MAGIC_ID  0x53445231U /* "SDR1" */

struct pynq_sdr_ring_info {
	__u32 hw_id;
	__u32 fclk1_hz;
	__u32 ring_phys_base;
	__u32 ring_size_bytes;
	__u32 afi0_rdchan_ctrl;
	__u32 afi0_wrchan_ctrl;
	__s32 phc_index;
	__u32 reserved;
};

struct pynq_sdr_ring_start {
	__u32 ring_size_bytes;
	__u32 target_bursts;
	__u32 rate_div;
	__u32 oneshot;
};

struct pynq_sdr_ring_status {
	__u32 status_reg;
	__u32 wr_offset;
	__u32 burst_count;
	__u32 clk_counter;
	__u64 irq_count;
	__u64 ptp_ns;
};

struct pynq_sdr_reg_io {
	__u32 offset;
	__u32 value;
};

#define PYNQ_SDR_IOC_MAGIC       'S'
#define PYNQ_SDR_IOC_GET_INFO    _IOR(PYNQ_SDR_IOC_MAGIC, 0x01, struct pynq_sdr_ring_info)
#define PYNQ_SDR_IOC_START       _IOW(PYNQ_SDR_IOC_MAGIC, 0x02, struct pynq_sdr_ring_start)
#define PYNQ_SDR_IOC_STOP        _IO(PYNQ_SDR_IOC_MAGIC,  0x03)
#define PYNQ_SDR_IOC_GET_STATUS  _IOR(PYNQ_SDR_IOC_MAGIC, 0x04, struct pynq_sdr_ring_status)
#define PYNQ_SDR_IOC_REG_READ    _IOWR(PYNQ_SDR_IOC_MAGIC, 0x05, struct pynq_sdr_reg_io)
#define PYNQ_SDR_IOC_REG_WRITE   _IOW(PYNQ_SDR_IOC_MAGIC, 0x06, struct pynq_sdr_reg_io)

#endif /* _PYNQ_SDR_RING_UAPI_H */
