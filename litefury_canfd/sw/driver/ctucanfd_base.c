// SPDX-License-Identifier: GPL-2.0-or-later
/*******************************************************************************
 *
 * CTU CAN FD IP Core
 *
 * Copyright (C) 2015-2018 Ondrej Ille <ondrej.ille@gmail.com> FEE CTU
 * Copyright (C) 2018-2021 Ondrej Ille <ondrej.ille@gmail.com> self-funded
 * Copyright (C) 2018-2019 Martin Jerabek <martin.jerabek01@gmail.com> FEE CTU
 * Copyright (C) 2018-2022 Pavel Pisa <pisa@cmp.felk.cvut.cz> FEE CTU/self-funded
 *
 * Project advisors:
 *     Jiri Novak <jnovak@fel.cvut.cz>
 *     Pavel Pisa <pisa@cmp.felk.cvut.cz>
 *
 * Department of Measurement         (http://meas.fel.cvut.cz/)
 * Faculty of Electrical Engineering (http://www.fel.cvut.cz)
 * Czech Technical University        (http://www.cvut.cz/)
 ******************************************************************************/

#include <linux/clk.h>
#include <linux/errno.h>
#include <linux/ethtool.h>
#include <linux/init.h>
#include <linux/bitfield.h>
#include <linux/interrupt.h>
#include <linux/io.h>
#include <linux/kernel.h>
#include <linux/ktime.h>
#include <linux/math64.h>
#include <linux/module.h>
#include <linux/skbuff.h>
#include <linux/string.h>
#include <linux/types.h>
#include <linux/can/error.h>
#include <linux/pm_runtime.h>
#include <linux/seqlock.h>
#include <linux/workqueue.h>

#include "ctucanfd.h"
#include "ctucanfd_kregs.h"
#include "ctucanfd_kframe.h"

#ifdef DEBUG
#define  ctucan_netdev_dbg(ndev, args...) \
		netdev_dbg(ndev, args)
#else
#define ctucan_netdev_dbg(...) do { } while (0)
#endif

#define CTUCANFD_ID 0xCAFD

/* TX buffer rotation:
 * - when a buffer transitions to empty state, rotate order and priorities
 * - if more buffers seem to transition at the same time, rotate by the number of buffers
 * - it may be assumed that buffers transition to empty state in FIFO order (because we manage
 *   priorities that way)
 * - at frame filling, do not rotate anything, just increment buffer modulo counter
 */

#define CTUCANFD_FLAG_RX_FFW_BUFFERED	1

/* TX timestamp capture block (LiteFury CAN FD card addition, outside the
 * CTU core's own register map). Reads at these offsets never reach the core.
 */
#define CTUCANFD_TSCAP_ID		0x1000
#define CTUCANFD_TSCAP_RATE		0x1004
#define CTUCANFD_TSCAP_NBUF		0x1008
#define CTUCANFD_TSCAP_FEAT		0x100C
#define CTUCANFD_TSCAP_FEAT_TXDONE	BIT(0)
#define CTUCANFD_TSCAP_TXTB_LO(i)	(0x1010 + 8 * (i))
#define CTUCANFD_TSCAP_TXTB_HI(i)	(0x1014 + 8 * (i))
/* One word for each TXT buffer: the low bits of its timestamp latch and a
 * count of the frames transmitted from it, which change together.
 */
#define CTUCANFD_TSCAP_TXDONE(i)	(0x1040 + 4 * (i))
#define CTUCANFD_TSCAP_TXDONE_TS_BITS	28
#define CTUCANFD_TSCAP_MAGIC		0x54534C46	/* "TSLF" */

#define CTUCAN_STATE_TO_TEXT_ENTRY(st) \
		[st] = #st

enum ctucan_txtb_status {
	TXT_NOT_EXIST       = 0x0,
	TXT_RDY             = 0x1,
	TXT_TRAN            = 0x2,
	TXT_ABTP            = 0x3,
	TXT_TOK             = 0x4,
	TXT_ERR             = 0x6,
	TXT_ABT             = 0x7,
	TXT_ETY             = 0x8,
};

enum ctucan_txtb_command {
	TXT_CMD_SET_EMPTY   = 0x01,
	TXT_CMD_SET_READY   = 0x02,
	TXT_CMD_SET_ABORT   = 0x04
};

/* Bus errors reported in the kernel log after each start, see ctucan_berr_diag().
 * 0 = off (the default; the code has not been run on hardware yet). Set it to
 * e.g. 16 and rebuild to find out why a node acknowledges nothing.
 */
#define CTUCAN_BERR_LOG 0

/* A frame that nobody acknowledges is sent again and again for as long as the
 * interface is up (a node that is error passive goes on trying, that is CAN).
 * On a port without a node the four buffers and the queue behind them fill up
 * with such frames, further writes fail with ENOBUFS, and whatever is still
 * waiting goes out when a node does turn up, however old it is by then. With
 * this set, a frame that is not through this long after it was queued is
 * aborted and dropped: counted in tx_aborted_errors, and reported to sockets
 * that ask for error frames as CAN_ERR_TX_TIMEOUT. 0: never.
 */
static unsigned int tx_timeout_ms = 10;
module_param(tx_timeout_ms, uint, 0644);
MODULE_PARM_DESC(tx_timeout_ms,
		 "Abort a frame that has not been transmitted this long after it was queued, ms (0: never)");

static const struct can_bittiming_const ctu_can_fd_bit_timing_max = {
	.name = "ctu_can_fd",
	.tseg1_min = 2,
	.tseg1_max = 190,
	.tseg2_min = 1,
	.tseg2_max = 63,
	.sjw_max = 31,
	.brp_min = 1,
	.brp_max = 8,
	.brp_inc = 1,
};

static const struct can_bittiming_const ctu_can_fd_bit_timing_data_max = {
	.name = "ctu_can_fd",
	.tseg1_min = 2,
	.tseg1_max = 94,
	.tseg2_min = 1,
	.tseg2_max = 31,
	.sjw_max = 31,
	.brp_min = 1,
	.brp_max = 2,
	.brp_inc = 1,
};

static const char * const ctucan_state_strings[CAN_STATE_MAX] = {
	CTUCAN_STATE_TO_TEXT_ENTRY(CAN_STATE_ERROR_ACTIVE),
	CTUCAN_STATE_TO_TEXT_ENTRY(CAN_STATE_ERROR_WARNING),
	CTUCAN_STATE_TO_TEXT_ENTRY(CAN_STATE_ERROR_PASSIVE),
	CTUCAN_STATE_TO_TEXT_ENTRY(CAN_STATE_BUS_OFF),
	CTUCAN_STATE_TO_TEXT_ENTRY(CAN_STATE_STOPPED),
	CTUCAN_STATE_TO_TEXT_ENTRY(CAN_STATE_SLEEPING)
};

static void ctucan_write32_le(struct ctucan_priv *priv,
			      enum ctu_can_fd_can_registers reg, u32 val)
{
	iowrite32(val, priv->mem_base + reg);
}

static void ctucan_write32_be(struct ctucan_priv *priv,
			      enum ctu_can_fd_can_registers reg, u32 val)
{
	iowrite32be(val, priv->mem_base + reg);
}

static u32 ctucan_read32_le(struct ctucan_priv *priv,
			    enum ctu_can_fd_can_registers reg)
{
	return ioread32(priv->mem_base + reg);
}

static u32 ctucan_read32_be(struct ctucan_priv *priv,
			    enum ctu_can_fd_can_registers reg)
{
	return ioread32be(priv->mem_base + reg);
}

static void ctucan_write32(struct ctucan_priv *priv, enum ctu_can_fd_can_registers reg, u32 val)
{
	priv->write_reg(priv, reg, val);
}

static u32 ctucan_read32(struct ctucan_priv *priv, enum ctu_can_fd_can_registers reg)
{
	return priv->read_reg(priv, reg);
}

/* Hardware timestamps as host time
 *
 * The card stamps the start of every frame with a free-running counter. What
 * a socket gets as the hardware time of a frame is this host's time
 * (CLOCK_REALTIME) for that count: the counter is read four times a second,
 * each reading between two readings of the host's clock, and a line is kept
 * through those. A reading is a round trip to the card (5 us through
 * Thunderbolt) and is taken to have happened in its middle, so the host time
 * given is off by a fixed part of that at most, and by much less from one
 * frame to the next.
 */
#define CTUCAN_TS_PERIOD_MS	250
#define CTUCAN_TS_STEP_NS	1000000		/* off by more: the host's clock has been set */
#define CTUCAN_TS_MAX_PPB	500000
#define CTUCAN_TS_MAX_COUNTS	(1ULL << 48)	/* keeps the arithmetic in 64 bits whatever is read */

static u64 ctucan_counts_to_ns(struct ctucan_priv *priv, u64 counts)
{
	if (counts > CTUCAN_TS_MAX_COUNTS)
		counts = CTUCAN_TS_MAX_COUNTS;
	return mul_u64_u32_div(counts, NSEC_PER_SEC, priv->hwts_rate);
}

/* ns from counter value @ref to counter value @count, either way round */
static s64 ctucan_counts_between(struct ctucan_priv *priv, u64 count, u64 ref)
{
	if (count >= ref)
		return ctucan_counts_to_ns(priv, count - ref);
	return -(s64)ctucan_counts_to_ns(priv, ref - count);
}

/* what a clock that gains @ppb gains in @ns */
static s64 ctucan_ts_gain(s64 ns, s32 ppb)
{
	return div_s64(div_s64(ns, 1000) * ppb, 1000000);
}

/**
 * ctucan_hwts_to_ktime() - The host's time for a hardware timestamp
 * @priv:	Pointer to private data
 * @ts:		64-bit free-running counter value captured by the core
 *
 * Return: CLOCK_REALTIME for that count; before the counter has been read
 *	   against the clock (never while the interface is up), the count in ns.
 */
static ktime_t ctucan_hwts_to_ktime(struct ctucan_priv *priv, u64 ts)
{
	unsigned int seq;
	u64 count;
	s64 real, d;
	s32 ppb;
	bool valid;

	do {
		seq = read_seqbegin(&priv->ts_lock);
		valid = priv->ts_valid;
		count = priv->ts_count;
		real = priv->ts_real;
		ppb = priv->ts_ppb;
	} while (read_seqretry(&priv->ts_lock, seq));

	if (!valid)
		return ns_to_ktime(ctucan_counts_to_ns(priv, ts));
	d = ctucan_counts_between(priv, ts, count);
	return ns_to_ktime(real + d + ctucan_ts_gain(d, ppb));
}

/**
 * ctucan_ts_unwrap() - The whole count for the low bits of a recent one
 * @priv:	Pointer to private data
 * @low:	The low @bits bits of a count taken in the last seconds
 * @bits:	How many
 * @ts:		The count
 *
 * Return: false if the counter has not been read against the clock yet
 */
static bool ctucan_ts_unwrap(struct ctucan_priv *priv, u32 low, unsigned int bits, u64 *ts)
{
	const u64 span = 1ULL << bits;
	unsigned int seq;
	u64 count, now;
	s64 mono, since;
	bool valid;

	do {
		seq = read_seqbegin(&priv->ts_lock);
		valid = priv->ts_valid;
		count = priv->ts_count;
		mono = priv->ts_mono;
	} while (read_seqretry(&priv->ts_lock, seq));

	if (!valid)
		return false;
	since = clamp_t(s64, (s64)ktime_get_ns() - mono, 0, 1LL << 40);
	now = count + mul_u64_u32_div(since, priv->hwts_rate, NSEC_PER_SEC);
	*ts = (now & ~(span - 1)) | low;
	/* it is of the past; the margin is for how well "now" is known */
	if (*ts > now + (span >> 4))
		*ts -= span;
	return true;
}

/**
 * ctucan_ts_sample() - Read the counter against the host's clock
 * @priv:	Pointer to private data
 *
 * Called from one place at a time: the open, then the work.
 */
static void ctucan_ts_sample(struct ctucan_priv *priv)
{
	const bool first = !priv->ts_valid;
	unsigned long flags;
	s64 real = 0, mono = 0, rtt = S64_MAX;
	u32 low = 0, high = 0;
	u64 count;
	int i;

	if (first)
		high = ctucan_read32(priv, CTUCANFD_TIMESTAMP_HIGH);
	for (i = 0; i < 4; i++) {
		ktime_t t0, t1;
		s64 m, r;
		u32 l;

		local_irq_save(flags);
		t0 = ktime_get_real();
		l = ctucan_read32(priv, CTUCANFD_TIMESTAMP_LOW);
		t1 = ktime_get_real();
		m = ktime_get_ns();
		local_irq_restore(flags);
		r = ktime_to_ns(ktime_sub(t1, t0));
		if (r > 0 && r < rtt) {
			rtt = r;
			low = l;
			real = ktime_to_ns(t0) + r / 2;
			mono = m - r / 2;
		}
	}
	if (rtt > NSEC_PER_MSEC)
		return;
	/* the low word went around between the two readings of the high one */
	if (first && ctucan_read32(priv, CTUCANFD_TIMESTAMP_HIGH) != high)
		return;

	/* A reading that took longer than they mostly do says less about when
	 * it was. The shortest seen is let go of slowly, for a way to the
	 * card that has become longer.
	 */
	if (!priv->ts_rtt_min || rtt < priv->ts_rtt_min)
		priv->ts_rtt_min = rtt;
	else
		priv->ts_rtt_min += (priv->ts_rtt_min >> 6) + 1;
	if (!first && rtt > priv->ts_rtt_min + (priv->ts_rtt_min >> 2) + 500)
		return;

	if (first)
		count = (u64)high << 32 | low;
	else
		count = priv->ts_count + (u32)(low - (u32)priv->ts_count);

	write_seqlock_irqsave(&priv->ts_lock, flags);
	if (first) {
		priv->ts_real = real;
		priv->ts_valid = true;
	} else {
		const s64 d = ctucan_counts_between(priv, count, priv->ts_count);
		const s64 pred = priv->ts_real + d + ctucan_ts_gain(d, priv->ts_ppb);
		const s64 err = real - pred;
		s64 ppb = priv->ts_ppb;

		if (err > CTUCAN_TS_STEP_NS || err < -CTUCAN_TS_STEP_NS) {
			priv->ts_real = real;
		} else if (d < 50 * NSEC_PER_MSEC) {
			priv->ts_real = pred + err / 4;
		} else {
			if (!priv->ts_rate_ok) {
				/* the first rate: all of what the two readings say */
				ppb += div64_s64(err * NSEC_PER_SEC, d);
				priv->ts_real = real;
				priv->ts_rate_ok = true;
			} else {
				ppb += div64_s64(err * (NSEC_PER_SEC / 32), d);
				priv->ts_real = pred + err / 4;
			}
			priv->ts_ppb = clamp_t(s64, ppb, -CTUCAN_TS_MAX_PPB, CTUCAN_TS_MAX_PPB);
		}
	}
	priv->ts_count = count;
	priv->ts_mono = mono;
	write_sequnlock_irqrestore(&priv->ts_lock, flags);
}

static void ctucan_ts_work(struct work_struct *work)
{
	struct ctucan_priv *priv = container_of(to_delayed_work(work), struct ctucan_priv, ts_work);

	ctucan_ts_sample(priv);
	schedule_delayed_work(&priv->ts_work, msecs_to_jiffies(CTUCAN_TS_PERIOD_MS));
}

static void ctucan_write_txt_buf(struct ctucan_priv *priv, enum ctu_can_fd_can_registers buf_base,
				 u32 offset, u32 val)
{
	priv->write_reg(priv, buf_base + offset, val);
}

#define CTU_CAN_FD_TXTNF(priv) (!!FIELD_GET(REG_STATUS_TXNF, ctucan_read32(priv, CTUCANFD_STATUS)))
#define CTU_CAN_FD_ENABLED(priv) (!!FIELD_GET(REG_MODE_ENA, ctucan_read32(priv, CTUCANFD_MODE)))

/**
 * ctucan_state_to_str() - Converts CAN controller state code to corresponding text
 * @state:	CAN controller state code
 *
 * Return: Pointer to string representation of the error state
 */
static const char *ctucan_state_to_str(enum can_state state)
{
	const char *txt = NULL;

	if (state >= 0 && state < CAN_STATE_MAX)
		txt = ctucan_state_strings[state];
	return txt ? txt : "UNKNOWN";
}

/**
 * ctucan_reset() - Issues software reset request to CTU CAN FD
 * @ndev:	Pointer to net_device structure
 *
 * Return: 0 for success, -%ETIMEDOUT if CAN controller does not leave reset
 */
static int ctucan_reset(struct net_device *ndev)
{
	struct ctucan_priv *priv = netdev_priv(ndev);
	int i = 100;

	ctucan_write32(priv, CTUCANFD_MODE, REG_MODE_RST);
	clear_bit(CTUCANFD_FLAG_RX_FFW_BUFFERED, &priv->drv_flags);

	do {
		u16 device_id = FIELD_GET(REG_DEVICE_ID_DEVICE_ID,
					  ctucan_read32(priv, CTUCANFD_DEVICE_ID));

		if (device_id == 0xCAFD)
			return 0;
		if (!i--) {
			netdev_warn(ndev, "device did not leave reset\n");
			return -ETIMEDOUT;
		}
		usleep_range(100, 200);
	} while (1);
}

/**
 * ctucan_set_btr() - Sets CAN bus bit timing in CTU CAN FD
 * @ndev:	Pointer to net_device structure
 * @bt:		Pointer to Bit timing structure
 * @nominal:	True - Nominal bit timing, False - Data bit timing
 *
 * Return: 0 - OK, -%EPERM if controller is enabled
 */
static int ctucan_set_btr(struct net_device *ndev, struct can_bittiming *bt, bool nominal)
{
	struct ctucan_priv *priv = netdev_priv(ndev);
	int max_ph1_len = 31;
	u32 btr = 0;
	u32 prop_seg = bt->prop_seg;
	u32 phase_seg1 = bt->phase_seg1;

	if (CTU_CAN_FD_ENABLED(priv)) {
		netdev_err(ndev, "BUG! Cannot set bittiming - CAN is enabled\n");
		return -EPERM;
	}

	if (nominal)
		max_ph1_len = 63;

	/* The timing calculation functions have only constraints on tseg1, which is prop_seg +
	 * phase1_seg combined. tseg1 is then split in half and stored into prog_seg and phase_seg1.
	 * In CTU CAN FD, PROP is 6/7 bits wide but PH1 only 6/5, so we must re-distribute the
	 * values here.
	 */
	if (phase_seg1 > max_ph1_len) {
		prop_seg += phase_seg1 - max_ph1_len;
		phase_seg1 = max_ph1_len;
		bt->prop_seg = prop_seg;
		bt->phase_seg1 = phase_seg1;
	}

	if (nominal) {
		btr = FIELD_PREP(REG_BTR_PROP, prop_seg);
		btr |= FIELD_PREP(REG_BTR_PH1, phase_seg1);
		btr |= FIELD_PREP(REG_BTR_PH2, bt->phase_seg2);
		btr |= FIELD_PREP(REG_BTR_BRP, bt->brp);
		btr |= FIELD_PREP(REG_BTR_SJW, bt->sjw);

		ctucan_write32(priv, CTUCANFD_BTR, btr);
	} else {
		btr = FIELD_PREP(REG_BTR_FD_PROP_FD, prop_seg);
		btr |= FIELD_PREP(REG_BTR_FD_PH1_FD, phase_seg1);
		btr |= FIELD_PREP(REG_BTR_FD_PH2_FD, bt->phase_seg2);
		btr |= FIELD_PREP(REG_BTR_FD_BRP_FD, bt->brp);
		btr |= FIELD_PREP(REG_BTR_FD_SJW_FD, bt->sjw);

		ctucan_write32(priv, CTUCANFD_BTR_FD, btr);
	}

	return 0;
}

/**
 * ctucan_set_bittiming() - CAN set nominal bit timing routine
 * @ndev:	Pointer to net_device structure
 *
 * Return: 0 on success, -%EPERM on error
 */
static int ctucan_set_bittiming(struct net_device *ndev)
{
	struct ctucan_priv *priv = netdev_priv(ndev);
	struct can_bittiming *bt = &priv->can.bittiming;

	/* Note that bt may be modified here */
	return ctucan_set_btr(ndev, bt, true);
}

/**
 * ctucan_set_data_bittiming() - CAN set data bit timing routine
 * @ndev:	Pointer to net_device structure
 *
 * Return: 0 on success, -%EPERM on error
 */
static int ctucan_set_data_bittiming(struct net_device *ndev)
{
	struct ctucan_priv *priv = netdev_priv(ndev);
	struct can_bittiming *dbt = &ctucan_can_fd(priv)->data_bittiming;

	/* Note that dbt may be modified here */
	return ctucan_set_btr(ndev, dbt, false);
}

/**
 * ctucan_set_secondary_sample_point() - Sets secondary sample point in CTU CAN FD
 * @ndev:	Pointer to net_device structure
 *
 * Return: 0 on success, -%EPERM if controller is enabled
 */
static int ctucan_set_secondary_sample_point(struct net_device *ndev)
{
	struct ctucan_priv *priv = netdev_priv(ndev);
	struct can_bittiming *dbt = &ctucan_can_fd(priv)->data_bittiming;
	int ssp_offset = 0;
	u32 ssp_cfg = 0; /* No SSP by default */

	if (CTU_CAN_FD_ENABLED(priv)) {
		netdev_err(ndev, "BUG! Cannot set SSP - CAN is enabled\n");
		return -EPERM;
	}

	/* Use SSP for bit-rates above 1 Mbits/s */
	if (dbt->bitrate > 1000000) {
		/* Calculate SSP in minimal time quanta */
		ssp_offset = (priv->can.clock.freq / 1000) * dbt->sample_point / dbt->bitrate;

		if (ssp_offset > 127) {
			netdev_warn(ndev, "SSP offset saturated to 127\n");
			ssp_offset = 127;
		}

		ssp_cfg = FIELD_PREP(REG_TRV_DELAY_SSP_OFFSET, ssp_offset);
		ssp_cfg |= FIELD_PREP(REG_TRV_DELAY_SSP_SRC, 0x0);
	}

	ctucan_write32(priv, CTUCANFD_TRV_DELAY, ssp_cfg);

	return 0;
}

/**
 * ctucan_set_mode() - Sets CTU CAN FDs mode
 * @priv:	Pointer to private data
 * @mode:	Pointer to controller modes to be set
 */
static void ctucan_set_mode(struct ctucan_priv *priv, const struct can_ctrlmode *mode)
{
	u32 mode_reg = ctucan_read32(priv, CTUCANFD_MODE);

	mode_reg = (mode->flags & CAN_CTRLMODE_LOOPBACK) ?
			(mode_reg | REG_MODE_ILBP) :
			(mode_reg & ~REG_MODE_ILBP);

	mode_reg = (mode->flags & CAN_CTRLMODE_LISTENONLY) ?
			(mode_reg | REG_MODE_BMM) :
			(mode_reg & ~REG_MODE_BMM);

	mode_reg = (mode->flags & CAN_CTRLMODE_FD) ?
			(mode_reg | REG_MODE_FDE) :
			(mode_reg & ~REG_MODE_FDE);

	/* Self Test Mode: a transmitted frame is valid without a dominant ACK,
	 * which is what "presume-ack" means. (Mainline sets ACF, "acknowledge
	 * forbidden", which instead stops this node from sending ACK.)
	 */
	mode_reg = (mode->flags & CAN_CTRLMODE_PRESUME_ACK) ?
			(mode_reg | REG_MODE_STM) :
			(mode_reg & ~REG_MODE_STM);

	mode_reg = (mode->flags & CAN_CTRLMODE_FD_NON_ISO) ?
			(mode_reg | REG_MODE_NISOFD) :
			(mode_reg & ~REG_MODE_NISOFD);

	/* One shot mode supported indirectly via Retransmit limit */
	mode_reg &= ~FIELD_PREP(REG_MODE_RTRTH, 0xF);
	mode_reg = (mode->flags & CAN_CTRLMODE_ONE_SHOT) ?
			(mode_reg | REG_MODE_RTRLE) :
			(mode_reg & ~REG_MODE_RTRLE);

	/* Some bits fixed:
	 *   TSTM  - Off, User shall not be able to change REC/TEC by hand during operation
	 */
	mode_reg &= ~REG_MODE_TSTM;

	ctucan_write32(priv, CTUCANFD_MODE, mode_reg);
}

/**
 * ctucan_chip_start() - This routine starts the driver
 * @ndev:	Pointer to net_device structure
 *
 * Routine expects that chip is in reset state. It setups initial
 * Tx buffers for FIFO priorities, sets bittiming, enables interrupts,
 * switches core to operational mode and changes controller
 * state to %CAN_STATE_STOPPED.
 *
 * Return: 0 on success and failure value on error
 */
static int ctucan_chip_start(struct net_device *ndev)
{
	struct ctucan_priv *priv = netdev_priv(ndev);
	u32 int_ena, int_msk;
	u32 mode_reg;
	int err;
	unsigned int i;
	struct can_ctrlmode mode;

	priv->txb_prio = 0x01234567;
	priv->txb_head = 0;
	priv->txb_tail = 0;
	priv->tx_ok = 0;
	priv->tx_aborted = 0;
	/* the counts of frames transmitted go on over a reset of the core */
	if (priv->txdone_words) {
		for (i = 0; i < priv->ntxbufs; i++)
			priv->tx_seq[i] = ctucan_read32(priv, CTUCANFD_TSCAP_TXDONE(i)) >>
					  CTUCANFD_TSCAP_TXDONE_TS_BITS;
	}
	ctucan_write32(priv, CTUCANFD_TX_PRIORITY, priv->txb_prio);

	/* Configure bit-rates and ssp */
	err = ctucan_set_bittiming(ndev);
	if (err < 0)
		return err;

	err = ctucan_set_data_bittiming(ndev);
	if (err < 0)
		return err;

	err = ctucan_set_secondary_sample_point(ndev);
	if (err < 0)
		return err;

	/* RX timestamps at SOF (the TX capture block stamps SOF too), so both
	 * directions share one reference point. Must be set while disabled.
	 */
	if (priv->hwts)
		ctucan_write32(priv, CTUCANFD_RX_STATUS, REG_RX_STATUS_RTSOP);

	/* Configure modes */
	mode.flags = priv->can.ctrlmode;
	mode.mask = 0xFFFFFFFF;
	ctucan_set_mode(priv, &mode);

	/* Configure interrupts */
	int_ena = REG_INT_STAT_RBNEI |
		  REG_INT_STAT_TXBHCI |
		  REG_INT_STAT_EWLI |
		  REG_INT_STAT_DOI |
		  REG_INT_STAT_FCSI;

	/* Bus error reporting -> Allow Error/Arb.lost interrupts */
	if (priv->can.ctrlmode & CAN_CTRLMODE_BERR_REPORTING) {
		int_ena |= REG_INT_STAT_ALI;
	}

	/* The first bus errors after a start are logged whatever the mode
	 * (ctucan_berr_diag), which then masks the interrupt again.
	 */
	priv->berr_log_left = CTUCAN_BERR_LOG;
	if (CTUCAN_BERR_LOG)
		int_ena |= REG_INT_STAT_BEI;

	int_msk = ~int_ena; /* Mask all disabled interrupts */
	priv->int_ena = int_ena;

	/* It's after reset, so there is no need to clear anything */
	ctucan_write32(priv, CTUCANFD_INT_MASK_SET, int_msk);
	ctucan_write32(priv, CTUCANFD_INT_ENA_SET, int_ena);

	/* Controller enters ERROR_ACTIVE on initial FCSI */
	priv->can.state = CAN_STATE_STOPPED;

	/* Enable the controller */
	mode_reg = ctucan_read32(priv, CTUCANFD_MODE);
	mode_reg |= REG_MODE_ENA;
	ctucan_write32(priv, CTUCANFD_MODE, mode_reg);

	return 0;
}

/**
 * ctucan_do_set_mode() - Sets mode of the driver
 * @ndev:	Pointer to net_device structure
 * @mode:	Tells the mode of the driver
 *
 * This check the drivers state and calls the corresponding modes to set.
 *
 * Return: 0 on success and failure value on error
 */
static int ctucan_do_set_mode(struct net_device *ndev, enum can_mode mode)
{
	int ret;

	switch (mode) {
	case CAN_MODE_START:
		ret = ctucan_reset(ndev);
		if (ret < 0)
			return ret;
		ret = ctucan_chip_start(ndev);
		if (ret < 0) {
			netdev_err(ndev, "ctucan_chip_start failed!\n");
			return ret;
		}
		netif_wake_queue(ndev);
		break;
	default:
		ret = -EOPNOTSUPP;
		break;
	}

	return ret;
}

/**
 * ctucan_insert_frame() - Inserts frame to TXT buffer
 * @priv:	Pointer to private data
 * @cf:		Pointer to CAN frame to be inserted
 * @buf:	TXT Buffer index to which frame is inserted (0-based)
 * @isfdf:	True - CAN FD Frame, False - CAN 2.0 Frame
 *
 * The buffer has to be one that takes a frame (ctucan_start_xmit() keeps count
 * of those): its state is not read here, a read being a round trip to the card.
 *
 * Return:
 * * True - Frame inserted successfully
 * * False - Frame was not inserted due to one of:
 *	1. Invalid TXT buffer index
 *	2. Invalid frame length
 */
static bool ctucan_insert_frame(struct ctucan_priv *priv, const struct canfd_frame *cf, u8 buf,
				bool isfdf)
{
	u32 buf_base;
	u32 ffw = 0;
	u32 idw = 0;
	unsigned int i;

	if (buf >= priv->ntxbufs)
		return false;

	if (cf->len > CANFD_MAX_DLEN)
		return false;

	/* Prepare Frame format */
	if (cf->can_id & CAN_RTR_FLAG)
		ffw |= REG_FRAME_FORMAT_W_RTR;

	if (cf->can_id & CAN_EFF_FLAG)
		ffw |= REG_FRAME_FORMAT_W_IDE;

	if (isfdf) {
		ffw |= REG_FRAME_FORMAT_W_FDF;
		if (cf->flags & CANFD_BRS)
			ffw |= REG_FRAME_FORMAT_W_BRS;
	}

	ffw |= FIELD_PREP(REG_FRAME_FORMAT_W_DLC, can_fd_len2dlc(cf->len));

	/* Prepare identifier */
	if (cf->can_id & CAN_EFF_FLAG)
		idw = cf->can_id & CAN_EFF_MASK;
	else
		idw = FIELD_PREP(REG_IDENTIFIER_W_IDENTIFIER_BASE, cf->can_id & CAN_SFF_MASK);

	/* Write ID, Frame format, Don't write timestamp -> Time triggered transmission disabled */
	buf_base = (buf + 1) * 0x100;
	ctucan_write_txt_buf(priv, buf_base, CTUCANFD_FRAME_FORMAT_W, ffw);
	ctucan_write_txt_buf(priv, buf_base, CTUCANFD_IDENTIFIER_W, idw);

	/* Write Data payload */
	if (!(cf->can_id & CAN_RTR_FLAG)) {
		for (i = 0; i < cf->len; i += 4) {
			u32 data = le32_to_cpu(*(__le32 *)(cf->data + i));

			ctucan_write_txt_buf(priv, buf_base, CTUCANFD_DATA_1_4_W + i, data);
		}
	}

	return true;
}

/**
 * ctucan_give_txtb_cmd() - Applies command on TXT buffer
 * @priv:	Pointer to private data
 * @cmd:	Command to give
 * @buf:	Buffer index (0-based)
 */
static void ctucan_give_txtb_cmd(struct ctucan_priv *priv, enum ctucan_txtb_command cmd, u8 buf)
{
	u32 tx_cmd = cmd;

	tx_cmd |= 1 << (buf + 8);
	ctucan_write32(priv, CTUCANFD_TX_COMMAND, tx_cmd);
}

/**
 * ctucan_start_xmit() - Starts the transmission
 * @skb:	sk_buff pointer that contains data to be Txed
 * @ndev:	Pointer to net_device structure
 *
 * Invoked from upper layers to initiate transmission. Uses the next available free TXT Buffer and
 * populates its fields to start the transmission.
 *
 * The buffers are used in turn and counted: the one at txb_head is free while
 * fewer than all of them are between txb_tail and txb_head, since the poll
 * moves txb_tail on with the command that empties the buffer. Mainline asks
 * the core instead, three reads of which two come before the frame is on its
 * way; over PCIe through Thunderbolt that is 10 us.
 *
 * Return: %NETDEV_TX_OK on success, %NETDEV_TX_BUSY when no free TXT buffer is available,
 *         negative return values reserved for error cases
 */
static netdev_tx_t ctucan_start_xmit(struct sk_buff *skb, struct net_device *ndev)
{
	struct ctucan_priv *priv = netdev_priv(ndev);
	struct canfd_frame *cf = (struct canfd_frame *)skb->data;
	u32 txtb_id;
	bool ok;
	unsigned long flags;

	if (can_dev_dropped_skb(ndev, skb))
		return NETDEV_TX_OK;

	spin_lock_irqsave(&priv->tx_lock, flags);
	if (unlikely(priv->txb_head - priv->txb_tail >= priv->ntxbufs)) {
		netif_stop_queue(ndev);
		spin_unlock_irqrestore(&priv->tx_lock, flags);
		netdev_err(ndev, "BUG!, no TXB free when queue awake!\n");
		return NETDEV_TX_BUSY;
	}
	txtb_id = priv->txb_head % priv->ntxbufs;
	spin_unlock_irqrestore(&priv->tx_lock, flags);

	ctucan_netdev_dbg(ndev, "%s: using TXB#%u\n", __func__, txtb_id);
	ok = ctucan_insert_frame(priv, cf, txtb_id, can_is_canfd_skb(skb));

	if (!ok) {
		netdev_err(ndev, "BUG! cannot insert frame into TXTB!");
		kfree_skb(skb);
		ndev->stats.tx_dropped++;
		return NETDEV_TX_OK;
	}

	can_put_echo_skb(skb, ndev, txtb_id, 0);

	spin_lock_irqsave(&priv->tx_lock, flags);
	ctucan_give_txtb_cmd(priv, TXT_CMD_SET_READY, txtb_id);
	priv->txb_head++;
	priv->tx_stamp[txtb_id] = jiffies;
	if (tx_timeout_ms && !timer_pending(&priv->tx_timer))
		mod_timer(&priv->tx_timer, jiffies + msecs_to_jiffies(tx_timeout_ms) + 1);

	/* Check if all TX buffers are full */
	if (priv->txb_head - priv->txb_tail >= priv->ntxbufs)
		netif_stop_queue(ndev);

	spin_unlock_irqrestore(&priv->tx_lock, flags);

	return NETDEV_TX_OK;
}

/**
 * ctucan_read_rx_frame() - Reads frame from RX FIFO
 * @priv:	Pointer to CTU CAN FD's private data
 * @cf:		Pointer to CAN frame struct
 * @ffw:	Previously read frame format word
 *
 * @ts:		Receives the frame's 64-bit hardware timestamp
 *
 * Note: Frame format word must be read separately and provided in 'ffw'.
 */
static void ctucan_read_rx_frame(struct ctucan_priv *priv, struct canfd_frame *cf, u32 ffw,
				 u64 *ts)
{
	u32 idw;
	unsigned int i;
	unsigned int wc;
	unsigned int len;

	idw = ctucan_read32(priv, CTUCANFD_RX_DATA);
	if (FIELD_GET(REG_FRAME_FORMAT_W_IDE, ffw))
		cf->can_id = (idw & CAN_EFF_MASK) | CAN_EFF_FLAG;
	else
		cf->can_id = (idw >> 18) & CAN_SFF_MASK;

	/* BRS, ESI, RTR Flags */
	if (FIELD_GET(REG_FRAME_FORMAT_W_FDF, ffw)) {
		if (FIELD_GET(REG_FRAME_FORMAT_W_BRS, ffw))
			cf->flags |= CANFD_BRS;
		if (FIELD_GET(REG_FRAME_FORMAT_W_ESI_RSV, ffw))
			cf->flags |= CANFD_ESI;
	} else if (FIELD_GET(REG_FRAME_FORMAT_W_RTR, ffw)) {
		cf->can_id |= CAN_RTR_FLAG;
	}

	wc = FIELD_GET(REG_FRAME_FORMAT_W_RWCNT, ffw) - 3;

	/* DLC */
	if (FIELD_GET(REG_FRAME_FORMAT_W_DLC, ffw) <= 8) {
		len = FIELD_GET(REG_FRAME_FORMAT_W_DLC, ffw);
	} else {
		if (FIELD_GET(REG_FRAME_FORMAT_W_FDF, ffw))
			len = wc << 2;
		else
			len = 8;
	}
	cf->len = len;
	if (unlikely(len > wc * 4))
		len = wc * 4;

	/* Timestamp (captured at SOF, see ctucan_chip_start) */
	*ts = ctucan_read32(priv, CTUCANFD_RX_DATA);
	*ts |= (u64)ctucan_read32(priv, CTUCANFD_RX_DATA) << 32;

	/* Data */
	for (i = 0; i < len; i += 4) {
		u32 data = ctucan_read32(priv, CTUCANFD_RX_DATA);
		*(__le32 *)(cf->data + i) = cpu_to_le32(data);
	}
	while (unlikely(i < wc * 4)) {
		ctucan_read32(priv, CTUCANFD_RX_DATA);
		i += 4;
	}
}

static int ctucan_tx_complete(struct net_device *ndev);

/**
 * ctucan_rx() -  Called from the poll to complete the received frame processing
 * @ndev:	Pointer to net_device structure
 *
 * This function is invoked from the CAN isr(poll) to process the Rx frames. It does minimal
 * processing and invokes "netif_receive_skb" to complete further processing.
 * Return: 1 when frame is passed to the network layer, 0 when the first frame word is read but
 *	   system is out of free SKBs temporally and left code to resolve SKB allocation later,
 *         -%EAGAIN in a case of empty Rx FIFO.
 *         *echoes: echoes of transmitted frames handed up before the frame
 */
static int ctucan_rx(struct net_device *ndev, int *echoes)
{
	struct ctucan_priv *priv = netdev_priv(ndev);
	struct net_device_stats *stats = &ndev->stats;
	struct canfd_frame *cf;
	struct sk_buff *skb;
	u32 ffw;
	u64 ts;

	if (test_bit(CTUCANFD_FLAG_RX_FFW_BUFFERED, &priv->drv_flags)) {
		ffw = priv->rxfrm_first_word;
		clear_bit(CTUCANFD_FLAG_RX_FFW_BUFFERED, &priv->drv_flags);
	} else {
		ffw = ctucan_read32(priv, CTUCANFD_RX_DATA);
	}

	if (!FIELD_GET(REG_FRAME_FORMAT_W_RWCNT, ffw))
		return -EAGAIN;

	if (FIELD_GET(REG_FRAME_FORMAT_W_FDF, ffw))
		skb = alloc_canfd_skb(ndev, &cf);
	else
		skb = alloc_can_skb(ndev, (struct can_frame **)&cf);

	if (unlikely(!skb)) {
		priv->rxfrm_first_word = ffw;
		set_bit(CTUCANFD_FLAG_RX_FFW_BUFFERED, &priv->drv_flags);
		return 0;
	}

	ctucan_read_rx_frame(priv, cf, ffw, &ts);
	if (priv->hwts) {
		skb_hwtstamps(skb)->hwtstamp = ctucan_hwts_to_ktime(priv, ts);
		/* Our own frames that started before this one go up first */
		while (priv->tx_ok && priv->tx_ok_ts[0] < ts)
			*echoes += ctucan_tx_complete(ndev);
		/* the queue's poll does the statistics */
		if (can_rx_offload_queue_tail(&priv->offload, skb))
			stats->rx_dropped++;
		return 1;
	}

	stats->rx_bytes += cf->len;
	stats->rx_packets++;
	netif_receive_skb(skb);

	return 1;
}

/**
 * ctucan_read_fault_state() - Reads CTU CAN FDs fault confinement state.
 * @priv:	Pointer to private data
 *
 * Returns: Fault confinement state of controller
 */
static enum can_state ctucan_read_fault_state(struct ctucan_priv *priv)
{
	u32 fs;
	u32 rec_tec;
	u32 ewl;

	fs = ctucan_read32(priv, CTUCANFD_EWL);
	rec_tec = ctucan_read32(priv, CTUCANFD_REC);
	ewl = FIELD_GET(REG_EWL_EW_LIMIT, fs);

	if (FIELD_GET(REG_EWL_ERA, fs)) {
		if (ewl > FIELD_GET(REG_REC_REC_VAL, rec_tec) &&
		    ewl > FIELD_GET(REG_REC_TEC_VAL, rec_tec))
			return CAN_STATE_ERROR_ACTIVE;
		else
			return CAN_STATE_ERROR_WARNING;
	} else if (FIELD_GET(REG_EWL_ERP, fs)) {
		return CAN_STATE_ERROR_PASSIVE;
	} else if (FIELD_GET(REG_EWL_BOF, fs)) {
		return CAN_STATE_BUS_OFF;
	}

	WARN(true, "Invalid error state");
	return CAN_STATE_ERROR_PASSIVE;
}

/**
 * ctucan_get_rec_tec() - Reads REC/TEC counter values from controller
 * @priv:	Pointer to private data
 * @bec:	Pointer to Error counter structure
 */
static void ctucan_get_rec_tec(struct ctucan_priv *priv, struct can_berr_counter *bec)
{
	u32 err_ctrs = ctucan_read32(priv, CTUCANFD_REC);

	bec->rxerr = FIELD_GET(REG_REC_REC_VAL, err_ctrs);
	bec->txerr = FIELD_GET(REG_REC_TEC_VAL, err_ctrs);
}

/**
 * ctucan_berr_diag() - Log one bus error
 * @ndev:	net_device pointer
 *
 * Without this a node that receives nothing valid only shows a growing error
 * counter. Logs what the core captured for the first CTUCAN_BERR_LOG bus
 * errors after a start: type, position in the frame and whether the core was
 * error passive (its error flag is then recessive, invisible on the bus).
 * Self-limiting: a bus that produces an error per frame would otherwise
 * interrupt the host tens of thousands of times a second.
 */
static void ctucan_berr_diag(struct net_device *ndev)
{
	static const char * const type[] = {
		"bit", "CRC", "form", "ACK", "stuff", "parity", "type 6", "type 7"
	};
	static const char * const pos[] = {
		"SOF", "arbitration", "control", "data", "CRC", "ACK", "EOF", "error frame",
		"overload frame", "pos 9", "pos 10", "pos 11", "pos 12", "pos 13", "pos 14", "other"
	};
	struct ctucan_priv *priv = netdev_priv(ndev);
	struct can_berr_counter bec;
	u32 capt = ctucan_read32(priv, CTUCANFD_ERR_CAPT);
	u32 status = ctucan_read32(priv, CTUCANFD_STATUS);

	ctucan_get_rec_tec(priv, &bec);
	if (priv->berr_log_left) {
		priv->berr_log_left--;
		netdev_info(ndev, "bus error %u: %s error in %s field%s, %s, rxerr %d, txerr %d\n",
			    CTUCAN_BERR_LOG - priv->berr_log_left,
			    type[FIELD_GET(REG_ERR_CAPT_ERR_TYPE, capt)],
			    pos[FIELD_GET(REG_ERR_CAPT_ERR_POS, capt) & 0xF],
			    (FIELD_GET(REG_ERR_CAPT_ERR_POS, capt) & 0x10) ? " (error passive)" : "",
			    FIELD_GET(REG_STATUS_TXS, status) ? "transmitting" :
			    FIELD_GET(REG_STATUS_RXS, status) ? "receiving" : "after the frame",
			    bec.rxerr, bec.txerr);
	}
	if (!priv->berr_log_left) {
		priv->int_ena &= ~REG_INT_STAT_BEI;	/* the poll enables these when it is through */
		ctucan_write32(priv, CTUCANFD_INT_ENA_CLR, REG_INT_STAT_BEI);
		ctucan_write32(priv, CTUCANFD_INT_MASK_SET, REG_INT_STAT_BEI);
	}
}

/**
 * ctucan_err_interrupt() - Error frame ISR
 * @ndev:	net_device pointer
 * @isr:	interrupt status register value
 *
 * This is the CAN error interrupt and it will check the type of error and forward the error
 * frame to upper layers.
 */
static void ctucan_err_interrupt(struct net_device *ndev, u32 isr)
{
	struct ctucan_priv *priv = netdev_priv(ndev);
	struct net_device_stats *stats = &ndev->stats;
	struct can_frame *cf;
	struct sk_buff *skb;
	enum can_state state;
	struct can_berr_counter bec;
	u32 err_capt_alc;
	int dologerr = net_ratelimit();

	ctucan_get_rec_tec(priv, &bec);
	state = ctucan_read_fault_state(priv);
	err_capt_alc = ctucan_read32(priv, CTUCANFD_ERR_CAPT);

	if (dologerr)
		netdev_info(ndev, "%s: ISR = 0x%08x, rxerr %d, txerr %d, error type %lu, pos %lu, ALC id_field %lu, bit %lu\n",
			    __func__, isr, bec.rxerr, bec.txerr,
			    FIELD_GET(REG_ERR_CAPT_ERR_TYPE, err_capt_alc),
			    FIELD_GET(REG_ERR_CAPT_ERR_POS, err_capt_alc),
			    FIELD_GET(REG_ERR_CAPT_ALC_ID_FIELD, err_capt_alc),
			    FIELD_GET(REG_ERR_CAPT_ALC_BIT, err_capt_alc));

	skb = alloc_can_err_skb(ndev, &cf);

	/* EWLI: error warning limit condition met
	 * FCSI: fault confinement state changed
	 * ALI:  arbitration lost (just informative)
	 * BEI:  bus error interrupt
	 */
	if (FIELD_GET(REG_INT_STAT_FCSI, isr) || FIELD_GET(REG_INT_STAT_EWLI, isr)) {
		netdev_info(ndev, "state changes from %s to %s\n",
			    ctucan_state_to_str(priv->can.state),
			    ctucan_state_to_str(state));

		if (priv->can.state == state)
			netdev_warn(ndev,
				    "current and previous state is the same! (missed interrupt?)\n");

		priv->can.state = state;
		switch (state) {
		case CAN_STATE_BUS_OFF:
			priv->can.can_stats.bus_off++;
			can_bus_off(ndev);
			if (skb)
				cf->can_id |= CAN_ERR_BUSOFF;
			break;
		case CAN_STATE_ERROR_PASSIVE:
			priv->can.can_stats.error_passive++;
			if (skb) {
				cf->can_id |= CAN_ERR_CRTL | CAN_ERR_CNT;
				cf->data[1] = (bec.rxerr > 127) ?
						CAN_ERR_CRTL_RX_PASSIVE :
						CAN_ERR_CRTL_TX_PASSIVE;
				cf->data[6] = bec.txerr;
				cf->data[7] = bec.rxerr;
			}
			break;
		case CAN_STATE_ERROR_WARNING:
			priv->can.can_stats.error_warning++;
			if (skb) {
				cf->can_id |= CAN_ERR_CRTL | CAN_ERR_CNT;
				cf->data[1] |= (bec.txerr > bec.rxerr) ?
					CAN_ERR_CRTL_TX_WARNING :
					CAN_ERR_CRTL_RX_WARNING;
				cf->data[6] = bec.txerr;
				cf->data[7] = bec.rxerr;
			}
			break;
		case CAN_STATE_ERROR_ACTIVE:
			if (skb) {
				cf->can_id |= CAN_ERR_CNT;
				cf->data[1] = CAN_ERR_CRTL_ACTIVE;
				cf->data[6] = bec.txerr;
				cf->data[7] = bec.rxerr;
			}
			break;
		default:
			netdev_warn(ndev, "unhandled error state (%d:%s)!\n",
				    state, ctucan_state_to_str(state));
			break;
		}
	}

	/* Check for Arbitration Lost interrupt */
	if (FIELD_GET(REG_INT_STAT_ALI, isr)) {
		if (dologerr)
			netdev_info(ndev, "arbitration lost\n");
		priv->can.can_stats.arbitration_lost++;
		if (skb) {
			cf->can_id |= CAN_ERR_LOSTARB;
			cf->data[0] = CAN_ERR_LOSTARB_UNSPEC;
		}
	}

	/* Check for Bus Error interrupt */
	if (FIELD_GET(REG_INT_STAT_BEI, isr)) {
		netdev_info(ndev, "bus error\n");
		priv->can.can_stats.bus_error++;
		stats->rx_errors++;
		if (skb) {
			cf->can_id |= CAN_ERR_PROT | CAN_ERR_BUSERROR;
			cf->data[2] = CAN_ERR_PROT_UNSPEC;
			cf->data[3] = CAN_ERR_PROT_LOC_UNSPEC;
		}
	}

	if (skb) {
		stats->rx_packets++;
		stats->rx_bytes += cf->can_dlc;
		netif_rx(skb);
	}
}

/**
 * ctucan_rotate_txb_prio() - Rotates priorities of TXT Buffers
 * @ndev:	net_device pointer
 */
static void ctucan_rotate_txb_prio(struct net_device *ndev)
{
	struct ctucan_priv *priv = netdev_priv(ndev);
	u32 prio = priv->txb_prio;

	prio = (prio << 4) | ((prio >> ((priv->ntxbufs - 1) * 4)) & 0xF);
	ctucan_netdev_dbg(ndev, "%s: from 0x%08x to 0x%08x\n", __func__, priv->txb_prio, prio);
	priv->txb_prio = prio;
	ctucan_write32(priv, CTUCANFD_TX_PRIORITY, prio);
}

/* Everything that an interrupt asks for is done in the poll
 *
 * Mainline completes transmitted frames in the interrupt handler and receives
 * in NAPI, and reads the core's status at every step. Here the handler only
 * turns the core's interrupt sources off and schedules the poll, and the poll
 * is laid out for few reads, because over PCIe through Thunderbolt a read is a
 * round trip of 5 us and they were most of the time between a frame and its
 * delivery (13 of them for a transmitted frame, 78 us):
 *
 *   1. TXBHCI is cleared, unseen
 *   2. the buffers in use are asked whether their frame is through
 *      (ctucan_tx_look(): one read each with the card's TXDONE words)
 *   3. the interrupt status is read, once
 *   4. if it says so, the frames received are counted, the buffers in use
 *      are asked again, and the frames are read
 *   5. what has been transmitted goes up
 *   6. the sources are enabled again
 *
 * That is two reads for a transmitted frame and three and the frame's words
 * for a received one (with a frame of ours on its way at the time, two more).
 * Both kinds go to the stack through priv->offload in the order of their
 * start of frame times (not through netif_rx(): the per-CPU backlog behind
 * that is emptied at the rate of one port's poll and overflowed with two
 * ports under load). What keeps that order, and loses nothing:
 *
 * - a frame through after 1 raises TXBHCI again, so it is either seen in 2
 *   or interrupts after 6;
 * - a received frame goes up after every frame of ours that started before
 *   it: those were through before it was in the receive buffer, so asking
 *   the buffers after counting it finds them (4), and their echoes go first.
 *   (Up to 7.1.2 the buffers were asked before the count only, and under
 *   load a frame or two in ten thousand overtook an echo.)
 * - an echo goes up after every received frame that started before ours:
 *   those were in the receive buffer before ours was through, so they show
 *   in the status (3) or the count (4) that is read after the buffer said
 *   so, and an echo only goes up by itself (5) when that read found nothing;
 * - RBNEI is a level, so a frame that comes in after 4 interrupts after 6.
 */

/* Interrupt status bits that are set for as long as something is the case,
 * and so come back when cleared before it has been dealt with
 */
#define CTUCAN_INT_LEVELS (REG_INT_STAT_RBNEI | REG_INT_STAT_TXBHCI | REG_INT_STAT_DOI)

/**
 * ctucan_tx_look() - Find out which of the buffers in use are through
 * @priv:	Pointer to private data
 *
 * Adds to priv->tx_ok, the count of buffers from txb_tail on that are known
 * to be, and to their timestamps.
 */
static void ctucan_tx_look(struct ctucan_priv *priv)
{
	unsigned long flags;
	unsigned int out, tail;
	u32 tx_status = 0;
	bool have_status = false;

	spin_lock_irqsave(&priv->tx_lock, flags);
	out = priv->txb_head - priv->txb_tail;
	tail = priv->txb_tail;
	spin_unlock_irqrestore(&priv->tx_lock, flags);
	/* (a restart of the interface sets the counts anew under the poll) */
	if (out > priv->ntxbufs)
		out = 0;
	if (priv->tx_ok > out)
		priv->tx_ok = out;

	while (priv->tx_ok < out) {
		const u32 buf = (tail + priv->tx_ok) % priv->ntxbufs;
		bool whole = priv->hwts;
		u64 ts = 0;

		if (priv->txdone_words) {
			const u32 w = ctucan_read32(priv, CTUCANFD_TSCAP_TXDONE(buf));
			const u8 seq = w >> CTUCANFD_TSCAP_TXDONE_TS_BITS;

			if (seq == priv->tx_seq[buf])
				break;
			priv->tx_seq[buf] = seq;
			whole = !ctucan_ts_unwrap(priv, w & GENMASK(CTUCANFD_TSCAP_TXDONE_TS_BITS - 1, 0),
						  CTUCANFD_TSCAP_TXDONE_TS_BITS, &ts);
		} else {
			if (!have_status) {
				tx_status = ctucan_read32(priv, CTUCANFD_TX_STATUS);
				have_status = true;
			}
			if (((tx_status >> (buf * 4)) & 0xF) != TXT_TOK)
				break;
		}
		if (whole) {
			/* Start of frame of this transmission, latched when it
			 * completed; stable until the buffer is used again.
			 */
			ts = ctucan_read32(priv, CTUCANFD_TSCAP_TXTB_LO(buf));
			ts |= (u64)ctucan_read32(priv, CTUCANFD_TSCAP_TXTB_HI(buf)) << 32;
		}
		priv->tx_ok_ts[priv->tx_ok++] = ts;
	}
}

/* Is a buffer in use that is not known to be through? */
static bool ctucan_tx_unknown(struct ctucan_priv *priv)
{
	const unsigned int out = READ_ONCE(priv->txb_head) - READ_ONCE(priv->txb_tail);

	return out <= priv->ntxbufs && out > priv->tx_ok;
}

/**
 * ctucan_tx_release() - The buffer at txb_tail is free for the next frame
 * @ndev:	net_device pointer
 */
static void ctucan_tx_release(struct net_device *ndev)
{
	struct ctucan_priv *priv = netdev_priv(ndev);
	unsigned long flags;
	u32 buf;

	spin_lock_irqsave(&priv->tx_lock, flags);
	if (priv->txb_head == priv->txb_tail) {		/* none in use (after a restart) */
		spin_unlock_irqrestore(&priv->tx_lock, flags);
		return;
	}
	buf = priv->txb_tail % priv->ntxbufs;
	priv->txb_tail++;
	priv->tx_aborted &= ~BIT(buf);
	/* Adjust priorities *before* marking the buffer as empty. */
	ctucan_rotate_txb_prio(ndev);
	ctucan_give_txtb_cmd(priv, TXT_CMD_SET_EMPTY, buf);
	/* one is free now (mainline asks the core) */
	netif_wake_queue(ndev);
	spin_unlock_irqrestore(&priv->tx_lock, flags);
}

/**
 * ctucan_tx_complete() - The first buffer that is through: its echo to the stack
 * @ndev:	net_device pointer
 *
 * Return: the number of frames handed to priv->offload, 0 or 1
 */
static int ctucan_tx_complete(struct net_device *ndev)
{
	struct ctucan_priv *priv = netdev_priv(ndev);
	struct net_device_stats *stats = &ndev->stats;
	const u32 buf = priv->txb_tail % priv->ntxbufs;
	int echoes = 0;

	if (!priv->hwts) {
		stats->tx_bytes += can_get_echo_skb(ndev, buf, NULL);
	} else if (priv->can.echo_skb[buf]) {
		const u32 qlen = skb_queue_len(&priv->offload.skb_irq_queue);
		unsigned int len;

		skb_hwtstamps(priv->can.echo_skb[buf])->hwtstamp =
			ctucan_hwts_to_ktime(priv, priv->tx_ok_ts[0]);
		len = can_rx_offload_get_echo_skb_queue_tail(&priv->offload, buf, NULL);
		stats->tx_bytes += len;
		if (skb_queue_len(&priv->offload.skb_irq_queue) != qlen) {
			/* The queue's poll counts all it delivers as received. */
			stats->rx_packets--;
			stats->rx_bytes -= len;
			echoes = 1;
		}
	}
	stats->tx_packets++;

	priv->tx_ok--;
	memmove(&priv->tx_ok_ts[0], &priv->tx_ok_ts[1], priv->tx_ok * sizeof(priv->tx_ok_ts[0]));
	ctucan_tx_release(ndev);

	return echoes;
}

/**
 * ctucan_tx_failed() - Has the core given up on the buffer at txb_tail?
 * @ndev:	net_device pointer
 *
 * For a buffer in use that is not through when the poll comes by: one read of
 * the buffers' status. The retransmit limit, bus off or an abort ends a
 * transmission without a frame, and with the same interrupt.
 *
 * Return: CTUCAN_TX_BUSY if there is nothing to do about the buffer,
 *	   CTUCAN_TX_DROPPED if the core had given up on it and it has been
 *	   freed (the next one may be in the same state), CTUCAN_TX_THROUGH if
 *	   its frame has gone out since ctucan_tx_look() asked: that is for
 *	   the next look, nothing has been done about it here.
 */
enum { CTUCAN_TX_BUSY, CTUCAN_TX_DROPPED, CTUCAN_TX_THROUGH };

static int ctucan_tx_failed(struct net_device *ndev)
{
	struct ctucan_priv *priv = netdev_priv(ndev);
	unsigned long flags;
	bool out;
	u32 buf;

	if (priv->tx_ok)
		return CTUCAN_TX_BUSY;
	spin_lock_irqsave(&priv->tx_lock, flags);
	out = priv->txb_head != priv->txb_tail;
	buf = priv->txb_tail % priv->ntxbufs;
	spin_unlock_irqrestore(&priv->tx_lock, flags);
	if (!out)
		return CTUCAN_TX_BUSY;

	switch ((ctucan_read32(priv, CTUCANFD_TX_STATUS) >> (buf * 4)) & 0xF) {
	case TXT_TOK:
		return CTUCAN_TX_THROUGH;
	case TXT_ERR:
		/* This indicated that retransmit limit has been reached. Obviously
		 * we should not echo the frame, but also not indicate any kind of
		 * error. If desired, it was already reported (possible multiple
		 * times) on each arbitration lost.
		 */
		netdev_warn(ndev, "TXB in Error state\n");
		break;
	case TXT_ABT: {
		/* Aborted by ctucan_tx_timer(): not sent in time */
		struct can_frame *cf;
		struct sk_buff *skb = alloc_can_err_skb(ndev, &cf);

		ndev->stats.tx_aborted_errors++;
		ndev->stats.tx_errors++;
		if (skb) {
			cf->can_id |= CAN_ERR_TX_TIMEOUT;
			netif_rx(skb);
		}
		break;
	}
	default:
		return CTUCAN_TX_BUSY;
	}
	can_free_echo_skb(ndev, buf, NULL);
	ndev->stats.tx_dropped++;
	ctucan_tx_release(ndev);

	return CTUCAN_TX_DROPPED;
}

/**
 * ctucan_tx_timer() - Abort the frames that have waited longer than tx_timeout_ms
 * @t:	the timer
 *
 * Runs when the oldest frame in a buffer is due. A buffer that is being sent
 * gives up when the attempt under way has failed, with an interrupt; one that
 * is waiting gives up at once and without one, hence the poll from here. The
 * poll drops them (ctucan_tx_failed()). A frame that gets through after all
 * while its buffer is being told to abort is completed as usual.
 */
static void ctucan_tx_timer(struct timer_list *t)
{
	struct ctucan_priv *priv = timer_container_of(priv, t, tx_timer);
	const unsigned long timeout = msecs_to_jiffies(READ_ONCE(tx_timeout_ms));
	unsigned long flags;
	unsigned int i, out;
	bool aborted = false;

	if (!timeout)
		return;
	spin_lock_irqsave(&priv->tx_lock, flags);
	out = priv->txb_head - priv->txb_tail;
	if (out > priv->ntxbufs)
		out = 0;
	for (i = 0; i < out; i++) {
		const u32 buf = (priv->txb_tail + i) % priv->ntxbufs;
		const unsigned long due = priv->tx_stamp[buf] + timeout;

		if (time_before(jiffies, due)) {
			mod_timer(&priv->tx_timer, due + 1);
			break;
		}
		if (!(priv->tx_aborted & BIT(buf))) {
			ctucan_give_txtb_cmd(priv, TXT_CMD_SET_ABORT, buf);
			priv->tx_aborted |= BIT(buf);
			aborted = true;
		}
	}
	spin_unlock_irqrestore(&priv->tx_lock, flags);
	if (aborted)
		napi_schedule(&priv->napi);
}

/**
 * ctucan_rx_poll() - The poll (NAPI): all that the core's interrupt asks for
 * @napi:	NAPI structure pointer
 * @quota:	Max number of frames to be handed up
 *
 * Return: Number of frames handed up, or @quota to be called again
 */
static int ctucan_rx_poll(struct napi_struct *napi, int quota)
{
	struct net_device *ndev = napi->dev;
	struct ctucan_priv *priv = netdev_priv(ndev);
	/* The echoes of transmitted frames count as work, and a frame is only
	 * read while there is room for it and the echoes that may have to go
	 * before it: the queue they all go into is emptied at this same rate.
	 */
	const int room = priv->ntxbufs;
	int work_done = 0;
	int rounds = 0;
	u32 framecnt;
	bool again, idle;
	int res;
	u32 isr;

look:
	framecnt = 0;
	res = 1;
	again = false;

	ctucan_write32(priv, CTUCANFD_INT_STAT, REG_INT_STAT_TXBHCI);
	ctucan_tx_look(priv);
	isr = ctucan_read32(priv, CTUCANFD_INT_STAT);
	if (unlikely(isr == ~0U)) {
		/* The card is gone (all reads are ones then, and would be taken
		 * for frames without end): no more polls, its removal follows.
		 */
		napi_complete_done(napi, work_done);
		return work_done;
	}
	/* the ones that are events; the other three follow a state of the core */
	if (isr & ~CTUCAN_INT_LEVELS)
		ctucan_write32(priv, CTUCANFD_INT_STAT, isr & ~CTUCAN_INT_LEVELS);

	if (FIELD_GET(REG_INT_STAT_RBNEI, isr)) {
		framecnt = FIELD_GET(REG_RX_STATUS_RXFRC, ctucan_read32(priv, CTUCANFD_RX_STATUS));
		while (framecnt) {
			u32 n = framecnt;

			/* A frame of ours that was on the bus before one of these
			 * is through by now, since these have all been received:
			 * the buffers not yet known to be through are asked, so
			 * that their echoes go up first (ctucan_rx()).
			 */
			if (ctucan_tx_unknown(priv))
				ctucan_tx_look(priv);
			while (n && work_done + room < quota) {
				int echoes = 0;

				res = ctucan_rx(ndev, &echoes);
				work_done += echoes;
				if (res <= 0)
					break;
				work_done++;
				n--;
			}
			if (res < 0) {		/* empty after all */
				framecnt = 0;
				res = 1;
				break;
			}
			if (n) {		/* no room in this round, or no memory */
				framecnt = n;
				break;
			}
			/* One frame with nothing of ours about, the usual case, is
			 * not followed by a look for more: the next one interrupts
			 * (RBNEI is a level). Else the count is read again: echoes
			 * may only go up when nothing has been received since their
			 * buffers were asked, and it keeps a busy bus in the poll.
			 */
			if (framecnt == 1 && !priv->tx_ok && !ctucan_tx_unknown(priv)) {
				framecnt = 0;
				break;
			}
			framecnt = FIELD_GET(REG_RX_STATUS_RXFRC,
					     ctucan_read32(priv, CTUCANFD_RX_STATUS));
		}
	}

	/* RX FIFO overflow (mainline reads the status for it in every poll) */
	if (FIELD_GET(REG_INT_STAT_DOI, isr)) {
		struct net_device_stats *stats = &ndev->stats;
		struct can_frame *cf;
		struct sk_buff *skb;

		netdev_info(ndev, "rx_poll: rx fifo overflow\n");
		stats->rx_over_errors++;
		stats->rx_errors++;
		skb = alloc_can_err_skb(ndev, &cf);
		if (skb) {
			cf->can_id |= CAN_ERR_CRTL;
			cf->data[1] |= CAN_ERR_CRTL_RX_OVERFLOW;
			stats->rx_packets++;
			stats->rx_bytes += cf->can_dlc;
			netif_rx(skb);
		}

		/* Clear Data Overrun, and then the interrupt that follows it */
		ctucan_write32(priv, CTUCANFD_COMMAND, REG_COMMAND_CDO);
		ctucan_write32(priv, CTUCANFD_INT_STAT, REG_INT_STAT_DOI);
	}

	/* Error interrupts */
	if (FIELD_GET(REG_INT_STAT_EWLI, isr) ||
	    FIELD_GET(REG_INT_STAT_FCSI, isr) ||
	    FIELD_GET(REG_INT_STAT_ALI, isr))
		ctucan_err_interrupt(ndev, isr);
	/* Bus error: mainline enables this one with berr-reporting but never
	 * clears it. Here it is on for the first errors after a start only,
	 * for the log.
	 */
	if (FIELD_GET(REG_INT_STAT_BEI, isr))
		ctucan_berr_diag(ndev);

	/* Nothing has been received since the buffers that are through were
	 * asked (the status above said so, or the count that was read last):
	 * what has been transmitted goes up.
	 */
	if (!framecnt && res > 0) {
		unsigned int i;

		while (priv->tx_ok && work_done < quota)
			work_done += ctucan_tx_complete(ndev);
		/* At most every buffer once, and no waiting here for one whose
		 * frame went out after the look at it above: 7.1.0 asked that
		 * one again and again without ever completing it, and the poll
		 * never returned (soft lockup, the machine had to be reset).
		 */
		for (i = 0; i < priv->ntxbufs; i++) {
			const int failed = ctucan_tx_failed(ndev);

			if (failed != CTUCAN_TX_BUSY)
				again = true;
			if (failed != CTUCAN_TX_DROPPED)
				break;
		}
	}

	idle = !framecnt && res > 0 && !priv->tx_ok;
	/* Something happened to a buffer after the look at them above */
	if (idle && work_done < quota && (again || FIELD_GET(REG_INT_STAT_TXBHCI, isr)) &&
	    ++rounds < 3)
		goto look;

	if (priv->hwts)
		can_rx_offload_irq_finish(&priv->offload);

	/* A poll that is not completed must report its whole quota to stay
	 * scheduled, and one that used its whole quota must not be completed:
	 * mainline completed it and still returned the quota when the FIFO
	 * ran empty on exactly the last frame, which puts the NAPI instance
	 * on the poll list twice (list corruption in net_rx_action, seen
	 * under two-way load).
	 */
	if (!idle || work_done >= quota)
		return quota;

	if (napi_complete_done(napi, work_done)) {
		/* RBNEI comes back at once if a frame has come in since. The
		 * sources go off before they go on, so that whatever is pending
		 * now makes an edge on the interrupt line even if a handler on
		 * another CPU got in between (the card sends an MSI per edge).
		 */
		ctucan_write32(priv, CTUCANFD_INT_STAT, REG_INT_STAT_RBNEI);
		ctucan_write32(priv, CTUCANFD_INT_ENA_CLR, priv->int_ena);
		ctucan_write32(priv, CTUCANFD_INT_ENA_SET, priv->int_ena);
	}

	return work_done;
}

/**
 * ctucan_irq_event() - This core's interrupt line is up
 * @ndev:	net_device pointer
 *
 * The whole interrupt handler where the bus glue knows which cores to call it
 * for (priv->ext_irq), without a read: the sources off, so that the line goes
 * down, and the poll, which reads the status and enables them again.
 */
void ctucan_irq_event(struct net_device *ndev)
{
	struct ctucan_priv *priv = netdev_priv(ndev);

	ctucan_write32(priv, CTUCANFD_INT_ENA_CLR, priv->int_ena);
	napi_schedule(&priv->napi);
}
EXPORT_SYMBOL(ctucan_irq_event);

/**
 * ctucan_interrupt() - CAN Isr
 * @irq:	irq number
 * @dev_id:	device id pointer
 *
 * For an interrupt line shared with other cores that says nothing of which
 * one it is: one read to find out.
 *
 * Return:
 * IRQ_NONE - not this core, IRQ_HANDLED otherwise
 */
static irqreturn_t ctucan_interrupt(int irq, void *dev_id)
{
	struct net_device *ndev = (struct net_device *)dev_id;
	struct ctucan_priv *priv = netdev_priv(ndev);

	if (!(ctucan_read32(priv, CTUCANFD_INT_STAT) & priv->int_ena))
		return IRQ_NONE;
	ctucan_irq_event(ndev);

	return IRQ_HANDLED;
}

/**
 * ctucan_chip_stop() - Driver stop routine
 * @ndev:	Pointer to net_device structure
 *
 * This is the drivers stop routine. It will disable the
 * interrupts and disable the controller.
 */
static void ctucan_chip_stop(struct net_device *ndev)
{
	struct ctucan_priv *priv = netdev_priv(ndev);
	u32 mask = 0xffffffff;
	u32 mode;

	/* Disable interrupts and disable CAN */
	ctucan_write32(priv, CTUCANFD_INT_ENA_CLR, mask);
	ctucan_write32(priv, CTUCANFD_INT_MASK_SET, mask);
	mode = ctucan_read32(priv, CTUCANFD_MODE);
	mode &= ~REG_MODE_ENA;
	ctucan_write32(priv, CTUCANFD_MODE, mode);

	priv->can.state = CAN_STATE_STOPPED;
}

/**
 * ctucan_open() - Driver open routine
 * @ndev:	Pointer to net_device structure
 *
 * This is the driver open routine.
 * Return: 0 on success and failure value on error
 */
static int ctucan_open(struct net_device *ndev)
{
	struct ctucan_priv *priv = netdev_priv(ndev);
	int ret;

	ret = pm_runtime_get_sync(priv->dev);
	if (ret < 0) {
		netdev_err(ndev, "%s: pm_runtime_get failed(%d)\n",
			   __func__, ret);
		pm_runtime_put_noidle(priv->dev);
		return ret;
	}

	ret = ctucan_reset(ndev);
	if (ret < 0)
		goto err_reset;

	/* Common open */
	ret = open_candev(ndev);
	if (ret) {
		netdev_warn(ndev, "open_candev failed!\n");
		goto err_open;
	}

	if (!priv->ext_irq) {
		ret = request_irq(ndev->irq, ctucan_interrupt, priv->irq_flags, ndev->name, ndev);
		if (ret < 0) {
			netdev_err(ndev, "irq allocation for CAN failed\n");
			goto err_irq;
		}
	}

	if (priv->hwts) {
		int i;

		priv->ts_valid = false;
		for (i = 0; i < 3 && !priv->ts_valid; i++)
			ctucan_ts_sample(priv);
		schedule_delayed_work(&priv->ts_work, msecs_to_jiffies(CTUCAN_TS_PERIOD_MS));
	}

	/* The poll has to be there before the core can interrupt: the handler
	 * leaves everything to it.
	 */
	can_rx_offload_enable(&priv->offload);
	napi_enable(&priv->napi);

	ret = ctucan_chip_start(ndev);
	if (ret < 0) {
		netdev_err(ndev, "ctucan_chip_start failed!\n");
		goto err_chip_start;
	}

	netdev_info(ndev, "ctu_can_fd device registered\n");
	netif_start_queue(ndev);

	return 0;

err_chip_start:
	napi_disable(&priv->napi);
	can_rx_offload_disable(&priv->offload);
	cancel_delayed_work_sync(&priv->ts_work);
	if (!priv->ext_irq)
		free_irq(ndev->irq, ndev);
err_irq:
	close_candev(ndev);
err_open:
err_reset:
	pm_runtime_put(priv->dev);

	return ret;
}

/**
 * ctucan_close() - Driver close routine
 * @ndev:	Pointer to net_device structure
 *
 * Return: 0 always
 */
static int ctucan_close(struct net_device *ndev)
{
	struct ctucan_priv *priv = netdev_priv(ndev);

	netif_stop_queue(ndev);
	timer_delete_sync(&priv->tx_timer);
	napi_disable(&priv->napi);
	ctucan_chip_stop(ndev);
	if (priv->ext_irq)
		synchronize_irq(ndev->irq);
	else
		free_irq(ndev->irq, ndev);
	cancel_delayed_work_sync(&priv->ts_work);
	can_rx_offload_disable(&priv->offload);
	skb_queue_purge(&priv->offload.skb_queue);
	__skb_queue_purge(&priv->offload.skb_irq_queue);
	close_candev(ndev);

	pm_runtime_put(priv->dev);

	return 0;
}

/**
 * ctucan_get_berr_counter() - error counter routine
 * @ndev:	Pointer to net_device structure
 * @bec:	Pointer to can_berr_counter structure
 *
 * This is the driver error counter routine.
 * Return: 0 on success and failure value on error
 */
static int ctucan_get_berr_counter(const struct net_device *ndev, struct can_berr_counter *bec)
{
	struct ctucan_priv *priv = netdev_priv(ndev);
	int ret;

	ret = pm_runtime_get_sync(priv->dev);
	if (ret < 0) {
		netdev_err(ndev, "%s: pm_runtime_get failed(%d)\n", __func__, ret);
		pm_runtime_put_noidle(priv->dev);
		return ret;
	}

	ctucan_get_rec_tec(priv, bec);
	pm_runtime_put(priv->dev);

	return 0;
}

#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 19, 0)
static int ctucan_hwtstamp_get(struct net_device *ndev, struct kernel_hwtstamp_config *cfg)
{
	struct ctucan_priv *priv = netdev_priv(ndev);

	if (!priv->hwts)
		return -EOPNOTSUPP;
	return can_hwtstamp_get(ndev, cfg);
}

static int ctucan_hwtstamp_set(struct net_device *ndev, struct kernel_hwtstamp_config *cfg,
			       struct netlink_ext_ack *extack)
{
	struct ctucan_priv *priv = netdev_priv(ndev);

	if (!priv->hwts)
		return -EOPNOTSUPP;
	return can_hwtstamp_set(ndev, cfg, extack);
}

#else
/* Before 6.19 the CAN helper for the timestamping requests is an ioctl handler */
static int ctucan_eth_ioctl(struct net_device *ndev, struct ifreq *ifr, int cmd)
{
	struct ctucan_priv *priv = netdev_priv(ndev);

	if (!priv->hwts)
		return -EOPNOTSUPP;
	return can_eth_ioctl_hwts(ndev, ifr, cmd);
}
#endif

static int ctucan_get_ts_info(struct net_device *ndev, struct kernel_ethtool_ts_info *info)
{
	struct ctucan_priv *priv = netdev_priv(ndev);

	if (!priv->hwts)
		return ethtool_op_get_ts_info(ndev, info);
	return can_ethtool_op_get_ts_info_hwts(ndev, info);
}

/* The line that hardware timestamps are turned into host time with, for
 * checking it from outside: the counter value at the last reading, the host
 * time (CLOCK_REALTIME, ns) for that count, the ppb that host time gains on
 * the counter, the shortest reading in ns, and whether there is one yet.
 */
static ssize_t hwts_clock_show(struct device *dev, struct device_attribute *attr, char *buf)
{
	struct ctucan_priv *priv = netdev_priv(to_net_dev(dev));
	unsigned int seq;
	u64 count;
	s64 real;
	s32 ppb;
	bool valid;

	do {
		seq = read_seqbegin(&priv->ts_lock);
		valid = priv->ts_valid;
		count = priv->ts_count;
		real = priv->ts_real;
		ppb = priv->ts_ppb;
	} while (read_seqretry(&priv->ts_lock, seq));

	return sysfs_emit(buf, "%llu %lld %d %u %d\n", count, real, ppb, priv->ts_rtt_min, valid);
}
static DEVICE_ATTR_RO(hwts_clock);

static struct attribute *ctucan_attrs[] = {
	&dev_attr_hwts_clock.attr,
	NULL
};

static const struct attribute_group ctucan_attr_group = {
	.attrs = ctucan_attrs,
};

static const struct net_device_ops ctucan_netdev_ops = {
	.ndo_open	= ctucan_open,
	.ndo_stop	= ctucan_close,
	.ndo_start_xmit	= ctucan_start_xmit,
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 19, 0)
	.ndo_hwtstamp_get = ctucan_hwtstamp_get,
	.ndo_hwtstamp_set = ctucan_hwtstamp_set,
#else
	.ndo_eth_ioctl	= ctucan_eth_ioctl,
#endif
};

static const struct ethtool_ops ctucan_ethtool_ops = {
	.get_ts_info = ctucan_get_ts_info,
};

int ctucan_suspend(struct device *dev)
{
	struct net_device *ndev = dev_get_drvdata(dev);
	struct ctucan_priv *priv = netdev_priv(ndev);

	if (netif_running(ndev)) {
		netif_stop_queue(ndev);
		netif_device_detach(ndev);
	}

	priv->can.state = CAN_STATE_SLEEPING;

	return 0;
}
EXPORT_SYMBOL(ctucan_suspend);

int ctucan_resume(struct device *dev)
{
	struct net_device *ndev = dev_get_drvdata(dev);
	struct ctucan_priv *priv = netdev_priv(ndev);

	priv->can.state = CAN_STATE_ERROR_ACTIVE;

	if (netif_running(ndev)) {
		netif_device_attach(ndev);
		netif_start_queue(ndev);
	}

	return 0;
}
EXPORT_SYMBOL(ctucan_resume);

int ctucan_probe_common(struct device *dev, void __iomem *addr, int irq, unsigned int ntxbufs,
			unsigned long can_clk_rate, int pm_enable_call,
			void (*set_drvdata_fnc)(struct device *dev, struct net_device *ndev))
{
	struct ctucan_priv *priv;
	struct net_device *ndev;
	int ret;

	/* Create a CAN device instance */
	if (ntxbufs > CTUCAN_MAX_TXTB)
		return -EINVAL;

	ndev = alloc_candev(sizeof(struct ctucan_priv), ntxbufs);
	if (!ndev)
		return -ENOMEM;

	priv = netdev_priv(ndev);
	spin_lock_init(&priv->tx_lock);
	seqlock_init(&priv->ts_lock);
	INIT_DELAYED_WORK(&priv->ts_work, ctucan_ts_work);
	timer_setup(&priv->tx_timer, ctucan_tx_timer, 0);
	INIT_LIST_HEAD(&priv->peers_on_pdev);
	priv->ntxbufs = ntxbufs;
	priv->dev = dev;
	priv->can.bittiming_const = &ctu_can_fd_bit_timing_max;
	ctucan_can_fd(priv)->data_bittiming_const = &ctu_can_fd_bit_timing_data_max;
	priv->can.do_set_mode = ctucan_do_set_mode;

	/* Needed for timing adjustment to be performed as soon as possible */
	priv->can.do_set_bittiming = ctucan_set_bittiming;
	ctucan_can_fd(priv)->do_set_data_bittiming = ctucan_set_data_bittiming;

	priv->can.do_get_berr_counter = ctucan_get_berr_counter;
	priv->can.ctrlmode_supported = CAN_CTRLMODE_LOOPBACK
					| CAN_CTRLMODE_LISTENONLY
					| CAN_CTRLMODE_FD
					| CAN_CTRLMODE_PRESUME_ACK
					| CAN_CTRLMODE_BERR_REPORTING
					| CAN_CTRLMODE_FD_NON_ISO
					| CAN_CTRLMODE_ONE_SHOT;
	priv->mem_base = addr;

	/* Get IRQ for the device */
	ndev->irq = irq;
	ndev->flags |= IFF_ECHO;	/* We support local echo */

	if (set_drvdata_fnc)
		set_drvdata_fnc(dev, ndev);
	SET_NETDEV_DEV(ndev, dev);
	ndev->netdev_ops = &ctucan_netdev_ops;
	ndev->sysfs_groups[0] = &ctucan_attr_group;
	ndev->ethtool_ops = &ctucan_ethtool_ops;

	/* Getting the can_clk info */
	if (!can_clk_rate) {
		priv->can_clk = devm_clk_get(dev, NULL);
		if (IS_ERR(priv->can_clk)) {
			dev_err(dev, "Device clock not found.\n");
			ret = PTR_ERR(priv->can_clk);
			goto err_free;
		}
		can_clk_rate = clk_get_rate(priv->can_clk);
	}

	priv->write_reg = ctucan_write32_le;
	priv->read_reg = ctucan_read32_le;

	if (pm_enable_call)
		pm_runtime_enable(dev);
	ret = pm_runtime_get_sync(dev);
	if (ret < 0) {
		netdev_err(ndev, "%s: pm_runtime_get failed(%d)\n",
			   __func__, ret);
		pm_runtime_put_noidle(priv->dev);
		goto err_pmdisable;
	}

	/* Check for big-endianity and set according IO-accessors */
	if ((ctucan_read32(priv, CTUCANFD_DEVICE_ID) & 0xFFFF) != CTUCANFD_ID) {
		priv->write_reg = ctucan_write32_be;
		priv->read_reg = ctucan_read32_be;
		if ((ctucan_read32(priv, CTUCANFD_DEVICE_ID) & 0xFFFF) != CTUCANFD_ID) {
			netdev_err(ndev, "CTU_CAN_FD signature not found\n");
			ret = -ENODEV;
			goto err_deviceoff;
		}
	}

	ret = ctucan_reset(ndev);
	if (ret < 0)
		goto err_deviceoff;

	priv->can.clock.freq = can_clk_rate;

	/* Optional TX timestamp capture block (LiteFury CAN FD card) */
	if (ctucan_read32(priv, CTUCANFD_TSCAP_ID) == CTUCANFD_TSCAP_MAGIC) {
		u32 rate = ctucan_read32(priv, CTUCANFD_TSCAP_RATE);
		u32 nbuf = ctucan_read32(priv, CTUCANFD_TSCAP_NBUF);

		/* The block counts the core's own clock and says how fast that is. These
		 * cards run the core at 80 MHz, not the 100 MHz ctucanfd_pci assumes for
		 * every card; bit timing has to be worked out for the real rate, or
		 * "bitrate 1000000" comes out 20 % slow on the wire.
		 */
		if (rate >= 1000000 && rate != priv->can.clock.freq) {
			dev_info(dev, "core clock %u Hz (from the card), not the assumed %u\n",
				 rate, priv->can.clock.freq);
			priv->can.clock.freq = rate;
		}

		if (rate >= 1000000 && nbuf >= ntxbufs) {
			priv->hwts = true;
			priv->hwts_rate = rate;
			priv->txdone_words = ctucan_read32(priv, CTUCANFD_TSCAP_FEAT) &
					     CTUCANFD_TSCAP_FEAT_TXDONE;
			dev_info(dev, "hardware timestamps in host time, counter %u Hz%s\n", rate,
				 priv->txdone_words ? "" : " (card without TXDONE words)");
		} else {
			dev_warn(dev, "timestamp capture block unusable (rate %u, %u latches)\n",
				 rate, nbuf);
		}
	}

	netif_napi_add(ndev, &priv->napi, ctucan_rx_poll);
	/* used with hwts only; its NAPI instance goes away with the netdev */
	can_rx_offload_add_manual(ndev, &priv->offload, NAPI_POLL_WEIGHT);

	ret = register_candev(ndev);
	if (ret) {
		dev_err(dev, "fail to register failed (err=%d)\n", ret);
		goto err_deviceoff;
	}

	pm_runtime_put(dev);

	netdev_dbg(ndev, "mem_base=0x%p irq=%d clock=%d, no. of txt buffers:%d\n",
		   priv->mem_base, ndev->irq, priv->can.clock.freq, priv->ntxbufs);

	return 0;

err_deviceoff:
	pm_runtime_put(priv->dev);
err_pmdisable:
	if (pm_enable_call)
		pm_runtime_disable(dev);
err_free:
	list_del_init(&priv->peers_on_pdev);
	free_candev(ndev);
	return ret;
}
EXPORT_SYMBOL(ctucan_probe_common);

MODULE_LICENSE("GPL");
MODULE_AUTHOR("Martin Jerabek <martin.jerabek01@gmail.com>");
MODULE_AUTHOR("Pavel Pisa <pisa@cmp.felk.cvut.cz>");
MODULE_AUTHOR("Ondrej Ille <ondrej.ille@gmail.com>");
MODULE_DESCRIPTION("CTU CAN FD interface");
MODULE_VERSION(CTUCANFD_FPGA2_VERSION);
