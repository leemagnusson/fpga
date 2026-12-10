"""can_pmod: a CAN FD transceiver on a small Pmod plug, for the Basys 3 connector JC.

    CAN bus (CANH, CANL, GND) --> J2 screw terminal / J3 header --> U1 TCAN3414 --> RXD --> Pmod IO10
                                        |                             ^-- TXD <-- JP2 (shunt) <-- Pmod IO4
                                        |- JP1 (shunt) + R1: optional 120 R termination
                                                                      STB <-- Pmod IO3 (2k2 to ground: normal mode)
                                                              LED D1 <-- 1 k <-- Pmod IO9

The plug is a 2 x 4 header, not the usual 2 x 6: it takes the four columns at the 3.3 V end of a Pmod socket
(Pmod pins 3 to 6 and 9 to 12). On the Basys 3 that end of JC is the one away from JB, so the board clears a
Pmod OLEDrgb in JB, whose 1.4 inch wide board covers the first column of JC.

U1 pinout: TI data sheet SLLSFS8A (TCAN3413, TCAN3414), November 2023, table 4-1, D package (SOIC-8):
    1 TXD  in, pull-up          8 STB  in, pull-up (high: standby)
    2 GND                       7 CANH
    3 VCC  3.3 V                6 CANL
    4 RXD  out                  5 SHDN in, pull-down (high: shutdown) on the TCAN3414; VIO on the TCAN3413
Fit the TCAN3414 only: pin 5 is tied to ground here, which would short the I/O supply of a TCAN3413.

Pmod pin numbers: Digilent Pmod Interface Specification 1.3.1, figure 2. The footprint's pad for each Pmod pin
is worked out in PMOD_PAD below (same reasoning as ../README.md, "Pmod pinout", which was proven on hardware).
"""
import os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, '..', 'kgen'))
from design import Design, NC
import sch

GND, V33 = 'GND', '+3V3'

# Pad of PinHeader_2x04_P2.54mm_Horizontal for each Pmod pin. The odd pads are the row away from the pin tips,
# which carries the upper pins (Pmod 1 to 6); the even pads are the lower pins (Pmod 7 to 12). Pad 1 and 2 are
# the 3.3 V column (Pmod 6 and 12).
PMOD_PAD = {6: 1, 12: 2, 5: 3, 11: 4, 4: 5, 10: 6, 3: 7, 9: 8}
# What each Pmod pin carries. The four signals were given to the pins that make the board route on one layer.
PMOD_NET = {6: V33, 12: V33, 5: GND, 11: GND, 4: 'TXD', 10: 'RXD', 3: 'STB', 9: 'LED'}
# Basys 3 package pins of JC: Digilent's Basys-3-Master.xdc (github.com/Digilent/digilent-xdc), "Pmod Header JC".
BASYS3_JC = {3: 'N17', 4: 'P18', 9: 'P17', 10: 'R18'}
DIRECTION = {'TXD': 'out', 'RXD': 'in', 'STB': 'out', 'LED': 'out'}     # as seen from the FPGA
# Jumper caps, fitted by the assembler (JLCPCB: "manual insertion") so the boards arrive with both jumpers closed.
# They have no pads; ../kgen/fab.py adds them to the BOM, the placement file and the order notes.
ACCESSORIES = [{'ref': 'SH1', 'on': 'JP1', 'value': 'shunt', 'mpn': ('BOOMELE', '2.54Short Circuit Cap Opening')},
               {'ref': 'SH2', 'on': 'JP2', 'value': 'shunt', 'mpn': ('BOOMELE', '2.54Short Circuit Cap Opening')}]


def build():
    d = Design('can_pmod', 'can_pmod: CAN FD transceiver on a 2 x 4 Pmod plug (Basys 3 JC)')
    d.mpn.update({
        ('C', '0603', '100n'): ('YAGEO', 'CC0603KRX7R9BB104'), ('C', '0603', '4u7'): ('Samsung Electro-Mechanics', 'CL10A475KO8NNNC'),
        ('R', '0603', '2k2'): ('UNI-ROYAL', '0603WAF2201T5E'), ('R', '0603', '1k'): ('UNI-ROYAL', '0603WAF1001T5E'),
        ('R', '0805', '120'): ('UNI-ROYAL', '0805W8F1200T5E'),
    })
    sch.box_symbol('hil:TCAN3414',
                   left=[(1, 'TXD', 'input'), (4, 'RXD', 'output'), None, (8, 'STB', 'input'), (5, 'SHDN', 'input')],
                   right=[(7, 'CANH', 'bidirectional'), (6, 'CANL', 'bidirectional')],
                   top=[(3, 'VCC', 'power_in')], bottom=[(2, 'GND', 'power_in')],
                   footprint='Package_SO:SOIC-8_3.9x4.9mm_P1.27mm', datasheet='https://www.ti.com/lit/ds/symlink/tcan3414.pdf',
                   description='3.3 V CAN FD transceiver, standby and shutdown, +-58 V bus fault protection')

    d.use_sheet('can', 'CAN FD transceiver Pmod')
    u = d.add('U1', 'hil:TCAN3414', 'Package_SO:SOIC-8_3.9x4.9mm_P1.27mm', 'TCAN3414', mpn=('Texas Instruments', 'TCAN3414DR'))
    u['VCC'] = V33; u['GND'] = GND
    u['TXD'] = 'TXD_T'; u['RXD'] = 'RXD'; u['STB'] = 'STB'
    u['SHDN'] = GND                                      # never shut down
    u['CANH'] = 'CANH'; u['CANL'] = 'CANL'
    d.C('100n', V33, GND, size='0603')                   # C1 at the supply pin
    d.C('4u7', V33, GND, size='0603')                    # C2 beside it: the driver draws up to about 60 mA
    d.R('2k2', 'STB', GND, size='0603')                  # R1: normal mode unless the FPGA drives STB high.
    #   2k2 holds 0.73 V against the 330 uA of an FPGA pin's pull-up (the limit for "low" is 0.3 VCC = 0.99 V)
    #   and the 20 uA of U1's own; an FPGA pin driving high still reaches 3.0 V even through 200 R in series.
    d.R('120', 'TERM', 'CANL', size='0805')              # R2: termination, in circuit only with the JP1 shunt
    jp = d.add('JP1', 'Jumper:Jumper_2_Open', 'Connector_PinHeader_2.54mm:PinHeader_1x02_P2.54mm_Vertical', 'TERM',
               mpn=('hanxia', 'HX PZ2.54-1x2P ZZ'), head=False)
    jp['A'] = 'CANH'; jp['B'] = 'TERM'
    jp = d.add('JP2', 'Jumper:Jumper_2_Open', 'Connector_PinHeader_2.54mm:PinHeader_1x02_P2.54mm_Vertical', 'TX',
               mpn=('hanxia', 'HX PZ2.54-1x2P ZZ'), head=False)
    jp['A'] = 'TXD'; jp['B'] = 'TXD_T'                   # no shunt: the board cannot drive the bus (U1 pulls TXD up)

    j = d.add('J1', 'Connector_Generic:Conn_02x04_Odd_Even', 'Connector_PinHeader_2.54mm:PinHeader_2x04_P2.54mm_Horizontal',
              'Pmod 3-6, 9-12', mpn=('CJT', 'A2541WR-2x4P'))
    for pin, pad in sorted(PMOD_PAD.items()):
        j[pad] = PMOD_NET[pin]
    d.R('1k', 'LED', 'LED_A', size='0603')               # R3
    d.LED('green', GND, 'LED_A', size='0603', mpn=('Foshan NationStar', 'NCD0603G1'))   # D1: the FPGA's to drive

    j = d.add('J2', 'Connector:Screw_Terminal_01x02', 'TerminalBlock_Phoenix:TerminalBlock_Phoenix_PT-1,5-2-3.5-H_1x02_P3.50mm_Horizontal',
              'CAN', mpn=('Cixi Kefa Elec', 'KF350-3.5-2P'))
    #   the footprint is KiCad's Phoenix PT 1,5/2-3,5-H (1984617); the KF350 has the same 3.5 mm pin pitch and a
    #   7 x 7 mm body that stays inside that footprint's courtyard. JLCPCB has no footprint for the Phoenix part.
    j[1] = 'CANL'; j[2] = 'CANH'
    j = d.add('J3', 'Connector_Generic:Conn_01x03', 'Connector_PinHeader_2.54mm:PinHeader_1x03_P2.54mm_Vertical', 'CAN',
              mpn=('BOOMELE', '2.54-1*3PPin'), head=False)
    j[1] = 'CANH'; j[2] = 'CANL'; j[3] = GND

    d.power_nets |= {GND, V33}
    d.check()
    return d


if __name__ == '__main__':
    d = build()
    for net, pins in sorted(d.nets().items()):
        print(f'{net:6s}', ' '.join(f'{r}.{n}' for r, n in pins))
