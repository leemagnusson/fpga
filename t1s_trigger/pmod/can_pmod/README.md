# CAN FD transceiver Pmod (`can_pmod`)

A proper CAN FD transceiver for the Basys 3, on a small plug for connector
**JC**. Two layers, 18 x 35.5 mm, 12 parts. Revision A, **not built yet**.

```
CAN bus (CANH, CANL, GND) --> J2 screw terminal / J3 header --> U1 TCAN3414 --> RXD --> JC10
                                    |                             ^-- TXD <-- JP2 shunt <-- JC4
                                    |- JP1 shunt + R2: optional 120 R termination
                                                                  STB <-- JC3 (2k2 to ground: normal mode)
                                                          LED D1 <-- 1 k <-- JC9
```

Why: the [T1S tap](../README.md) listens to CAN with two RS-485 receivers
that switch at about +-0.1 V, so they also see the ringing on a badly
terminated bus (see "Ringing" in `../../README.md`). A CAN transceiver
switches at 0.5 to 0.9 V, as every node on the bus does.

![top](out/3d_top.png)

## The plug: 2 x 4, at the 3.3 V end of JC

A Pmod OLEDrgb in JB is 1.4 inch wide and covers the first pin column of JC.
So this board uses a 2 x 4 header that takes only the four columns at the
3.3 V end of the socket (Pmod pins 3 to 6 and 9 to 12), and its edge on that
side is flush with the end of the header.

**Plug it in at the 3V3 end of JC, components up.** The silkscreen says so,
and marks the 3V3 pin. One or two columns off, the board gets no supply and
its ground lands on FPGA pins; nothing is damaged, nothing works.

| Pmod pin | Basys 3 | FPGA pin | Signal | FPGA | Note |
|---------:|---------|----------|--------|------|------|
| 3  | JC3  | N17 | STB | out | low: normal mode. The board pulls it low (R1), so it also works undriven. High: standby |
| 4  | JC4  | P18 | TXD | out | low drives the bus dominant. Reaches U1 only with the JP2 shunt fitted |
| 9  | JC9  | P17 | LED | out | high lights D1 |
| 10 | JC10 | R18 | RXD | in  | bus level: low = dominant |
| 5, 11 | | | GND | | |
| 6, 12 | | | 3.3 V | | |

`can_pmod_jc.xdc` holds these as constraints and `pinmap.json` as data; both
are written by `gen_xdc.py` from the netlist, with the port names of
`../../rtl/top.vhd`; the same four lines are in
`../../constraints/top_physical.xdc`. The receive pin gets a pull-up there,
so an empty socket reads as an idle bus.

**What the FPGA does with it.** It listens on JC10 all the time. One frame
with a good CRC and this board is the bus in use, in place of the tap on JA:
triggers, counters, bus view and terminal read it, the terminal sends and
acknowledges through it, and D1 lights. It gives the bus back to the tap
only after 3 s without a good frame here and then a good frame there. STB is
held low. See "CAN Pmod on JC" in [the project README](../../README.md).
This is simulated with a model of the transceiver; no board exists yet.

## Connectors and jumpers

| Ref | What | Pins |
|-----|------|------|
| J1  | 2 x 4 right-angle header | the Pmod plug |
| J2  | 3.5 mm screw terminal | left = CANL, right = CANH (marked L, H) |
| J3  | 1 x 3 header, same bus | 1 = CANH, 2 = CANL, 3 = GND (marked H, L, G) |
| JP1 | 1 x 2 header + shunt, "TERM" | shunt on: 120 R across the bus. Leave it off unless this board is one end of the bus |
| JP2 | 1 x 2 header + shunt, "TX" | shunt off: the board cannot drive the bus, whatever the FPGA does. Shunt on: the FPGA can acknowledge and send |
| D1  | green LED | lit while this board is the bus in use |

## Parts

| Ref | Value | Part | JLCPCB |
|-----|-------|------|--------|
| U1 | TCAN3414, SOIC-8 | TI TCAN3414DR | C22396693 |
| C1 | 100 nF 0603 | Yageo CC0603KRX7R9BB104 | C14663 (basic) |
| C2 | 4.7 uF 0603 | Samsung CL10A475KO8NNNC | C19666 (basic) |
| R1 | 2k2 0603 | Uniroyal 0603WAF2201T5E | C4190 (basic) |
| R2 | 120 R 0805 | Uniroyal 0805W8F1200T5E | C17437 (basic) |
| R3 | 1 k 0603 | Uniroyal 0603WAF1001T5E | C21190 (basic) |
| D1 | green 0603 | NationStar NCD0603G1 | C84267 |
| J1 | 2 x 4 right-angle header | CJT A2541WR-2x4P | C239335 |
| J2 | 2-pin 3.5 mm terminal | Kefa KF350-3.5-2P (or Phoenix 1984617) | C474892 |
| J3 | 1 x 3 header | Boomele 2.54-1*3PPin | C49257 |
| JP1, JP2 | 1 x 2 header | Hanxia PZ2.54-1x2P | C32713268 |
| SH1, SH2 | 2.54 mm jumper cap, on JP1 and JP2 | Boomele "2.54 Short Circuit Cap Opening" | C5305 |

All were in stock on 2026-12-10. **Fit the TCAN3414 only**: pin 5 is its shutdown input and is tied
to ground here; on a TCAN3413 the same pin is a supply.

## Files and how to rebuild

The board is generated, never drawn (the method is `../kgen`):

| File | What |
|------|------|
| `netlist.py` | the circuit: parts, footprints, pin to net, the Pmod pin plan |
| `rules.py` | board rules: 0.2 mm space, 0.25 mm tracks, 0.6 / 0.3 mm vias |
| `gen_sch.py` | writes the schematic, runs KiCad's ERC, compares KiCad's netlist with the model |
| `gen_pcb.py` | placement and every track, by hand, in board millimetres; runs KiCad's DRC |
| `gen_xdc.py` | FPGA constraints and pin map |
| `../jlc_parts.json` | part number to JLCPCB code |
| `fab/` | JLCPCB upload files, from `python3 ../kgen/fab.py can_pmod` (run in `..`) |

```sh
python3 gen_sch.py && python3 gen_pcb.py --png && python3 gen_xdc.py
(cd .. && python3 kgen/fab.py can_pmod)
```

### Boards that arrive with the jumpers fitted

The two jumper caps are in the BOM and the placement file as SH1 and SH2, at
the positions of JP1 and JP2 (`ACCESSORIES` in `netlist.py`). JLCPCB fits
such parts by hand ("manual insertion", a small fee per part, see their help
page on personalized services). To make sure it happens:

- order **Standard** PCBA (the through-hole connectors need it anyway);
- paste `fab/can_pmod_order_notes.txt` into the order remark;
- in the placement preview SH1 and SH2 show as a dot on each jumper header:
  their library has no real footprint for a cap. That is expected.

Both jumpers closed means: termination **on** and transmit **enabled**. Pull
the TERM cap (and park it on one pin) when the bus already has its two
terminations.

Needs KiCad 9 with its Python module (`pcbnew`). `fab.py` fetches JLCPCB's
own footprint of each part (only the part code is sent) to fit the placement
angles.

## State of the checks

- ERC 0. DRC 0 errors, 0 unconnected, schematic parity 0. Netlist parity OK.
- Clearance bookkeeping 0 problems. All 12 parts placed.
- Ground pour (bottom layer): one piece.
- DRC warnings left, all silkscreen: 9 "clipped by board edge" (J1 and J2
  outlines reach past the edge by design), 5 "silkscreen overlap" (reference
  texts near header outlines).
- Placement fit against JLCPCB's footprints: every pad within 0.13 mm. One
  remark, on J1 (see below).

## Weak spots, and what nobody has checked

This is **not** a design review, and nothing is proven until a board runs.

1. **The fit beside the OLED** was worked out from numbers: Pmod sockets are
   0.9 inch apart (Digilent's specification) and the OLEDrgb is 1.4 inch
   wide, which leaves about 2.5 mm. The clearance, and that the 3.3 V end of
   JC is the end away from JB, were then checked against the real Basys 3 by
   its owner (2026-12-10). No board has been plugged in yet.
2. **J1 in JLCPCB's preview.** Their footprint numbers the header's pads the
   other way round, so the angle was fitted by shape. Their outline says the
   pins point off the board at the angle in the file; look at the preview and
   confirm it. J2: the wire holes must face the board edge.
3. **J2 is a KF350 on KiCad's Phoenix footprint.** Same 3.5 mm pitch; its
   7 x 7 mm body stays inside the courtyard. JLCPCB has no footprint for the
   Phoenix part.
4. **No extra bus protection.** No ESD diode and no common-mode choke; the
   TCAN3414's own protection is all there is (+-58 V bus fault, +-10 kV IEC
   ESD, by its data sheet). That keeps the load on the bus small.
5. **RXD runs between the two pad rows of J1**, 0.295 mm from the pads on
   each side (the rule is 0.2 mm). The LED track runs under the plug's
   plastic body.
6. **The left part of the board overhangs the socket by about 7 mm**, along
   the Basys 3's edge. Digilent's own wide Pmods overhang more, but nothing
   was measured there.
7. **U1's schematic symbol is hand-made** from table 4-1 of TI's data sheet
   SLLSFS8A (KiCad has none for this part).
8. The through-hole ground pads have thermal reliefs; the three vias do not.
9. **The jumper caps depend on JLCPCB's manual step.** Whether they accept
   the two placement lines without a question was not tried; they may ask
   by e-mail.
