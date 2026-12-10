"""can_pmod board: placement and hand-written routing. 2 layers, 18 x 35.5 mm.

Coordinates: mm from the board's top-left corner, x right, y down, seen from the top (component side).
The Pmod plug J1 is on the top edge with its pins pointing up, at the RIGHT end of that edge: the right edge
of the board is flush with the end of the plug, because on the Basys 3 that side faces JB (see netlist.py).

    y  0 +------------------+
         | D1 R3    J1 2x4  |   J1: even pads (lower pins, Pmod 12 11 10 9) at y 4.46, odd pads (upper pins,
       8 |        C2        |       Pmod 6 5 4 3) at y 7.0; x 8.965 (3.3 V), 11.505 (GND), 14.045, 16.585
         |        C1   JP2  |   C2, C1 straight under the 3.3 V and ground pads, on the way to U1 pins 3 and 2
      16 |        U1        |   U1 turned so that 4 3 2 1 (RXD VCC GND TXD) face the plug and
         |               R1 |       5 6 7 8 (SHDN CANL CANH STB) face the bus connectors
      21 |     J3  G L H    |
      25 | R2    JP1        |   CANL -- R2 -- TERM -- JP1 -- CANH
      31 |     J2  L H      |   screw terminal, wires enter from the bottom edge
    35.5 +------------------+

Everything is on the top layer except one 2.5 mm link under J1 (3.3 V, pad 1 to pad 2), which the RXD track
crosses on top on its way between the two pad rows. The bottom layer is otherwise one ground pour.
"""
import os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, '..', 'kgen')); sys.path.insert(0, HERE)
import netlist, pcb, project

W, H = 18.0, 35.5
TW, PW, BW = 0.25, 0.4, 0.3                            # signal, supply and bus track widths
GND, V33 = 'GND', '+3V3'
XV = 8.965                                             # the 3.3 V column: J1 pad 1, both capacitors, U1 pin 3
Y_ODD, Y_EVEN = 7.0, 4.46                              # J1 pad rows; the plug's body ends 0.42 mm inside the top edge
Y_CH = (Y_ODD + Y_EVEN) / 2                            # the channel between the two rows
UX, UY = XV + 0.635, 15.75                             # U1 centre

d = netlist.build()
b = pcb.Board(d, 2, track=TW, via=(0.6, 0.3), clearance=0.2)
b.outline(W, H)
b.check = True

def at(ref, num, x, y):
    p = b.pad(ref, num)
    assert abs(p[0] - x) < 0.006 and abs(p[1] - y) < 0.006, (ref, num, p, (x, y))

# ---------------------------------------------------------------- placement
b.place('J1', XV, Y_ODD, 90)
at('J1', 1, XV, Y_ODD); at('J1', 2, XV, Y_EVEN); at('J1', 7, XV + 7.62, Y_ODD); at('J1', 8, XV + 7.62, Y_EVEN)
assert XV + 7.62 + 1.32 < W, 'the plug must end inside the right edge'
b.put('C2', (XV, 9.6), (1, 0))                         # pad 1 (+3V3) on the column, pad 2 (GND) to the right
b.put('C1', (XV, 11.17), (1, 0))
b.place('U1', UX, UY, 270)
at('U1', 4, UX - 1.905, UY - 2.475); at('U1', 3, XV, UY - 2.475); at('U1', 1, UX + 1.905, UY - 2.475)
at('U1', 5, UX - 1.905, UY + 2.475); at('U1', 8, UX + 1.905, UY + 2.475)
b.place('JP2', 14.2, 10.7, 0)                          # TX enable: pad 1 (from the plug) above pad 2 (to U1)
XS = XV + 7.62                                         # the STB column, under J1 pad 7
b.put('R1', (XS, 19.9), (0, 1))                        # pad 1 STB, pad 2 GND below it
XH, XL, XG = 10.87, 8.33, 5.79                         # bus columns at J3
b.place('J3', XH, 21.4, 270)
at('J3', 1, XH, 21.4); at('J3', 2, XL, 21.4); at('J3', 3, XG, 21.4)
YT = 25.05                                             # the termination row
b.place('JP1', XH, YT, 270)
at('JP1', 1, XH, YT); at('JP1', 2, XL, YT)
b.put('R2', (5.612, YT), (-1, 0))                      # pad 1 TERM towards JP1, pad 2 CANL to the left
b.place('J2', 5.5, 30.6, 0)
at('J2', 1, 5.5, 30.6); at('J2', 2, 9.0, 30.6)
b.put('R3', (6.425, 2.9), (-1, 0))                     # pad 1 LED (from the plug) at the right
b.put('D1', (1.713, 2.9), (1, 0))                      # pad 1 cathode at the left
for ref, num, net in (('U1', 3, V33), ('U1', 2, GND), ('U1', 5, GND), ('U1', 6, 'CANL'), ('U1', 7, 'CANH'), ('R2', 2, 'CANL'),
                      ('J2', 1, 'CANL'), ('J1', 6, 'RXD'), ('J1', 5, 'TXD'), ('J1', 7, 'STB'), ('J1', 8, 'LED'), ('D1', 1, GND)):
    assert b.pad_net(ref, num) == net, (ref, num, b.pad_net(ref, num))

# ---------------------------------------------------------------- supply and bypass capacitors first
b.track(V33, [('J1', 1), ('C2', 1), ('C1', 1), ('U1', 3)], w=PW)
b.track(V33, [('J1', 1), ('J1', 2)], 'B', PW)          # the one bottom-layer track
xg = b.pad('C1', 2)[0]
b.track(GND, [('J1', 3), (XV + 2.54, 7.95), (xg, 7.95 + XV + 2.54 - xg), ('C2', 2), ('C1', 2), (xg, 12.0), (UX + 0.635, 12.0 + xg - UX - 0.635), ('U1', 2)], w=PW)
b.track(GND, [(xg, 10.385), (11.6, 10.385)], w=PW); b.via(GND, 11.6, 10.385)      # ground via between the two capacitors
b.track(GND, [('U1', 5), (UX - 1.905, 21.4 - (UX - 1.905 - XG)), ('J3', 3)])       # SHDN to ground at J3's ground pin

# ---------------------------------------------------------------- logic
b.track('RXD', [('U1', 4), (UX - 1.905, Y_CH), (XV + 5.08, Y_CH), ('J1', 6)])     # up the left of J1, then between its rows
b.track('TXD', [('J1', 5), (XV + 5.08, 8.6), (14.2, 8.6 + 14.2 - XV - 5.08), ('JP2', 1)])
b.track('TXD_T', [('JP2', 2), (UX + 1.905, 13.24), ('U1', 1)])
b.track('STB', [('U1', 8), (UX + 1.905, 19.9), ('R1', 1), ('J1', 7)])
b.track(GND, [('R1', 2), (XS, 22.8)]); b.via(GND, XS, 22.8)
b.track('LED', [('J1', 8), (XS, 2.9), ('R3', 1)])      # along the top edge, under the plug's plastic body
b.track('LED_A', [('R3', 2), ('D1', 2)])
b.track(GND, [('D1', 1), (1.713, 4.3)]); b.via(GND, 1.713, 4.3)

# ---------------------------------------------------------------- bus
b.track('CANH', [('U1', 7), (UX + 0.635, 21.4), ('J3', 1), ('JP1', 1), (XH, 30.6 - (XH - 9.0)), ('J2', 2)], w=BW)
b.track('CANL', [('U1', 6), (XV, 21.4), ('J3', 2), (XL, 22.7), (XL - 0.9, 23.6), (4.5, 23.6), (3.788, 24.312), ('R2', 2),
                 (3.788, 30.6 - (5.5 - 3.788)), ('J2', 1)], w=BW)
b.track('TERM', [('R2', 1), ('JP1', 2)], w=BW)

# ---------------------------------------------------------------- ground pour, silkscreen
b.zone(GND, 'B', [(0, 0), (W, 0), (W, H), (0, H)], clearance=0.25, solid=False)
for s, x, y in (('G', XG, 23.22), ('L', XL, 23.22), ('H', XH, 23.22), ('L', 2.0, 30.6), ('H', 12.5, 30.6), ('TERM', 14.3, 24.4), ('TX', 14.2, 16.5),
                ('3V3', 6.35, Y_ODD)):
    b.text(s, x, y, size=0.8)
b.text('PLUG AT 3V3 END OF JC', 2.6, 13.6, size=0.8, rot=90)
for s_, x, y in (('G', XG, 23.3), ('L', XL, 23.3), ('H', XH, 23.3), ('L', 5.5, 28.2), ('H', 9.0, 28.2), ('3V3', XV, 9.0), ('GND', XV + 2.54, 9.0)):
    b.text(s_, x, y, layer='B', size=0.9)              # the same names on the bottom, where no track runs through them
b.text('can_pmod A', 15.6, 30.4, size=0.9, rot=90)
# reference texts: where each can be read, clear of pads
for name, x, y in (('D1', 2.5, 1.4), ('R3', 5.6, 1.4), ('J1', 12.7, 8.8), ('C2', 6.4, 9.6), ('C1', 6.4, 11.17), ('U1', 5.3, UY), ('JP2', 14.2, 15.3),
                   ('R1', 14.9, 20.7), ('J3', 13.7, 21.4), ('JP1', 13.7, 25.9), ('R2', 4.7, 26.62), ('J2', 12.4, 32.6)):
    t = b.fp[name].Reference()
    t.SetPosition(pcb.mm(x, y)); t.SetTextAngleDegrees(0)
    t.SetTextSize(pcb.VECTOR2I(pcb.FromMM(0.8), pcb.FromMM(0.8))); t.SetTextThickness(pcb.FromMM(0.15))

if __name__ == '__main__':
    out = os.path.join(HERE, 'can_pmod.kicad_pcb')
    b.report()
    b.save(out, fill='--nofill' not in sys.argv)
    if '--nofill' not in sys.argv:                         # the ground pour must be one piece
        import pcbnew
        for z in pcbnew.LoadBoard(out).Zones():
            n = z.GetFilledPolysList(z.GetLayer()).OutlineCount()
            print(f'zone {z.GetZoneName()}: {n} piece' + ('' if n == 1 else 's  <-- NOT ONE PIECE'))
    os.makedirs(os.path.join(HERE, 'out'), exist_ok=True)
    project.drc(HERE, 'can_pmod', show=int(os.environ.get('SHOW', 8)), parity='--noparity' not in sys.argv)
    if '--png' in sys.argv:
        pcb.render(out, os.path.join(HERE, 'out', 'top.png'), 'F.Cu,F.Silkscreen,F.Fab,Edge.Cuts', dpi=600)
        pcb.render(out, os.path.join(HERE, 'out', 'bottom.png'), 'B.Cu,Edge.Cuts', dpi=600)
        pcb.render(out, os.path.join(HERE, 'out', 'courtyard.png'), 'F.Cu,F.Courtyard,Edge.Cuts', dpi=600)
