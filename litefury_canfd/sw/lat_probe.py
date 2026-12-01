#!/usr/bin/env python3
"""Read the latency probe of a LAT_PROBE=1 FPGA image (rtl/debug/lat_probe.v):
where a register read spends its time inside the FPGA.

  sw/lat_probe.py [samples]

Each sample arms the probe (a write) and reads one register twice; the probe
times the first read request that comes in after the arming has reached it,
which is the second as a rule (the first follows the write too closely).
Then the results are read. Other accesses to the card (the driver's) can get
in between; samples that do not look like one read are left out.
"""
import ctypes, mmap, os, statistics, sys, time

CARD = os.environ.get('CARD', '0000:b7:00.0')
N = int(sys.argv[1]) if len(sys.argv) > 1 else 2000
fd = os.open(f'/sys/bus/pci/devices/{CARD}/resource0', os.O_RDWR | os.O_SYNC)
mm = mmap.mmap(fd, 65536)
reg = lambda off: ctypes.c_uint32.from_buffer(mm, off)
probe, w = reg(0x4084), [reg(0x4088 + 4 * i) for i in range(4)]
target = reg(0x4070)            # the read that is timed
link = reg(0x8144).value        # bridge PHY status: bit 0 = 5 GT/s
tick = 4.0 if link & 1 else 8.0
now = time.perf_counter_ns

probe.value = 1
target.value
target.value
if not probe.value & 1:
    sys.exit('no latency probe in this FPGA image (build with LAT_PROBE=1)')
rows, rtt = [], []
i0 = w[3].value
for _ in range(N):
    probe.value = 1
    target.value
    t0 = now(); target.value; t1 = now()
    if not probe.value & 1:
        continue
    v = [w[i].value for i in range(3)]
    t = [v[0] & 0xFFFF, v[0] >> 16, v[1] & 0xFFFF, v[1] >> 16, v[2] & 0xFFFF, v[2] >> 16]
    d = [((t[i + 1] - t[i]) & 0xFFFF) * tick for i in range(5)]
    if sum(d) < 3000:           # one read, not pieces of several
        rows.append(d); rtt.append(t1 - t0)
i1 = w[3].value
names = ['PCIe block, receive side (PHY interface to bridge)', 'bridge: request to read address on its AXI port',
         'AXI: SmartConnect, clock crossing, register, and back', 'bridge: read data to completion', 'PCIe block, transmit side (bridge to PHY interface)']
print(f'{len(rows)} of {N} samples, link at {"5" if link & 1 else "2.5"} GT/s, probe clock period {tick:.0f} ns')
tot = [sum(r) for r in rows]
for i, n in enumerate(names):
    x = sorted(r[i] for r in rows)
    print(f'  {n:55s} median {statistics.median(x):6.0f} ns   ({x[0]:.0f} .. {x[-1]:.0f})')
print(f'  {"inside the FPGA, PHY interface in to PHY interface out":55s} median {statistics.median(tot):6.0f} ns   ({min(tot):.0f} .. {max(tot):.0f})')
print(f'  {"the whole read as the host sees it":55s} median {statistics.median(rtt):6.0f} ns   ({min(rtt)} .. {max(rtt)})')
print(f'  electrical idle entries during the run: transmitter {((i1 & 0xFFFF) - (i0 & 0xFFFF)) & 0xFFFF}, receiver {((i1 >> 16) - (i0 >> 16)) & 0xFFFF}')
