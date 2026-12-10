#!/bin/sh
# Bring up a CAN FD interface of these cards at 1 Mbit/s nominal / 8 Mbit/s data.
#
# The cards clock the core at 80 MHz so that 8 Mbit/s is an exact division
# (10 quanta of 12.5 ns; 100 MHz cannot hit 8 Mbit/s). The driver copy in
# sw/driver knows that since 7.1.4 (it reads the rate from the card), so plain
# bit rates are right:
#     nominal: 1 + 29 + 30 + 20 = 80 tq -> 1 Mbit/s, sample point 75 %
#     data:    1 +  3 +  3 +  3 = 10 tq -> 8 Mbit/s, sample point 70 %
# The early data sample point and the 3 tq jump width leave room for nodes
# that are slightly off 8 Mbit/s (see host/05-ctucanfd.network).
#
# The kernel's own ctucanfd_pci, and this copy before 7.1.4, take the clock for
# 100 MHz: with them these rates would be 20 % slow on the wire, so stop.
dev=${1:-can0}
set -e
ip link set "$dev" down 2>/dev/null || true
ip link set "$dev" type can \
    bitrate 1000000 sample-point 0.75 sjw 20 \
    dbitrate 8000000 dsample-point 0.7 dsjw 3 \
    fd on
if ! ip -details link show "$dev" | grep -q 'clock 80000000'; then
    echo "can-up.sh: the driver does not report an 80 MHz core clock for $dev (needs sw/driver 7.1.4 or later:" >&2
    echo "           sudo sw/driver-install.sh). Left down: the bit rates would be wrong." >&2
    exit 1
fi
ip link set "$dev" up
ip -details link show "$dev"
