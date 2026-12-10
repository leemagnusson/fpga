# LiteFury CAN FD card

A minimal CAN FD interface on the LiteFury (Artix-7 XC7A100T M.2 board) that
shows up in Linux as a normal SocketCAN device, driven by the mainline
`ctucanfd_pci` driver. No custom kernel module.

```
host <-- PCIe x4 Gen1 --> AXI PCIe bridge --> BAR0: board registers (ID, irq enable)
                                          --> BAR1: CTU CAN FD core (APB) --> J5/H5 --> CAN FD transceiver
```

- CAN controller: [CTU CAN FD](https://github.com/Logic-Design-Services/CTU-CAN-FD),
  ISO 11898-1:2015, up to 8 Mbit/s data phase; git submodule in
  `third_party/CTU-CAN-FD`.
- Core clock 80 MHz, so 1 Mbit/s and 8 Mbit/s are exact integer divisions.
- Interrupts via MSI (legacy INTx fallback).
- PCIe x4 at Gen1 (2.5 GT/s) by default on the LiteFury; one lane at Gen2
  (5 GT/s) on the artix_m2 card (`PCIE_LANES`, `PCIE_GEN`). The
  bridge's AXI clock is 125 MHz either way. Timing on the -2L speed grade is
  tight in the bridge's unused AXI-to-PCIe slave path: Gen1 closes with
  0.07 ns of slack at the default 128-bit AXI width (0.3 ns with
  `AXI_DATA_WIDTH=64`), Gen2 with 0.07 ns now that narrow-burst support on
  that unused port is off. The data rate is of no use to a CAN card, but a
  register read is a round trip through the link and the PCIe block, and on
  the artix_m2 card Gen2 takes 1 us off each (5.25 to 4.25 us, see Latency
  below); that is why it is the default there.

## Hardware

The LiteFury has no CAN transceiver. Connect a 3.3 V CAN FD transceiver
(e.g. TI TCAN1042HV, Microchip MCP2558FD, NXP TJA1462; it must be an FD-rated
part for 8 Mbit/s) to the board's I/O connector, bank 35, 3.3 V logic:

| Signal        | FPGA pin | Connector name | Transceiver |
|---------------|----------|----------------|-------------|
| `can_tx`      | J5       | AIO1_P         | TXD         |
| `can_rx`      | H5       | AIO1_N         | RXD         |
| `can_stby`    | K2       | AIO2_P         | STB / S (driven low = normal mode) |
| 3.3 V, GND    |          | on the same connector | VCC, GND |

Keep the TXD/RXD wires short (a few cm) for 8 Mbit/s, and terminate the bus
with 120 ohm at both ends. The pin names come from RHS Research's uEVB
schematic and were resolved to package pins with Vivado; verify against your
board revision before soldering.

LEDs (default view): LED1 = PCIe link up, LED2 = CAN interrupt activity,
LED3 = heartbeat, LED4 = interrupts enabled by the driver.

## Build

Needs Vivado (the design uses the AXI Memory Mapped to PCIe IP) and the CAN
core submodule:

```sh
git submodule update --init
cd litefury_canfd
./go.sh                 # ../ci/vivado.sh -mode batch -source go.tcl
```

Produces `top.bit`, `top.bin` and `reports/`. Without `CI` set it also loads
the bitstream over JTAG at the end. For PCIe the card has to be configured
before the host enumerates the bus, so for real use write the flash and
power-cycle the host:

```sh
../ci/vivado.sh -mode batch -source program_flash.tcl     # FLASH_PART=... for the 128 Mbit variant
```

Environment: `CTU_CAN_FD_SRC` (core location if not the submodule),
`PCI_VENDOR_ID` / `PCI_DEVICE_ID`, `VIVADO_JOBS`, `AXI_DATA_WIDTH` (64 or
128), `DEBUG_ILA` (see below).

### Building for the artix_m2_canfd card

`BOARD=artix_m2 CI=1 ./go.sh` builds the same design for the card in
`../artix_m2_canfd` (XC7A50T-2CSG325I, 100 MHz single-ended oscillator).
It uses one PCIe lane of the card's four unless `PCIE_LANES=4` is set (less
power, see "Power and the number of PCIe lanes"). It has four CAN cores, one
per transceiver, which show up as `can0` to
`can3` (`sw/can-up.sh can2` and so on). `CAN_CORES=1..4` builds fewer; a
transceiver without a core is held recessive and in standby. The pin constraints (`constraints/artix_m2_early.xdc`,
`constraints/artix_m2.xdc`) are generated from the routed board by
`python3 ../artix_m2_canfd/gen/xdc.py`: rerun it whenever the board's FPGA
pins change. `program.tcl` and `program_flash.tcl` still name the LiteFury's
device, hence `CI=1`.

The build leaves two bitstreams, the same design with different headers:
`golden.bit`/`golden.bin`, the bootloader for flash address 0, and
`top.bit`/`top.bin`, the application for flash address 0x400000 (next
section). `top.bin` on its own at address 0 also works, as a card without a
bootloader.

### Firmware update over PCIe (artix_m2)

The card's flash (W25Q128JV, 16 MB) holds two images, using the FPGA's
MultiBoot with fallback (UG470 chapter 7, XAPP1247):

| Flash address | File | Role |
|---|---|---|
| 0x000000 | `golden.bin` | Bootloader. Its header sends the FPGA straight on to 0x400000; if no valid image loads from there, the FPGA comes back and loads this one. Written once over JTAG, then left alone |
| 0x400000 | `top.bin` | Application: what normally runs, and what an update replaces |

Both are the complete design, including the flash access below, so a card
that fell back to the bootloader still enumerates, still works as a CAN
card, and can be updated again. Fallback covers an empty or erased
application slot and one whose header is damaged (the configuration watchdog,
`TIMER_CFG`, expires after 0.7 to 2 s) as well as a damaged body (CRC error).
`sw/flash.py` writes the application's first page, the one with the sync
word, last, so an interrupted update leaves a slot the FPGA skips.

```sh
sw/flash.py info                 # running image, flash contents
sw/flash.py update top.bin       # write + verify the application, reload the FPGA, check that it runs
sw/flash.py reboot               # reload the FPGA from flash, as at power-up
sw/flash.py erase                # drop the application: the bootloader runs from then on
```

`info` tells the two images apart by the bitstream's `USR_ACCESS` word,
which the design shows at BAR0 0x4070: `GOLD` for the bootloader, the build
time for the application. `write --slot golden` replaces the bootloader over
PCIe; it asks first, because nothing protects the card while that runs.

The tool maps BAR0 through sysfs. Run it as root, or run
`sudo sw/host-setup.sh` once: it installs a udev rule that gives group
`plugdev` access to BAR0 and keeps the PCIe port above the card awake
(a hot-plug port with nothing behind it is otherwise put into D3hot).

`reboot` and `update` reload the FPGA, which takes the card off the bus for
a moment. In the Thunderbolt enclosure the card was brought up in (Ugreen,
JHL9480) the link does not come back by itself after that: pciehp logs
"Link Down" and nothing more, also with the port awake. Setting up the
enclosure's PCIe tunnel again does bring the card back, so `host-setup.sh`
also installs `ctucanfd-relink`: when a card leaves the bus and is not back
within four seconds, it takes the Thunderbolt authorization of the enclosure
named in `/etc/default/ctucanfd-relink` away and gives it back
(`sudo sw/host-setup.sh <uuid from boltctl list>` sets the name). With it an
update takes about 23 s end to end, 10 s of that for the card to return.
Without Thunderbolt, replug the card or try `echo 1 > /sys/bus/pci/rescan`
as root.

The bootloader shows itself on the LEDs: one light running along LED 1 to 4
instead of the status view.

`flash.py info` also prints the FPGA's die temperature and its VCCINT and
VCCAUX supplies, from the on-chip monitor (XADC) through BAR0 0x4078/0x407C.
In the Thunderbolt enclosure the first board idles at about 80 C (limit 100 C
for the industrial grade); CAN traffic does not change that.

### Power and the number of PCIe lanes

Vivado's estimate for the four-lane design at an 80 C die is 1.22 W in the
FPGA, of which the four GTP transceivers are 0.57 W and the rest of the PCIe
bridge 0.27 W; the CAN cores are 0.06 W. With the regulators (the two
transceiver rails come from LDOs) the card takes about 1.9 W from 3.3 V, half
of it for the transceiver supplies. None of this has been measured as a
current.

The artix_m2 build therefore uses one lane by default (a CAN card needs a
small fraction of one): the other three transceivers are left out.
`PCIE_LANES=4` builds the four-lane design. Measured with the on-chip monitor, same
board, same session, each state left to settle for about ten minutes:

| | Die temperature |
|---|---|
| four-lane build, link at x4 | 70.5 C |
| the same, narrowed to x1 at run time (`sw/flash.py link --width 1`) | 70.3 C |
| one-lane build | 55.5 C |

(A week earlier, in warmer surroundings: 79.4 C and 64.8 C.) So leaving the
transceivers out is worth about 15 C, and narrowing the link at run time is
worth nothing: the idle lanes' transceivers stay powered. That run-time
change uses the bridge's PHY Status/Control register (PG055, offset 0x144),
which the artix_m2 design maps at BAR0 0x8000 together with the rest of the
bridge's control registers. In the Thunderbolt enclosure it only worked
declared as a reliability change, and the link could not be widened again
without reloading the FPGA.

First installation, and recovery if the bootloader itself is ever lost, is
over JTAG (next section):

```sh
t32/jtag.sh flash golden.bin     # bootloader to address 0, about two minutes; the LEDs then run 1-2-3-4
sudo systemctl start ctucanfd-relink.service   # Thunderbolt enclosure: get the card on the bus (below)
sw/flash.py update top.bin       # then the application over PCIe, 23 s; the LEDs change to the status view
sw/flash.py info
```

The middle step is needed because the FPGA configured after its slot was
scanned, and a replug is no sure substitute while only the bootloader is in
the flash: that boot goes through the fallback, takes about 1.5 s and can
miss the scan at plug-in. With the application written the card is up well
within it. Done this way on the second board (2026-11-24).

### JTAG with a Lauterbach debugger

`t32/jtag.sh` drives the FPGA's JTAG port through TRACE32 (headless; tested
with a uTrace and `t32marm`, any PowerView executable your licence covers
works: `T32EXE`):

```sh
t32/jtag.sh status               # IDCODE, DONE, INIT_B
t32/jtag.sh load top.bit         # configure the FPGA (volatile)
t32/jtag.sh flash golden.bin     # erase/program/verify the flash from address 0, then boot from it
t32/jtag.sh reboot               # reload the FPGA from flash
t32/jtag.sh temp                 # temperature and supplies from the on-chip monitor (works with no design
                                 # loaded too; written but not yet run to completion on hardware)
```

`flash` has Vivado write the whole flash job as an SVF file
(`t32/gen_svf.tcl`) and plays that with `JTAG.PROGRAM.SVF`, since Vivado's
hardware manager cannot use the debugger itself.

Wiring: the card's Tag-Connect pads are **not** in Tag-Connect's pin order
(see `../artix_m2_canfd/README.md`), so a TC2050 cable cannot be plugged
straight into a debugger. With a TC2050-IDC(-NL) cable and Lauterbach's
MIPI-20T to IDC20A (ARM-20) converter, join them with jumper wires:

| Signal | TC2050 ribbon connector pin | ARM-20 pin |
|---|---|---|
| TMS | 1 | 7 |
| TCK | 2 | 9 |
| TDO | 3 | 13 |
| TDI | 7 | 5 |
| VREF (3.3 V) | 10 | 1 |
| GND | 5 (also 8, 9) | 4 (any even pin from 4 up) |

### Debug build

`DEBUG_ILA=1 ./go.sh` adds one ILA that watches the PCIe bridge's AXI master
and both AXI-Lite slave ports plus the resets and clock locks (details at the
end of `bd.tcl`). It is built around the free BASIC licence, which allows a
single ILA with at most five probe ports and no System ILA on an interface:
`rtl/debug/axi_tap_*.v` are monitor-mode taps that bundle each link into a
few wide vectors. Probe file: `build/canfd.runs/impl_1/canfd_wrapper.ltx`.

## Linux

The design presents PCI ID `1760:ff00`, the ID the mainline driver binds to
(it was written for CTU's own PCIe card; the FPGA implements that card's BAR
layout). Ubuntu and most distributions ship the driver as a module:

```sh
lspci -d 1760:ff00 -v           # should list the card with "Kernel driver in use: ctucanfd_pci"
sudo modprobe ctucanfd_pci      # if it did not autoload
dmesg | grep -i ctucan          # "ctucan_id 0x00000001", "MSI enabled", can0 registered
sudo sw/driver-install.sh       # this repo's copy of the driver: right core clock (below), timestamps
sudo sw/can-up.sh can0          # 1 Mbit/s nominal, 8 Mbit/s data, FD on
candump can0 &
cansend can0 123##1.DEADBEEF
```

On a host that configures CAN interfaces with systemd-networkd,
`sudo sw/host-setup.sh` installs `sw/host/05-ctucanfd.network`, which gives
every interface of these cards the same timing as `sw/can-up.sh` and brings
it up.

**Core clock.** The core here runs at 80 MHz so that 8 Mbit/s is reachable at
all (100 MHz / 8 MHz = 12.5 quanta is not possible). The kernel's
`ctucanfd_pci` assumes 100 MHz for every card, so with it `bitrate 1000000`
comes out as 0.8 Mbit/s on the wire. The driver copy in `sw/driver` reads the
rate from the card instead (the timestamp block's rate register, since
7.1.4), and `ip -details link show` then prints `clock 80000000` and the true
rates. Before 7.1.4 the timing had to be given in quanta with `tq 10`, which
the driver took for the real 12.5 ns, and `ip` reported 1.25 / 10 Mbit/s for
a bus at 1 / 8.

`sw/can-up.sh` and the network file ask for 1 Mbit/s sampled at 75 % and
8 Mbit/s sampled at 70 %, with the widest jump width each allows (80 quanta
and 10 quanta of 12.5 ns). Both refuse to work with an older driver. The
early data sample point is deliberate: a node whose clock does
not divide to 8 Mbit/s runs slightly off (an STM32G4 at 170 MHz sends
8.095 Mbit/s), and with the earlier 80 % / 2 tq setting this card
acknowledged nothing such a node sent.

### Hardware timestamps

The core stamps every received frame with a 64-bit counter (12.5 ns ticks
from the 80 MHz CAN clock), and this design adds a capture block that stamps
transmitted frames with the same counter. Both are captured at the start of
frame: the core's own SOF pulse samples the counter, the RX buffer stores it
(RX_SETTINGS.RTSOP = SOF, set by the driver), and the capture block copies
it into a per-TXT-buffer latch when the core signals transmit-done for that
buffer. A frame that lost arbitration is re-sampled at its retry's SOF, so
the TX stamp is the SOF of the attempt that went through. The mainline driver discards the RX timestamps and
knows nothing of the TX latches, so `sw/driver/` carries the kernel v7.0
driver with a small patch: it keeps the RX stamp, reads the TX latch for the
echo frame, and advertises hardware timestamping through the kernel's
generic CAN helpers.

Since driver 7.1.0 the hardware timestamp a socket gets is this host's time
(CLOCK_REALTIME) for the counter value, not the count itself: the driver reads
the counter four times a second, each reading between two readings of the
host's clock, and keeps a line through those. A reading is a round trip to the
card (5.2 us through Thunderbolt) and is taken to have happened in its middle,
so the host time is off by a fixed part of that at most; from frame to frame
it is steady (0.15 us rms against independent readings from user space).
`/sys/class/net/canN/hwts_clock` shows the line (counter value, host ns for
it, ppb, shortest reading in ns, valid). There is no PTP clock device.
`motor_util time_sync` uses an interface's hardware time when it is host time,
so with this the nodes get the start of the SYNC frame to the microsecond
(node clock against host time: 171 us ahead before, within 4 us at one SYNC a
second after, limited by how the node follows its crystal).

```sh
cd sw/driver && make -C /lib/modules/$(uname -r)/build M=$PWD modules
sudo ../hwts-load.sh          # swaps the in-tree modules for these, prints ethtool -T
sudo ../can-up.sh can0
candump -H can0               # hardware RX timestamps
sudo ./hwts_test.py can0 10   # TX (error queue) and RX stamps for sent frames
```

`sudo sw/driver-install.sh` installs the copy with DKMS (package
`ctucanfd-fpga2`), so it replaces the kernel's own modules, is loaded at
boot and is rebuilt for each new kernel; `--remove` undoes that.
`hwts-load.sh` is for trying freshly built modules by hand.

The copy is written against Linux 7.0 and builds on kernels back to 6.8:
`ctucanfd_compat.h` gives an older kernel the 7.0 names it lacks, and before
6.19 the timestamping requests arrive through `ndo_eth_ioctl`. That is for
hosts that cannot run a newer kernel, such as a Jetson Orin (Jetson Linux
R39, 6.8).

With hardware timestamps the copy also delivers frames in bus order. Mainline
passes the echo of a transmitted frame up when the transmit interrupt is
served and received frames from NAPI; over PCIe that interrupt is often
served after the answer has arrived, so `candump` showed the reply before the
request (and `-td` a zero delta, its way of printing a negative one). Here
transmit completions are handled in the receive poll, interleaved with the
received frames by start-of-frame timestamp, and both go up through the
kernel's rx-offload queue. Checked port 0 against port 1 with both sending as
fast as the host can queue (about 4600 frames/s each way): 20000 of 20000
frames each way identical and in order, no line of 31705 captured out of
order, no overruns or drops; and with 1 kHz request/reply traffic to a motor
driver: 0 of 7981 lines out of order, against a reversed pair on almost every
exchange at start-up before.

#### Latency

Over PCIe through Thunderbolt every register read is a round trip of 5.2 us,
and mainline reads the core's status at every step: 13 reads between the end
of a transmitted frame and its echo reaching a socket (78 us), 19 for a
received frame of 24 bytes (101 us), three on the way to sending one. On top
of that an interrupt that finds its CPU in a deep idle state waits for it to
wake up (up to 170 us more at one frame a second). Since 7.1.0, with an FPGA
image from the same date:

- the interrupt handler reads one register of the card that says which cores
  are interrupting (`IRQ_SUM`, BAR0 0x4080), turns those cores' interrupt
  sources off and schedules their poll. Everything else happens in the poll,
  which enables the sources again when it is through;
- a transmitted frame is completed with two reads: the capture block's
  `TXDONE` word of the buffer (0x1040 + 4*i in the core's window: a count of
  frames sent from it and the low 28 bits of the start-of-frame time, which
  change together) and the interrupt status. A received frame costs the
  status, the frame count and its own words;
- sending reads nothing: the driver counts the buffers it has in use;
- the CPU that the card's interrupt goes to is kept out of idle states that
  take more than 20 us to leave (module parameter `idle_latency_us`, -1 for no
  limit; `idle_latency_all=1` does the same for all CPUs, which also covers
  the thread that a frame wakes up but costs more power).

Measured with `motor_util time_sync` (a SYNC frame, then a follow up that the
program sends when the echo of the SYNC has come back): echo 25 to 42 us after
the end of the frame (was 78 to 250), follow up starting 71 to 110 us after
the SYNC started when the program's thread is on a CPU that is awake (was 142
to 474), and 130 to 280 us in the quarter of cases where it is not. A received
24 byte frame reaches a socket 76 or 94 us after its end (was 101 to 150); the
94 goes away when something else keeps the link to the card busy, so it is
probably the Thunderbolt link leaving a low power state. With an older FPGA
image the driver falls back to one status read per core in the handler and to
the status and latch reads for transmitted frames.

Where a register read spends its 5.25 us (card in a Thunderbolt enclosure
behind a dock, link at 2.5 GT/s), from configuration reads to each bridge on
the way and from a probe in the FPGA (`LAT_PROBE=1` builds, read out with
`sw/lat_probe.py`; `rtl/debug/lat_probe.v` times one read at six points and
`rtl/debug/lat_probe_eco.tcl` connects it to nets inside the bridge IP after
synthesis):

| part | 2.5 GT/s | 5 GT/s (`PCIE_GEN=2`) |
|---|---|---|
| CPU, root port, the laptop's Thunderbolt controller | 0.95 us | 0.95 us |
| dock | 0.85 us | 0.85 us |
| enclosure | 0.85 us | 0.85 us |
| enclosure's port, the link, the FPGA's transceiver (the rest) | 1.6 us | 0.85 us |
| PCIe block, receive side | 0.41 us | 0.23 us |
| AXI bridge, request to read address | 0.10 us | 0.10 us |
| SmartConnect, clock crossing to 80 MHz, register, and back | 0.18 us | 0.18 us |
| AXI bridge, read data to completion | 0.06 us | 0.06 us |
| PCIe block, transmit side | 0.22 us | 0.14 us |
| the read | 5.25 us | 4.25 us |

Four lanes at 5 GT/s, for reference: 4.0 us a read, 0.2 us less than one
lane, all of it in the PCIe block (0.08 us each way in place of 0.23 and
0.14). That build missed timing by 0.13 ns and runs warmer (see the lane
measurements above), so one lane stays the default.

The link never went electrically idle between accesses (the probe counts
that), so it is transit time, not a link waking up. At 5 GT/s the card runs
no warmer, and the echo of a transmitted frame comes 21 to 30 us after the
frame, the follow up of `motor_util time_sync` 70 to 85 us after the start of
the SYNC (program pinned to the interrupt's CPU).

#### Frames that nobody acknowledges

A frame without an acknowledgement is sent again for as long as the interface
is up. On a port with no node the four transmit buffers and the queue behind
them fill with such frames, later writes fail with `ENOBUFS` (`motor_util -f`
on all interfaces, the second time round), and what is still waiting goes out
when a node does appear, however old it is. Since 7.1.2 a frame that is not
through 10 ms after it was queued is aborted and dropped
(`/sys/module/ctucanfd/parameters/tx_timeout_ms`, 0 for never): it counts in
`tx_aborted_errors` and sockets that ask for error frames get
`CAN_ERR_TX_TIMEOUT`. Checked on a port with nothing attached: single frames
dropped 11 to 14 ms after the write, 300 frames at one every 5 ms all
accepted and all dropped, `motor_util -f` over all four ports six times in a
row without an error.

The copy in `sw/driver/` also fixes a bug in the mainline receive poll that
matters under load: when a poll used its whole quota and the receive buffer
ran empty on exactly its last frame, the driver completed the poll and still
returned the full quota, which queues it twice. On this host that gave
thousands of "list_del corruption" warnings in `net_rx_action` during
two-way traffic, and the machine crashed a little later. Install the copy
before putting traffic on the card. Mainline's bus-error reporting is broken
too (the interrupt is enabled but never cleared), so leave `berr-reporting`
off; the copy no longer enables that interrupt, and has an optional log of
the first bus errors after a start instead (`CTUCAN_BERR_LOG`, off by default
and not yet run on hardware).

The patch detects the capture block by a signature word, so the same modules
work unchanged on hardware without it (timestamping stays software-only).
It also fixes `presume-ack`: mainline maps it to the core's ACF bit
("acknowledge forbidden", the node stops sending ACK), whereas the kernel's
meaning is the core's STM self-test mode (a frame counts as sent without an
ACK). With the fix a single card can test itself: jumper J5 to H5 and bring
the interface up with `loopback on presume-ack on`. Verified 2026-11-05: the
TX and RX stamps of a looped-back frame are identical (before switching to
SOF capture, the EOF-based stamps were exactly one nominal bit apart, the
core committing a received frame at the sixth EOF bit and signalling
transmit-done at the seventh).

The core change is confined to `rtl/ctu_can_fd_top.vhd`, a copy of the
core's top level with the three outputs added; `go.tcl` compiles it into the
core's library in place of the submodule's file, so the submodule stays
pristine. `patches/ctu_can_fd_top.diff` shows the difference.

If you prefer not to use another vendor's PCI ID, build with
`PCI_VENDOR_ID=0x10EE PCI_DEVICE_ID=0xCAFD` and tell the driver about it at
run time (the last field selects the "with ID register" layout):

```sh
sudo modprobe ctucanfd_pci
echo "10ee cafd ffffffff ffffffff 0 0 1" | sudo tee /sys/bus/pci/drivers/ctucanfd_pci/new_id
```

## Design notes

BAR0 (32 KB) is what the driver's `ctucanfd_pci.c` expects from CTU's card:
offset 0x0000 holds an ID word whose low nibble is the number of cores (1),
and 0x4050 is the "Avalon-to-PCIe interrupt enable" register, implemented
here as a real interrupt gate. On the artix_m2 card BAR0 also has the
configuration flash (`rtl/flash_ctl.vhd`, registers listed at the top of
`rtl/misc_regs.vhd`): 0x4060 signature `0x464C5348`, 0x4064 to 0x406C an SPI
master on the flash pins with CCLK driven through STARTUPE2, 0x4070 the
bitstream's `USR_ACCESS` word, and 0x4074 a reboot register that sends the
IPROG sequence to ICAPE2. `sim/flash_tb.vhd` checks them in GHDL.
BAR1 (16 KB) is the CAN core's register map;
with several cores (artix_m2) BAR1 holds one 16 KB window per core, 0x4000
apart as the driver expects, each with its own timestamp capture block, and
all cores share the one interrupt.
`rtl/can_wrap_bd.v` presents it to the block design as an AXI4-Lite slave
and bridges to the core's APB4 port, and answers offsets 0x1000-0x1FFF
itself with the TX timestamp capture block (0x1000 signature `0x54534C46`,
0x1004 counter rate in Hz, 0x1008 latch count, 0x100C features, 0x1010 + 8*i
the 64-bit stamp of TXT buffer i, 0x1040 + 4*i its `TXDONE` word). The core's top level gets three extra outputs for this
(`tx_done`, `tx_done_txtb_index`, `sof`, exported from existing internal
signals) via the override `rtl/ctu_can_fd_top.vhd`; `rtl/can_wrap.vhd` instantiates the
core itself, whose RTL is compiled into its own library `ctu_can_fd_rtl`
(the Vivado IP package shipped with the core is out of date relative to its
RTL, so it is not used). `rtl/misc_regs.vhd` also provides the core's 64-bit timestamp
and the LEDs; `rtl/irq_bridge.v` converts the core's
level interrupt into the AXI PCIe bridge's request/grant handshake, with a
re-send every millisecond while the line stays high so a lost edge cannot
hang the driver. `bd.tcl` builds the block design; `go.tcl` drives the
project flow and leaves outputs named like the other projects so CI handles
them identically.

## Status and caveats

- artix_m2 card, first board (2026-11-24, Linux 7.0, Thunderbolt 5
  enclosure): configures from flash, enumerates at x4 Gen1, `ctucanfd_pci`
  binds with four cores. Bootloader and application written over JTAG and
  over PCIe; update, reboot and both fallback cases (empty application slot:
  back in the bootloader after about 1.5 s; application with a zeroed page:
  bootloader) work. CAN: port 0 to port 1 with every frame checked (classic,
  FD, FD with the 8 Mbit/s data phase), and port 0 against an obot3 motor
  driver (STM32G474, whose data phase is 8.095 Mbit/s): 1 kHz request/reply
  with `motor_util`, 3989 of 3989 answered, no bus errors, after the data
  sample point moved from 80 % to 70 % (before that the card acknowledged
  none of the driver's frames). Ports 2 and 3 have not had a bus attached.
  Hardware timestamps worked on port 0 only until the per-core decode of the
  capture registers in `rtl/can_wrap_bd.v` was fixed (bitstreams from
  2026-11-24 15:35 on).

- Builds and meets timing in Vivado 2026.1 (x4 Gen1, about 24 % of the
  XC7A100T's LUTs, 17.5 block RAMs). Both the open-source checks and the
  Vivado CI job cover it.
- Expect three critical warnings from the PCIe IP's own constraints failing
  to place the GT lanes in default order: our early constraints win, which
  is required because the LiteFury's M.2 lanes are wired to the GT channels
  out of order (the vendor's sample project does the same).
- Bring-up on a LiteFury (2026-11-03, Linux 7.0, Intel B250 host): the card
  enumerates at x4 Gen1, `ctucanfd_pci` binds, both BAR register maps read
  correctly (BAR0 ID `0x00000001`, core device ID `0x0207CAFD`), the driver's
  interrupt enable works and MSI interrupts arrive. With the design in flash
  the card is up and bound by the driver about five seconds into a cold boot,
  with the firmware assigning the BARs. The CAN bus itself has not been
  exercised yet (no transceiver attached).
- Loopback without a transceiver does not work: the core's loopback mode only
  makes it receive its own frames, it still samples the bits on `can_rx`, so
  a lone node with `can_rx` pulled up goes bus-off with bit errors. For a
  self-test jumper AIO1_P to AIO1_N (`can_tx` to `can_rx`) and bring the
  interface up with `loopback on presume-ack on`.
- If every register reads `0xffffffff` while `lspci` looks fine, the TLPs
  are not reaching the card. Two host-side causes seen during bring-up:
  1. Loading a bitstream over JTAG resets the card's PCIe config space.
     `lspci -vv` then marks the regions `[virtual]`. Re-enumerate:
     `echo 1 > /sys/bus/pci/devices/0000:02:00.0/remove` then
     `echo 1 > /sys/bus/pci/rescan` (adjust the address).
  2. After such a hot re-enumeration the root port's memory window ended up
     disabled in hardware (base `fff0`, limit `0000`) while the kernel
     still believed it was assigned; the exact trigger was not pinned down.
     Check with `setpci -s <root port> MEMORY_BASE MEMORY_LIMIT` and compare
     with `Memory behind bridge` in `lspci -vv`; if they disagree, write the
     window (`MEMORY_BASE.w=0xd000 MEMORY_LIMIT.w=0xd000` for a window at
     `0xd0000000`), or power-cycle with the design in flash so the firmware
     sets everything up.
- MSI is the expected interrupt path. The legacy INTx fallback assumes the
  bridge alternates Assert/Deassert messages per request, which is untested.
- Licence: the CTU CAN FD core is free for non-commercial use only, and any
  CAN implementation used commercially needs a CAN protocol licence from
  Bosch. Fine for a hobby card; read `third_party/CTU-CAN-FD/LICENSE` before
  anything else.
