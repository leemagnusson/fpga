"""Write the can_pmod schematic and project file, then run ERC and compare KiCad's netlist with the model."""
import os, sys
HERE = os.path.dirname(os.path.abspath(__file__))
sys.path.insert(0, os.path.join(HERE, '..', 'kgen')); sys.path.insert(0, HERE)
import netlist, sch, project, rules, parity
d = netlist.build()
root, sheets = sch.write(d, HERE, company='t1s_trigger')
project.write_pro(HERE, d.name, root, sheets, rules.RULES, rules.CLASSES, rules.PATTERNS)
print(len(d.parts), 'parts,', len(d.nets()), 'nets,', len(sheets), 'sheets')
if '--no-erc' not in sys.argv:
    project.erc(HERE, d.name)
    parity.check(d, HERE)
