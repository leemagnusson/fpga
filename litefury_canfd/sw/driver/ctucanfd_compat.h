/* SPDX-License-Identifier: GPL-2.0-or-later */
/* The driver is written against Linux 7.0. What older kernels call differently,
 * back to 6.8, is given the newer name here. Compiled against 6.8, 6.11, 6.14,
 * 6.17 and 7.0.
 */
#ifndef __CTUCANFD_COMPAT__
#define __CTUCANFD_COMPAT__

#include <linux/ethtool.h>
#include <linux/slab.h>
#include <linux/timer.h>
#include <linux/version.h>
#include <linux/can/dev.h>

/* 6.16 moved the data phase's bit timing of struct can_priv into .fd */
#if LINUX_VERSION_CODE >= KERNEL_VERSION(6, 16, 0)
#define ctucan_can_fd(priv) (&(priv)->can.fd)
#else
#define ctucan_can_fd(priv) (&(priv)->can)
#endif

/* 6.11 */
#if LINUX_VERSION_CODE < KERNEL_VERSION(6, 11, 0)
#define kernel_ethtool_ts_info ethtool_ts_info
#endif

/* 6.16 */
#ifndef timer_container_of
#define timer_container_of(var, callback_timer, timer_fieldname) \
	from_timer(var, callback_timer, timer_fieldname)
#endif

/* 7.0 */
#ifndef kzalloc_obj
#define kzalloc_obj(obj) kzalloc(sizeof(obj), GFP_KERNEL)
#endif

#endif /* __CTUCANFD_COMPAT__ */
