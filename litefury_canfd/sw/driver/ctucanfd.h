/* SPDX-License-Identifier: GPL-2.0-or-later */
/*******************************************************************************
 *
 * CTU CAN FD IP Core
 *
 * Copyright (C) 2015-2018 Ondrej Ille <ondrej.ille@gmail.com> FEE CTU
 * Copyright (C) 2018-2021 Ondrej Ille <ondrej.ille@gmail.com> self-funded
 * Copyright (C) 2018-2019 Martin Jerabek <martin.jerabek01@gmail.com> FEE CTU
 * Copyright (C) 2018-2021 Pavel Pisa <pisa@cmp.felk.cvut.cz> FEE CTU/self-funded
 *
 * Project advisors:
 *     Jiri Novak <jnovak@fel.cvut.cz>
 *     Pavel Pisa <pisa@cmp.felk.cvut.cz>
 *
 * Department of Measurement         (http://meas.fel.cvut.cz/)
 * Faculty of Electrical Engineering (http://www.fel.cvut.cz)
 * Czech Technical University        (http://www.cvut.cz/)
 ******************************************************************************/

#ifndef __CTUCANFD__
#define __CTUCANFD__

#include <linux/netdevice.h>
#include <linux/can/rx-offload.h>
#include <linux/can/dev.h>
#include <linux/list.h>
#include <linux/seqlock.h>
#include <linux/timer.h>
#include <linux/workqueue.h>

#include "ctucanfd_compat.h"

enum ctu_can_fd_can_registers;

/* Version of this out-of-tree copy (mainline driver of Linux 7.0 plus the
 * changes listed in the README of litefury_canfd); also the DKMS version.
 */
#define CTUCANFD_FPGA2_VERSION "7.1.4"

#define CTUCAN_MAX_TXTB 8

struct ctucan_priv {
	struct can_priv can; /* must be first member! */

	void __iomem *mem_base;
	u32 (*read_reg)(struct ctucan_priv *priv,
			enum ctu_can_fd_can_registers reg);
	void (*write_reg)(struct ctucan_priv *priv,
			  enum ctu_can_fd_can_registers reg, u32 val);

	unsigned int txb_head;
	unsigned int txb_tail;
	u32 txb_prio;
	unsigned int ntxbufs;
	spinlock_t tx_lock; /* spinlock to serialize allocation and processing of TX buffers */

	struct napi_struct napi;
	struct device *dev;
	struct clk *can_clk;

	int irq_flags;
	unsigned long drv_flags;

	u32 rxfrm_first_word;

	/* The interrupt handler only quiets the core and schedules the poll,
	 * which does everything and enables these sources again when it is
	 * through. ext_irq: the bus glue owns the interrupt and calls
	 * ctucan_irq_event() for the cores whose line is up.
	 */
	u32 int_ena;
	bool ext_irq;

	/* Transmitted frames are completed in the poll, in start-of-frame
	 * order with the received ones. tx_ok buffers from txb_tail on are
	 * known to be through, with these timestamps (counter values); only
	 * the poll touches them. txdone_words: the card has a word for each
	 * buffer that tells both in one read (tx_seq is its count field when
	 * last read).
	 */
	unsigned int tx_ok;
	u64 tx_ok_ts[CTUCAN_MAX_TXTB];
	bool txdone_words;
	u8 tx_seq[CTUCAN_MAX_TXTB];
	/* A frame that is not through tx_timeout_ms after it was queued is
	 * aborted (ctucan_tx_timer): when each buffer was given its frame, in
	 * jiffies, and which have been told to abort; under tx_lock.
	 */
	struct timer_list tx_timer;
	unsigned long tx_stamp[CTUCAN_MAX_TXTB];
	u32 tx_aborted;
	/* ... and both kinds are handed to the stack through this queue, which
	 * has its own NAPI instance. Only the poll puts frames into it.
	 */
	struct can_rx_offload offload;

	/* Bus errors still to be reported in the kernel log after a start
	 * (ctucan_berr_diag); the bus error interrupt is masked at zero.
	 */
	unsigned int berr_log_left;

	/* Hardware timestamping: set when the TX timestamp capture block
	 * (LiteFury CAN FD card, offset 0x1000 in the core window) is found.
	 * hwts_rate is the timestamp counter frequency in Hz.
	 */
	bool hwts;
	u32 hwts_rate;

	/* The card's counter against this host's clock, so that hardware
	 * timestamps are host time (ctucan_ts_sample): the counter was
	 * ts_count at ts_real (CLOCK_REALTIME, ns) and ts_mono
	 * (CLOCK_MONOTONIC), and host time gains ts_ppb on it.
	 */
	seqlock_t ts_lock;
	struct delayed_work ts_work;
	u64 ts_count;
	s64 ts_real;
	s64 ts_mono;
	s32 ts_ppb;
	u32 ts_rtt_min;
	bool ts_valid;
	bool ts_rate_ok;

	struct list_head peers_on_pdev;
};

/**
 * ctucan_probe_common - Device type independent registration call
 *
 * This function does all the memory allocation and registration for the CAN
 * device.
 *
 * @dev:	Handle to the generic device structure
 * @addr:	Base address of CTU CAN FD core address
 * @irq:	Interrupt number
 * @ntxbufs:	Number of implemented Tx buffers
 * @can_clk_rate: Clock rate, if 0 then clock are taken from device node
 * @pm_enable_call: Whether pm_runtime_enable should be called
 * @set_drvdata_fnc: Function to set network driver data for physical device
 *
 * Return: 0 on success and failure value on error
 */
int ctucan_probe_common(struct device *dev, void __iomem *addr,
			int irq, unsigned int ntxbufs,
			unsigned long can_clk_rate,
			int pm_enable_call,
			void (*set_drvdata_fnc)(struct device *dev,
						struct net_device *ndev));

/* For glue that owns the interrupt (priv->ext_irq): this core's line is up */
void ctucan_irq_event(struct net_device *ndev);

int ctucan_suspend(struct device *dev) __maybe_unused;
int ctucan_resume(struct device *dev) __maybe_unused;

#endif /*__CTUCANFD__*/
