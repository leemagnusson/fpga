"""Compare KiCad's own netlist export of the schematic with the design model."""
import os, subprocess, sys, xml.etree.ElementTree as ET
from design import NC

def check(d, outdir):
    out = os.path.join(outdir, 'out'); os.makedirs(out, exist_ok=True)
    xmlf = os.path.join(out, 'netlist.xml')
    subprocess.run(['kicad-cli', 'sch', 'export', 'netlist', '--format', 'kicadxml', '-o', xmlf,
                    os.path.join(outdir, d.name + '.kicad_sch')], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    root = ET.parse(xmlf).getroot()
    knets = {}
    for net in root.iter('net'):
        nodes = frozenset((n.get('ref'), n.get('pin')) for n in net.findall('node'))
        knets[net.get('name')] = nodes
    comps = {c.get('ref') for c in root.iter('comp')}
    bad = 0
    refs = {p.ref for p in d.parts}
    if comps != refs:
        print('component mismatch', sorted(comps ^ refs)[:20]); bad += 1
    for name, pins in d.nets().items():
        want = frozenset(pins)
        got = knets.get(name) or knets.get('/' + name)
        if got != want:
            bad += 1
            if bad < 15:
                print('net', name, 'missing' if got is None else f'differs: only-design {sorted(want - got)[:6]} only-kicad {sorted(got - want)[:6]}')
    extra = [n for n in knets if n.lstrip('/') not in d.nets() and not n.startswith('unconnected-')]
    if extra:
        print('extra nets in schematic:', extra[:10]); bad += 1
    print(f'netlist parity {d.name}: {len(d.nets())} nets, {len(refs)} parts,', 'OK' if not bad else f'{bad} PROBLEMS')
    return bad == 0
