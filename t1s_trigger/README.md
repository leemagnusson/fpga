# 10BASE-T1S trigger monitor (Basys 3)

Listens to a 10BASE-T1S (IEEE 802.3cg, single-pair, multidrop) bus through a
small tap Pmod and raises a trigger pulse for an oscilloscope or logic
analyser when things of interest happen on the wire: PLCA beacons, packet
start, SFD, end-of-stream delimiters, CRC errors, coding errors, or a packet
from a chosen node. The 16 switches choose which events fire the trigger.

```
T1S bus --(tap stub)--> pmod/ (two RS-485 receivers) --> JA1, JA10 --> dme_rx --> t1s_pcs_rx --> events --+--> trigger pulses (JA2..JA7)
                                                                                   plca_track -------------+--> LEDs, 7-segment counters
```

The decoder works from the raw line signal, not from a PHY, so it sees
everything including beacons and commits, which a PHY's MII hides.

The same hardware also works as a tap on a **CAN / CAN FD** bus. The FPGA
tells the two buses apart by itself and switches the triggers, LEDs, counters
and OLED over; see [CAN and CAN FD](#can-and-can-fd).

## Hardware

- Basys 3 (Artix-7 XC7A35T, 100 MHz oscillator).
- The tap Pmod in [`pmod/`](pmod/README.md) on connector **JA**. It is a
  pair of RS-485 receivers (SN65HVD78) used as high-impedance
  differential-to-logic converters, one with A and B swapped: 10BASE-T1S
  drives about ±1 V differential, well above their thresholds, and their
  fail-safe outputs idle high during bus silence so there is no chatter. RX
  (JA1) goes low while the line is negative, RXN (JA10) while it is positive,
  so the FPGA sees negative / positive / idle and every edge on the wire,
  including the first one of a transmission whichever polarity it starts
  with. Keep the stub from the bus to the Pmod short (a few cm) and leave the
  termination shunt (JP1) off unless the Pmod is the physical end of the bus.
- Trigger outputs are 3.3 V logic pulses on the Pmod's SMA (TRIG0) and pin
  header (TRIG0..3).
- Optional: the CAN Pmod in [`pmod/can_pmod/`](pmod/can_pmod/README.md) on
  connector **JC** (the four pins at its 3.3 V end). It has a real CAN FD
  transceiver. While good frames arrive on it, it is the bus in use and the
  tap is ignored; see [CAN Pmod on JC](#can-pmod-on-jc).
- Optional: a Digilent Pmod OLEDrgb on connector **JB** shows every trigger
  with its rate (see below).
- Optional: a USB keyboard in the board's USB-A socket, for the terminal (see
  below). The board's USB serial port (115200 8N1) does the same job.

## Controls

Switches (SW0 on the right). SW0..SW11 are ORed into TRIG0; each LED below
lights for 50 ms when its event occurs regardless of the switch.

| SW   | TRIG0 fires on                                                              | LED  |
|------|------------------------------------------------------------------------------|------|
| 0    | BEACON (first N symbol of the PLCA beacon)                                   | LED0 |
| 1    | COMMIT (a node holding its transmit opportunity: third consecutive J symbol) | LED1 |
| 2    | SSD, start of a packet on the wire (second H symbol)                          | LED2 |
| 3    | SFD found in the descrambled preamble                                        | LED3 |
| 4    | ESDOK, packet ended normally (T R, or R R in a burst)                        | LED4 |
| 5    | ESDERR, transmitter flagged an error (T K)                                   | LED5 |
| 6    | ESDJAB, jabber (T S, see note on `C_SYM_S` in `rtl/t1s_pkg.vhd`)             | LED6 |
| 7    | burst continuation (R R): the same node sends another packet                 | LED7 |
| 8    | CRC error: packet ended with ESDOK but the FCS is wrong                      | LED8 |
| 9    | protocol error: invalid 5B code, symbol out of place, DME timing violation, transmission cut off, no SFD, ESD without delimiter, runt (< 64 octets) | LED9 |
| 10   | selects the TRIG0 pulse width: off = 100 ns, on = 1 µs                       |      |
| 11   | SSD of a packet sent by PLCA node ID SW15..SW12                              |      |
| 15..12 | node ID (0..15) for SW11                                                   |      |

Other LEDs: LED10 = PLCA synchronised (a beacon was seen in the last 100 ms),
LED11 = line activity, LED15..12 = node ID of the last transmission.

Pmod JA outputs:

| Pin  | Signal   | Meaning                                                   |
|------|----------|-----------------------------------------------------------|
| JA1  | RX       | input from receiver U1, low while the line is negative    |
| JA2  | TRIG0    | switch-selected trigger (SMA on the Pmod)                 |
| JA3  | TRIG1    | BEACON, 100 ns                                            |
| JA4  | TRIG2    | transmit-opportunity marker (level, see below)            |
| JA7  | TRIG3    | any error (ESDERR, ESDJAB, CRC, protocol, runt), 100 ns   |
| JA8  | DE       | RS-485 driver enable, held low                            |
| JA9  | TXD      | RS-485 driver data, unused                                |
| JA10 | RXN      | input from receiver U2, low while the line is positive    |

TRIG2 shows the PLCA transmit opportunities as the monitor counts them: low
during the TO of an even node ID, high during an odd one, so there is an edge
at every TO boundary (a ceded TO is 3.2 µs wide, a used one lasts as long as
the transmission). The ID restarts at 0 after each beacon, so the pattern is
the same in every cycle and stands still on a scope triggered on the beacon.
The line is held high while a beacon is on the wire, so TO 0 always starts
with a falling edge at the end of the beacon; count edges from there to get
the node ID. It stays low without PLCA (no beacon for 100 ms). The edges come
about 0.1 µs after the boundary on the wire, the time it takes to see that
the line has gone silent.

Seven-segment display: BTNU/BTND cycle the mode, the lit decimal point shows
which (rightmost = mode 0). BTNC clears the error counters. Numbers are
decimal with leading zeros blank, and stop at 9999.

| Mode | Shows (decimal)                     |
|------|-------------------------------------|
| 0    | good packets per second             |
| 1    | beacons per second                  |
| 2    | CRC errors since reset              |
| 3    | protocol errors + runts since reset |
| 4    | SQI+ (0..31): left two digits = worst transmission of the last second, right two = last transmission |
| 5    | jitter statistic of the last transmission, S·256/N (see below)   |

## OLED status screen (Pmod OLEDrgb on JB)

The 96 x 64 display lists all the switch-selectable triggers with the number
of times each fired in the last second (five digits, saturating at 99999).
An entry is white when its switch is on and grey when it is off, so the
screen shows both what TRIG0 is currently set to fire on and what is
happening on the bus. It refreshes about 60 times a second; the counts step
once a second.

```
100NS ID=5 PLCA     TRIG0 pulse width (SW10), node ID (SW15..12),
BCN12345 JAB    2   PLCA (green: beacons seen in the last 100 ms) or CSMA (grey)
CMT    7 BRS    3
SSD99999 CRC    4   BCN beacon, CMT commit, SSD packet start, SFD, EOK/EER/JAB
SFD    0 PRT    5   end of packet ok/error/jabber, BRS burst, CRC CRC error,
EOK   64 ID5   60   PRT protocol error or runt, ID5 packets from node 5 (SW11)
EER    1 TRG99999   TRG: TRIG0 pulses actually produced (always cyan)
ERR    8 HB     9   ERR: any error, as on JA7 (cyan); HB: heartbeat runs
================.   bottom pixel row: SQI+ bar, 3 px per step (green >= 24,
                    yellow >= 12, red below) on a dim track, white mark at the
                    worst SQI+ of the last second
```

The simulation in `sim/tb_oled.vhd` decodes the SPI stream and writes the
frame to `sim/oled_frame.ppm`; `python3 sim/ppm2png.py sim/oled_frame.ppm
frame.png` turns it into a picture (the layout above is from it).

Wiring: Pmod OLEDrgb straight into JB (pin 1 = CS at JB1). The driver
`rtl/oled_ssd1331.vhd` follows Digilent's power-up sequence (PMODEN, reset,
init table, VCCEN, display on) and streams RGB565 pixels at 6.25 MHz; the
text comes from `rtl/trig_screen.vhd` (5 x 7 font in `rtl/oled_font_pkg.vhd`,
generated from ASCII art by `tools/gen_font.py`), the counts from
`rtl/bcd_rate.vhd`.

## VGA status screen

The board's VGA connector shows the same 14 per-second counters as the OLED,
with the same names and the same white/grey for switch on/off, and below them
four graphs that scroll from right to left. It works on both buses; the
header, the names and the fourth graph follow the autodetect.

| Graph | Shows | Scale |
|-------|-------|-------|
| GOOD FRAMES/S | good frames (what SW4 triggers on) | picked to fit, in 1-2-5 steps; `TOP=` is the value at the top |
| ERRORS/S | any error (what TRIG3 shows) | picked to fit |
| BUS LOAD | share of the time the bus is busy | 0 to 100 % |
| WORST SQI+ (T1S) | worst SQI+ in the column's time; nothing when no transmission | 0 to 31 |
| FRAME STARTS/S (CAN) | frame starts, on the scale of the first graph, so the gap to it is the frames that failed | as the first graph |

Below the graphs is the **bus view**: what was on the bus around the last
TRIG0 hit, as a logic analyser would show it. The trigger is the yellow line
in the middle of the screen.

| Row | Shows |
|-----|-------|
| waveform | the line at three levels: positive, idle, negative (CAN only uses idle and one other) |
| ticks | one per decoded bit (CAN; a stuff bit in red) or 5B symbol (T1S) |
| states | what the decoder took each stretch for, as a coloured band, with its three-letter name where the band is wide enough (`SOF ID RTR IDE FDF RES BRS DAT CRC ACK EOF` on CAN, `SYN SSD PRE SFD DAT ESD` on T1S) |
| bytes | the data bytes in hex, each in a box under the bits it came from. On CAN also the identifier (3 digits; all 29 bits as 8 digits after the extension) and the CRC as received (4, 5 or 6 digits for CRC15, 17, 21) |

One pixel is 30 ns. That is the coarsest step at which a byte of either bus
(1 µs on CAN FD at 8 Mbit/s, 0.8 µs on T1S) is still wide enough for two hex
digits, and one bit at 1 Mbit/s for a state name (33 pixels). The 1920 pixels
of a line are 57.6 µs: 28.8 µs either side of the trigger. At that scale
single T1S line cells (40 ns) merge into a band; the states and bytes are
what to read there. The states lag the wire by the decoder's own delay (on
CAN a bit is known at its sample point).

The bus is recorded all the time. Every trigger gets its own window out of
that recording once the 28.8 µs after it are in, also when triggers are
closer together than a window is wide, and the last one that was complete
when the picture was drawn is on screen; without triggers it stays. Until the
first trigger the view is empty: TRIG0 needs a switch up.

**Every trigger at once (`/f` in the terminal).** With `/f 1` to `/f 7` the
waveform and the ticks show all triggers on top of each other, coloured by
how often the line was there; it starts out at `/f 3`, and `/f 0` shows the
last trigger alone:

| Colour | Means |
|--------|-------|
| yellow | there at every trigger |
| green, cyan, blue | one step along for every halving: a half, a quarter ... of the triggers; the dimmest blue is one in 16,000 or less |
| white | the last trigger, drawn over the rest. The state band and the bytes are always the last trigger's |

| `/f` | A single trigger's trace is gone after | |
|------|------|--|
| 0 | | the last trigger only |
| 1 | one frame | everything that happened in the last 1/60 s |
| 2, 3, 4, 5, 6 | 4, 16, 64, 256, 1024 frames (0.07, 0.3, 1, 4, 17 s at 60 Hz) | a trace fades a colour step at a time; what keeps happening stays. 3 is the power-up setting |
| 7 | never | counts until `/f 7` is typed again |

The setting is shown after `FADE` in the view's title. Any `/f` with a number
starts the picture afresh. The colours are relative to the number of
triggers, so they mean the same at 10 triggers a second and at 10,000.

Reading a window back takes 19 µs, so over time about 50,000 triggers a
second get through. In a burst the reading falls behind; it may do so by
65 µs before the recording has gone round and a window is lost (and 32
triggers can wait). A trigger that is lost is not shown, and the trigger line
turns red for half a second. The recording is 4096 pixels long; `SC_RING_AW=13
./go.sh` builds it with 8192 (65 µs becomes 188 µs) for about six more
block RAMs, `G_SC_RING_AW` on `top`. `rtl/vga_scope.vhd`; its test is
`sim/tb_scope.vhd`.

**Scroll speed.** BTNR makes the graphs scroll faster, BTNL slower. Scrolling
is locked to the video frames: a new column every 1, 2, 3, 6, 12, 30 or 60
frames. At the fastest setting (the power-up default) the graphs move one
pixel per frame, 60 pixels a second, which is as smooth as the monitor can
show; the slower ones step every N frames, never unevenly. Rates stay in
events per second at every speed. Changing the speed clears the graphs,
because the old columns would be on another time scale.

| Frames per column | Columns per second | History on 1920 pixels | Vertical marks every |
|---|---|---|---|
| 1 | 60 | 32 s | 1 s |
| 2 | 30 | 64 s | 2 s |
| 3 | 20 | 96 s | 5 s |
| 6 | 10 | 3 min | 5 s |
| 12 | 5 | 6 min | 10 s |
| 30 | 2 | 16 min | 1 min |
| 60 | 1 | 32 min | 1 min |

(At 60 frames per second; in the 30 Hz mode every time doubles.) The title of
the first graph says what the marks are (`1 S PER MARK`). At the fast
settings a column is only 1/60 s, so a low rate shows as separate spikes: one
event in a column reads as 60 per second.

The video mode is fixed at build time (`G_VMODE` on `top`, table in
`rtl/vga_pkg.vhd`); `VMODE=n ./go.sh` builds another one:

| VMODE | Mode | Pixel clock | Notes |
|-------|------|-------------|-------|
| 0 | 640 x 480, 60 Hz | 25 MHz | works everywhere, coarse |
| 1 | 1280 x 720, 60 Hz | 74.25 MHz | |
| 2 | 1920 x 1080, 60 Hz | 148.5 MHz | default |
| 3 | 1920 x 2160, 30 Hz | 148.5 MHz | not a standard mode: 1080p timing with twice the lines, to fill half of a 4K monitor showing two inputs side by side. An adapter or monitor may refuse it: a Dell U2723QE showed no picture (2026-12-10) |
| 4 | 1280 x 1024, 60 Hz | 108 MHz | |

VGA cannot carry 1920 x 2160 at 60 Hz: that needs a pixel clock near 300 MHz,
beyond the board's resistor DAC and beyond VGA-to-HDMI adapters, which stop at
1080p. A monitor given 1080p for a 1920 x 2160 half either stretches it to
twice the height or shows it as a band; both are sharp, because the width
matches pixel for pixel.

`rtl/vga_status.vhd` has no frame buffer. Text comes from a ROM of character
cells that says, per cell, which fixed character or which digit of which live
value to show; the graphs are one memory word per column, drawn by comparing
the stored count with a threshold that steps down line by line. Counting runs
on the 100 MHz clock; the pixel clock (a second MMCM, `rtl/vga_clk.vhd`) ends
a column in the vertical blanking and picks the counts up through holding
registers, so a frame is never drawn with a half-updated picture.

### Easter egg

All 16 switches up, and a motor on the bus sending its `MotorStatus` message
more than 60 times a second: the screen turns into *Joint Rally*, a
bat-and-ball game. The motor's `joint_position` moves the left bat (half a
radian either way from where the joint was when the game started is the full
travel). One motor plays the machine; the second motor heard from takes the
right bat. First to nine. A switch down, or the motors stopping, brings the
status screen back. Works on CAN FD (identifier 0x180 + node, 64 bytes) and
on 10BASE-T1S (the same 64 bytes from octet 24, packet type 0x0180 + node).
All of it is in `rtl/vga_rally.vhd`; `sim/tb_rally.vhd` plays it.

## Terminal

A keyboard and the VGA screen make a small terminal for obot motor
controllers on a CAN FD bus: text API, `MotorStatus`, `MotorCommand`, node
selection. There is no processor in it; `rtl/term.vhd` is a state machine.

Press any key and the terminal takes over the screen (80 columns, X11
"misc-fixed" 8x13 font); Esc gives the status screen back. Keys come from a
USB keyboard in the board's USB-A socket (the board hands it over as PS/2) or
from the USB serial port, and everything printed also goes out on the serial
port, so `picocom -b 115200 /dev/ttyUSB1` works as well as the keyboard.

| Type | What happens |
|------|--------------|
| a line of text | sent to the selected node's text API; the answer is printed |
| Enter on an empty line | the last line of text again |
| Up, Down | the last eight lines again |
| Left, Right, Home, End, Backspace, Delete | edit the line |
| `/n 5` | select node 5 (0 to 127). The prompt shows the bus and the node: `can 5> `, or `canp 5> ` with the CAN Pmod in use |
| `/e` | enumerate: every node that answers is listed |
| `/s` | ask for one `MotorStatus` and print it |
| `/w` | watch: `MotorStatus` five times a second on one line, until a key |
| `/o`, `/d` | `MotorCommand` with mode open, damped |
| `/c 1.5` | `MotorCommand`, mode current, `current_desired` 1.5 A |
| `/p -0.25` | mode position, `position_desired` -0.25 rad |
| `/v 2` | mode velocity, `velocity_desired` 2 rad/s |
| `/t 0.1` | mode torque, `torque_desired` 0.1 Nm |
| `/g` | graph: scrolling plots of joint position, current, velocity and torque over the upper part of the screen; again to stop |
| `/g 20` | the same at 20 samples a second (1, 2, 5, 10 ... 1000; it starts at 100) |
| `/f 4` | the status screen's bus view shows every trigger, fading: 0 the last one only, 1 to 6 faster to slower (3 at power-up), 7 never (see "VGA status screen") |
| `/f` | the list of those settings |
| `/a` | acknowledge other nodes' frames, on / off (off at power-up) |
| `/k` | keyboard layout: Dvorak (the default) or QWERTY. The serial port is not affected |
| `/b` | bus counts in hex: frame starts, good frames, errors, frames without acknowledge, acknowledges given, why the last send failed; then the last eight keyboard scan codes and the last eight keys taken |
| `/r` | the CAN decoder's five timing settings and what they are now (see "Decoder timing from the terminal") |
| `/r 5 0` | set number 5 to 0 (and print its line) |
| `/m` | pulse lengths at the tap since the last `/m`, in 1 ns steps: how much is left of a lone recessive data bit, and whether there are glitches |
| `/x 385` | record the tap at 1 ns for 2 µs from the bit-rate switch of the next frame with identifier 385 (decimal; 2048: any frame) |
| `/x` | print that recording |
| `/h` | help |

A command is sent once; the motor does what its firmware does with a single
`MotorCommand` (it keeps the mode until told otherwise unless a host timeout
is configured). **`/p`, `/v`, `/c` and `/t` move the motor.**

A status line shows `motor_position`, `joint_position`, `iq`, `torque` and
`motor_velocity` with three decimals, and the mode and error words in hex:

    pos 123.456  jpos -1.500  iq 0.001  tq 0.000  vel -100.000  mode 03  err 00000000

**Graph** (`rtl/vga_plot.vhd`). `/g` puts four strips over the upper rows of
the terminal: `joint_position`, `iq`, `motor_velocity` and `torque` of the
selected node, the newest sample at the right, one sample per pixel column.
Each strip scales itself to the lowest and highest value on screen (in powers
of two per pixel) and has a line of text with the last value and that range.
The terminal stays usable underneath, so a command can be typed and its
effect watched. The samples are the node's `MotorStatus` frames: the terminal
asks for one every sample period, unless another node is already asking at
least that often, in which case it only listens (two requests with the same
identifier at once would collide).

**Serial port.** Lines end in CR LF. The cursor keys arrive as the usual
escape sequences (`ESC [ A` and so on); an ESC on its own is the Esc key after
20 ms. Redrawing a line uses CR and `ESC [ K`.

**Numbers.** Typed values are decimal with up to three places, at most
±524287. They pass through a fixed-point number with 12 fraction bits, so
what is sent is the nearest multiple of 1/4096 (0.001 becomes 0.000977).
Floats from the motor print the same way; larger ones print as `ovf`.

**On the wire** (obot `motorlib`: `communication/can_communication.h`,
`motor_messages.h`). CAN FD, 11-bit identifier = message << 7 | node:

| Identifier | Message |
|------------|---------|
| 0x080 + node | `MotorCommand` to the node, 48 bytes |
| 0x180 + node | `MotorStatus`: an empty frame asks for it, the node answers with 64 bytes |
| 0x200 + node | text to the node, zero terminated |
| 0x280 + node | text from the node; a first byte of 0 marks a control packet, of which the "long packet" (type 2, text from byte 8) is printed |
| 0x7FF | enumerate; a node answers with an empty frame 0x780 + node |

**Transmitter** (`rtl/canfd_tx.vhd`). The tap's RS-485 driver sends the
frames: enabled for a dominant bit, off for a recessive one, with its data
pin set to the polarity the autodetect found for dominant. Frames are CAN FD
without bit-rate switch, so they run at 1 Mbit/s throughout; a CAN FD node
accepts them whatever its data rate is. Every bit is read back: losing
arbitration means waiting for the bus and trying again, a wrong bit or a
missing acknowledge ends the attempt, and after four attempts the terminal
says `not sent`. It only sends once the bus has been recognised as CAN, so a
silent bus has to carry one frame from somebody first. No error frames are
sent.

With the CAN Pmod in use the same frames go to its transceiver (JC4 low
for a dominant bit) and the tap's driver stays off. The Pmod's TX jumper has
to be on for them to reach the bus.

**Acknowledge.** With `/a` on, the decoder drives the ACK slot of every frame
whose CRC it found good. That is what a lone motor needs to stop repeating
its frames when no other node is on the bus; with it off the monitor stays
passive apart from the frames typed in.

**Not there yet.** 10BASE-T1S: the prompt shows `t1s` and nothing can be
sent. Text longer than 63 characters. The motor's other message types. Other
values in the graph.

## Trigger timing

Events are recognised when the symbol that defines them is complete, so the
pulse comes a fixed delay after the event on the wire: about 0.45 µs after the
first edge of a beacon (one 5B symbol plus pipeline), about 30 ns after the
last edge of an SSD, SFD or ESD symbol. CRC errors are known at ESDOK, i.e. at
the end of the packet. The last bit of a transmission has no edge after it;
it is complete about 60 ns after the line is released, which the two receivers
see directly, so events that end a transmission (ESD, heartbeat) come 100 to
140 ns after the last edge on the wire. The delay is constant, so set the
scope's trigger delay once.

## CAN and CAN FD

Wire CANH to A, CANL to B and bus ground to J3 pin 3 (GND), and leave the
JP1 shunt off (its 100 Ω is not a CAN termination). Dominant (about +2 V)
pulls one receiver low and recessive (0 V) leaves both high, so that
receiver's output is the bus level a CAN controller would see. If CANH and
CANL are swapped the other receiver carries it and the FPGA uses that one.

**Autodetect** (`rtl/proto_detect.vhd`). 10BASE-T1S swings both ways with an
edge at least every 80 ns, so the two receivers assert in turn. CAN drives one
way only and every frame starts with a dominant stretch of a whole nominal
bit. So: one receiver low for 500 ns means CAN on that receiver; 16
assertions in a row that alternate between the receivers within 120 ns of
each other mean T1S. The answer sticks until the other bus is seen; power-up
default is T1S. The first CAN frame after a change is spent on detection (the
decoder then waits for 11 recessive bits, as a CAN node does when it joins).
In CAN mode LED10 blinks once every two seconds and the OLED header shows
`CAN`.

### CAN Pmod on JC

The board in [`pmod/can_pmod/`](pmod/can_pmod/README.md) puts a CAN FD
transceiver (TCAN3414) on JC3, JC4, JC9 and JC10. The FPGA looks at one bus
at a time, and this one wins while it is running (`rtl/can_src.vhd`):

- **Tap in use, good frame on the CAN Pmod:** the CAN Pmod is the bus in use
  from that frame's ACK slot on. Good means the CRC matched; nobody has to
  acknowledge it. That first frame is spent on the change.
- **CAN Pmod in use:** everything reads it: triggers, LEDs, counters, bus
  view, terminal. The terminal's frames and acknowledges leave through it.
  The prompt shows `canp` and the Pmod's LED is lit.
- **Back to the tap:** only when the CAN Pmod has had no good frame for 3 s
  and then the tap shows a good CAN frame, a T1S beacon or a good T1S frame.
  A quiet CAN Pmod bus with nothing on the tap stays in use, so the terminal
  can still send on it.

A second decoder (`u_watch` in `rtl/top.vhd`) makes this possible: it reads
the interface that is not in use and only reports good frames. Nothing
plugged into JC reads as an idle bus (the pin has a pull-up), and a bus at
another bit rate never selects the Pmod.

What does not follow: `/m` and `/x` always measure the tap's receivers, and
the bus view's line trace is the transceiver's logic output, drawn as
"positive" for dominant. The status screens still say `CAN`, not which
interface. Not tried on the real board: the Pmod has not been built yet.

**Decoder** (`rtl/canfd_rx.vhd`). Passive: it never drives the bus and never
acknowledges (unless the terminal is told to, see "Terminal"). Classic CAN and ISO CAN FD, 11- and 29-bit identifiers, with or
without bit-rate switching, 1 Mbit/s nominal and 8 Mbit/s in the data phase
(generics `NBT`, `NSP`, `DBT`, in 5 ns steps). It follows the
transmitter by restarting its bit on every recessive-to-dominant edge, removes
stuff bits, checks the fixed stuff bits and the stuff count of FD frames, and
checks CRC15 / CRC17 / CRC21.

Its bit timing is its own and does not have to match the bus settings:

- Nominal: 65 %. The BRS bit is cut short at the transmitter's sample point
  (a 75 % node ends it after 0.79 µs), so it must be read before that.
- Data phase: no sample point. The tap sees a dominant bit end late (see the
  limits below): 65 ns with one node and 100 ns with another were measured,
  which leaves only the last 20 to 30 ns of a lone 125 ns recessive bit.
  Dominant edges are on time, so a bit counts as recessive if the bus was
  seen recessive at any time in it. "In it" ends about 10 ns before the
  bit does, by the decoder's clock: a fast transmitter lets go of the bus at
  once, and what the tap shows right after the bit belongs to the next one.
  How this is done has settings, see below.
- The length of the BRS bit depends on the transmitter's sample points. The
  decoder measures it on the edge into the (normally dominant) ESI bit and
  uses the last measurement for the CRC delimiter and for frames whose ESI
  bit is recessive.

**Decoder timing from the terminal.** `/r` lists five settings of the decoder
and `/r 5 0` sets one. They take effect at once and are back at their
power-up values after a reset (generics `G_RX_NSP`, `G_RX_FILT`, `G_RX_CATCH`,
`G_RX_HOLD`, `G_RX_WIN` of `top`).

| `/r` | what | range | power-up |
|------|------|-------|----------|
| 1 | nominal sample point, % of the bit. Later tolerates slower edges, but it must stay ahead of the point where the sender switches rate (its own sample point) | 50 to 85 | 65 |
| 2 | edge filter: samples in a row (10 ns each) that must agree before a level change counts as an edge | 1 to 3 | 2 |
| 3 | data phase: catch recessive pulses shorter than a clock (under 10 ns). They count as "seen recessive" and as edges to synchronise on. For a bus that lets go more than 105 ns late, together with 5 at 2. Not on a bus that rings: the ringing becomes bits | 0, 1 | 0 |
| 4 | data phase: recessive does not count for this many clocks (10 ns each) after a falling edge. Covers a reflection of that edge | 0 to 7 | 5 |
| 5 | data phase: a recessive level this many clocks after the end of a bit still counts for that bit. 0 for a transmitter that lets go at once; 2 reaches 15 ns past the bit and catches the last few ns of a lone recessive bit on a slow bus | 0 to 2 | 0 |

Which values a bus needs can be measured. `/m` prints two rows of counts (hex,
since the last `/m`) of the pulses the tap saw, by length: 4 ns per column from
0 to 63 ns, and one column for 64 to 127 ns. Longer pulses, which is all of
the nominal phase, are not counted (`rtl/can_meter.vhd`, from the 1 ns samples
of the SQI+ front end).

```
can 1> /m
pulse lengths at the tap since the last /m (counts in hex, fff: 4095 or more)
ns    0   4   8  12  16  20  24  28  32  36  40  44  48  52  56  60 64+
rec a67 32c 00e 000 000 000 000 000 000 027 556 095 106 00c 000 000 2f8
dom 98d 000 000 125 323 047 000 000 000 000 000 000 000 000 000 000 000
```

- `rec`, 12 ns and up: the lone recessive bits of the data phase. One is
  125 ns less the time the tap sees the bus let go late, so 36 to 55 ns means
  70 to 89 ns late (the motor here) and the last column 61 ns late or less
  (the PC's card). Under 20 ns settings 3 and 5 have to be 1 and 2; nothing
  left means the bus is too slow for this tap.
- `dom`, 12 to 23 ns: there are no dominant bits this short. This is
  ringing: one such pulse for every dominant stretch of the card's frames.
- The first columns of both rows are the edges of those, and chatter while a
  slow edge crosses the threshold.

`/x` shows where they are. `/x 1278` waits for a rate-switched frame with
identifier 0x4FE and records both receivers for 2048 ns from its BRS bit;
`/x` prints the recording as 16 lines of 128 ns, receiver U2 then U1, one hex
digit per 4 ns, a 0 bit where that receiver is asserted
(`rtl/tap_snap.vhd`). `tools/x_wave.py` turns a saved print into run lengths
and a picture. The PC's card and the motor on the same 1 / 8 Mbit/s bus
(`D` dominant, `r` recessive, ns):

```
card   r92 D129 r1 D1 r1 D21 r96 D380 r7 D15 r98 D130 r6 D16 r1 D1 r96 D130 r6 D17 r97 ...
motor  r89 D195 r547 D194 r52 D324 r46 D198 r294 ...
```

The motor's dominant bit comes out 70 ns too long and its lone recessive bit
is 46 to 52 ns: a slow edge, as described under "Late release" below. The card
lets go 4 ns after the bit ends, for 6 ns, then the line swings back over the
tap's 0.1 V for 16 ns and only then stays recessive. A decoder that still
counts recessive seen 15 ns after a bit for that bit (setting 5 at 2, how it
was until this was measured) reads every one of the card's dominant bits that
is followed by a recessive one as recessive whenever its clock lands in those
6 ns, and loses every rate-switched frame of the card.

The switches, LEDs and OLED slots keep their positions; 4, 8 and 9 keep their
meaning:

| SW   | TRIG0 fires on (CAN)                                                       | OLED |
|------|-----------------------------------------------------------------------------|------|
| 0    | start of frame, at the SOF sample point (0.65 µs after the edge)            | SOF  |
| 1    | FD frame (FDF bit recessive)                                                | FDF  |
| 2    | bit-rate switch: BRS bit recessive (at its sample point)                    | BRS  |
| 3    | ACK slot dominant                                                           | ACK  |
| 4    | good frame: CRC right, acknowledged, EOF intact (at the last EOF bit)       | EOK  |
| 5    | ESI recessive: the transmitter is error passive                             | ESI  |
| 6    | ACK slot recessive: nobody acknowledged                                     | NAK  |
| 7    | overload flag (dominant in the last EOF bit or the intermission)            | OVL  |
| 8    | CRC error (CRC or FD stuff count wrong)                                     | CRC  |
| 9    | stuff error (six equal bits, which is also an error flag) or a wrong fixed-form bit | STF |
| 10   | TRIG0 pulse width, as before                                                |      |
| 11   | identifier complete and its low four bits equal SW15..SW12                  | ID   |

TRIG1 pulses on every start of frame, TRIG2 is high during the fast data
phase (from the end of the BRS bit to the CRC delimiter's sample point), TRIG3 pulses on any
error (CRC, stuff, form, no ACK). LED15..12 show the low four bits of the last
identifier, LED11 is lit while frames are on the bus. Display modes: 0 good
frames per second, 1 frame starts per second, 2 CRC errors, 3 stuff/form
errors; modes 4 and 5 (SQI+) and the OLED's SQI+ bar are T1S only. The OLED's
last slot counts frames with a 29-bit identifier (`EXT`).

Limits and things not yet tried:

- **Late release.** The tap's receivers switch at about 0.1 V where a CAN
  transceiver switches at 0.5 to 0.9 V, so they follow the slow recessive
  edge almost down to zero. On a real 1 / 8 Mbit/s bus (nodes at 75 % nominal
  sample point) dominant bits came out 40 ns too long from one node and 80 ns
  from another, with a 10 to 20 ns wobble at the end, and the other receiver
  showed a 100 ns undershoot after each one. The decoder reads this cleanly;
  in simulation it tolerates up to 105 ns as it starts up, and 122 ns with
  `/r 3 1` and `/r 5 2` (which a bus that rings does not survive, see
  "Decoder timing from the terminal"). A bus that lets go more slowly than
  that will show false stuff and CRC errors: at 125 ns nothing of a lone
  recessive bit reaches the receiver, and no setting brings it back. `/m`
  shows how close a bus is.
- **Ringing.** A CAN transceiver, switching at 0.5 to 0.9 V, does not notice
  the line swinging back to 0.2 V after a fast edge; the tap does. What was
  measured is handled (above); ringing that lasts longer than a clock or two
  would need the edge filter (`/r 2 3`) or a better terminated bus.
- Bit rates are fixed at build time.
- The ID trigger only compares four bits, because there are only four
  switches.
- An FD frame whose ESI bit is recessive has no edge at the start of the fast
  phase, so the decoder uses the BRS bit length it measured on an earlier
  frame. If the very first rate-switched frame after power-up is one of
  these, it is misread.
- A recessive `res` bit (CAN XL) ends the frame as a form error.

## Signal quality from timing jitter (SQI+)

Every transmission gets a signal-quality figure on the same 0..31 scale as
the LAN8670 Rev D0's OPEN Alliance "DCQ SQI+" register (see
`arb/README.md`: on the bench that PHY reports SQI+ ≈ 33 − 8.8·σ for Gaussian
edge jitter σ in ns rms), but per frame instead of after a measurement
window, and visible on the seven-segment display (modes 4 and 5).

- `rtl/clk_gen.vhd`: an MMCM makes 250 MHz, 250 MHz + 90° and an aligned
  125 MHz from the 100 MHz oscillator.
- `rtl/oversample_in.vhd`: each receiver pin goes through an ISERDESE2 in
  oversampling mode, which samples it at 0/90/180/270° of the 250 MHz clock,
  i.e. every 1 ns; two periods are gathered into eight samples per 125 MHz
  clock so the arithmetic has an 8 ns budget. The ISERDES pass-through output
  feeds the existing 100 MHz decoder, so nothing else changes.
- `rtl/edge_time.vhd` (125 MHz): timestamps every receiver assertion,
  classifies each interval as a half (40 ns) or full (80 ns) cell, takes its
  error e against nominal and the difference d between e and the previous e
  of the same kind (half/full × edge polarity). Differences cancel
  duty-cycle distortion, the delay mismatch between the two receivers and the
  transmitter's clock offset, so no mean has to be subtracted. It sums d² and
  counts, and hands S and N over at the end of the transmission (192 ns
  without an edge).
- `rtl/sqi_calc.vhd` (100 MHz): var(d) = 4σ² + 1/3 ns² for edge jitter σ and
  1 ns sampling, so SQI+ is the largest k with S < N·(4σ_k² + 1/3),
  σ_k = (33 − k)/8.8 ns: at most 32 multiply-and-compare steps, no division.
  A generic `SQI_FLOOR2_X256` (σ_floor² × 256) subtracts the receivers' own
  jitter once it has been measured against a PHY on a clean signal. The
  divider that produces S·256/N for mode 5 is for that calibration: on a
  clean line it reads about 85 (1/3 × 256); the floor is (value − 85)/4.
  The display stops at 9999, which is an rms jitter of about 3 ns.
- `sim/tb_sqi.vhd`: a jittered DME transmitter checks the scale: σ = 0, 0.5,
  1, 2, 3, 4 ns give 31, 28, 24, 15, 7, 0, and a 4 ns receiver skew changes
  nothing. Transmissions shorter than 64 intervals are ignored.

Status: simulated (GHDL, behavioural clocks and samplers via the `G_SIM`
generic), not yet built or tried on the board. Things to check on the first
Vivado build: the ISERDESE2 oversample timing (the four outputs are
re-registered on the 250 MHz clock; Q4 changes only 1 ns before that edge),
the 250 → 125 MHz hand-off register in `oversample_in.vhd` (a related-clock
path with a 4 ns budget), the MMCM/BUFG placement, and `set_clock_groups` in
`constraints/top_timing.xdc`.
On hardware, compare mode 4 against `tools/t1s0_phy_regs.py --dcq` on the
host PHY while `tools/sqi_sweep.py` steps the generator's jitter; the
receivers' floor then goes into `SQI_FLOOR2_X256`.

## How it decodes

- `rtl/dme_rx.vhd`: samples both receiver outputs at 100 MHz, takes an edge
  whenever either one asserts (exactly one does for every transition on the
  wire), and measures the time between edges. Every 80 ns bit cell starts
  with a transition; a 1 has another one 40 ns later. Both outputs high for
  30 ns means the line was released, which closes the last cell and is
  SILENCE; the first edge after SILENCE is a symbol boundary. A line held at
  one level for 160 ns counts as silent too.
- `rtl/t1s_pcs_rx.vhd`: assembles 5B symbols (LSB first) and follows the
  transmission: `J J H H`, nine discarded symbols while the x^17+x^14+1
  self-synchronising descrambler locks, preamble nibbles 5 until the SFD
  nibble D, data (low nibble of each octet first) with a running Ethernet
  CRC-32, then `T R` / `T K` / `T S` / `R R`. BEACON is a run of N symbols,
  COMMIT a run of J, a run of T from silence is heartbeat/suspend signalling.
- `rtl/plca_track.vhd`: after a beacon, counts transmit opportunities
  (32 bit times of silence each, or one per transmission) to attribute each
  packet to a PLCA node ID.
- `rtl/proto_detect.vhd`, `rtl/canfd_rx.vhd`: the CAN side, see
  [CAN and CAN FD](#can-and-can-fd). `rtl/can_src.vhd`: tap or CAN Pmod. `rtl/can_meter.vhd`, `rtl/tap_snap.vhd`:
  the pulse lengths and the 1 ns recording for the terminal's `/m` and `/x`.
- `rtl/top.vhd`: switches, LEDs, display, pulse stretching.
- `rtl/oled_status.vhd`: the OLED subsystem (rate counters, text screen, SSD1331 driver).

Constants (symbol codes, timings, PLCA defaults) are in `rtl/t1s_pkg.vhd`
with their sources. The ESDJAB symbol value is the one thing not confirmed
from public documents; a wrong guess only moves jabber from the ESDJAB
event to the protocol-error event.

Known limits: node IDs assume the default `to_timer` of 32 bit times and a
node that pauses within a burst for longer than 160 ns is counted as the next
ID; on a CSMA/CD (non-PLCA) segment node IDs are meaningless (LED10 off).
Symbol alignment trusts the first edge after silence, which is why the tap
has two receivers (rev A/B had one and missed the first edge of transmissions
starting with a positive half bit; see Polarity in `pmod/README.md`).
Data-dependent triggers (addresses, payload patterns) are not implemented.

## Build and test

```sh
cd t1s_trigger
./go.sh                                   # Vivado: synth, place, route, bitstream, program over JTAG
CI=1 ./go.sh                              # build only
../ci/vivado.sh -mode batch -source flash.tcl   # write top.bin to the SPI flash (after a build)
docker run --rm -v "$PWD/..":/src -w /src/t1s_trigger hdlc/ghdl:yosys sim/run.sh   # testbenches
```

`./go.sh` loads the FPGA over JTAG only, which is lost at power-off.
`flash.tcl` writes the build to the board's SPI flash; with jumper JP1 on QSPI
the design then loads at power-on. The Basys 3 shipped with two flash chips:
if Vivado reports an ID mismatch, run it again with
`FLASH_PART=s25fl032p-spi-x1_x2_x4` (Spansion, older boards; the default is
the Macronix `mx25l3273f-spi-x1_x2_x4`).

`sim/tb_top.vhd` contains a behavioural 10BASE-T1S transmitter (DME, 4B/5B,
scrambler, FCS) driving a model of the two fail-safe receivers, alternates the
polarity each transmission starts with, and exercises beacons, transmit-opportunity counting, commit,
good/bad FCS, ESDERR, ESDJAB, bursts, runts, invalid symbols, truncated
transmissions, DME violations, heartbeat and the switch gating and pulse
widths. `sim/tb_oled.vhd` checks the OLED power-up sequence and the rendered
frame, `sim/tb_seg7.vhd` the decimal seven-segment digits. `sim/tb_vga.vhd`
follows one VGA frame pixel by pixel (sync timing, text colours, each graph
drawn) and writes it to `sim/vga_frame.ppm`, with made-up bus traffic for the bus view; `-gMODE=n` and `-gCAN=true`
render the other modes and the CAN screen, `-gREAL_FRAMES=n` checks the
once-per-frame column timing (the other runs take a column per line to fill
the graphs quickly), `-gFADE=n` sets the bus view's fade. `sim/tb_scope.vhd` is the
bus view's capture side on its own: every trigger read back, also with
overlapping windows, the colour steps of a pulse that is always there and of
one that comes with every sixteenth trigger, fading, and triggers faster than
can be read back (some dropped, the red trigger line, nothing else wrong).
All are run by `ci/check.sh`; the Vivado workflow builds the bitstream.

`sim/tb_canfd.vhd` (run with `sim/run_canfd.sh`, also in `ci/check.sh`) puts
two CTU CAN FD controllers from `third_party/CTU-CAN-FD` on a simulated bus,
one sending and one acknowledging, with a clock 0.3 % off the monitor's and a
tap model that releases dominant 80 ns late (generics `RX_LATE_NS`,
`NOM_SP_TQ` for the nodes' sample point; CI runs it a second time as the
fast, ringing transmitter that was measured, `-gRX_LATE_NS=4 -gBOUNCE_NS=17`;
the decoder's settings are generics too), and
checks that the decoder agrees with them on 38 frames: classic and FD, base
and extended, every data length class, all-zero and all-one data, frames
whose CRC or data field ends on a stuff bit. It then flips a bit only the
monitor sees (CRC error), disturbs the bus (error flag), removes the
acknowledging node (no ACK), swaps CANH/CANL, and switches to T1S activity and
back to check the autodetect. Last it plugs a model of the CAN Pmod's
transceiver into JC on the same bus and checks that one good frame selects
it, that the top level then decodes with the tap dead, that it stays in use
while quiet, and that the tap takes over again only after the hold time. It needs the submodule
(`git submodule update --init third_party/CTU-CAN-FD`).

`sim/tb_term.vhd` (`sim/run_term.sh`) is the terminal on the same kind of bus:
one CTU CAN FD controller plays the motor, a second one is another node.
Commands are typed in through the serial port; the test checks the frames the
terminal sends (identifier, length, data, and that a real controller
acknowledges them), what it prints for text, long packets, `MotorStatus` and
enumerate answers, the acknowledge it gives with `/a`, and the message when
nobody answers, line editing and history, and the graph's requests. With a
model of the CAN Pmod on JC it checks frames in, text out and the
acknowledge through the Pmod, with the tap's driver off, and the way back.
`sim/tb_vterm.vhd` draws one frame of the text screen into
`sim/term_frame.ppm` and, with `-gPLOT=true`, one of the graph with made-up
samples into `sim/plot_frame.ppm`. `sim/tb_ps2.vhd` sends scan codes to the
keyboard receiver in both layouts.

### Waveforms

```sh
docker run --rm --user "$(id -u)" -v "$PWD/..":/src -w /src/t1s_trigger hdlc/ghdl:yosys sim/run.sh --wave
gtkwave sim/tb_top.ghw sim/tb_top.gtkw    # or --vcd and any VCD viewer (Surfer, VS Code WaveTrace, ...)
```

GTKWave opens with an empty wave panel: the `.gtkw` save files (`sim/tb_top.gtkw`,
`sim/tb_oled.gtkw`) preload the line, decoder, event and trigger signals. To
add more, expand `top` > `tb_top` in the tree at the top left, click an
instance, and drag signals from the list below it into the wave panel (or
Search > Signal Search Regexp). Right-click a vector > Data Format to switch
between binary, hex and decimal. `sim/t1s_symbols.txt` is a GTKWave translate
filter that shows a 5B code as its symbol name (`J SYNC / COMMIT`, `H SSD`,
data nibbles as `0`..`F`); the tb_top save file applies it to `sym_q` in the
PCS, which holds the last complete symbol (`sym_valid` pulses when it lands;
`sym_sr` is the shift register filling up behind it; `dnib_q`/`dnib_valid`
do the same for the descrambled data nibble). The filter can be put
on any 5-bit signal with Data Format > Translate Filter File.

`--wave` writes `sim/tb_top.ghw` and `sim/tb_oled.ghw` (GHDL's own format:
small, keeps records and enums such as the PCS state); `--vcd` writes VCD
(10x bigger, bits and vectors only). Without a viewer, `sim/vcd2svg.py` draws
a window of chosen signals as an SVG for a browser or editor:

```sh
python3 sim/vcd2svg.py sim/tb_top.vcd -l                    # list signal names
python3 sim/vcd2svg.py sim/tb_top.vcd ssd.svg -f 11.9us -t 13.3us \
    line_p line_n dut_core.u_dme.bit_valid dut_core.u_dme.bit_val dut_core.u_pcs.sym_sr dut_core.ev_ssd
```

Names are matched by their tail, so `u_dme.start` is enough as long as it is
unambiguous (`dut_core.` and `dut_top.u_mon.` both contain a decoder).

## Sources

- IEEE 802.3cg Clause 147 drafts on ieee802.org (comment resolution r2.0,
  Sept 2018; D0.3, Nov 2017): 4B/5B table, DME rules, scrambler, PCS state
  machines, PLCA timers.
- OPEN Alliance 10BASE-T1S PCS compliance test suite v1.0 and TC14/TC10
  sleep/wake specification 1.0: final symbol names (SSD = H, ESDOK/ESDBRS = R,
  ESD/HB/SUSPEND = T), packet structure, nine-symbol descrambler lock.
- Microchip LAN867x datasheet: PMA transmitter 0.8–1.2 V differential,
  receiver input impedance and capacitance.
