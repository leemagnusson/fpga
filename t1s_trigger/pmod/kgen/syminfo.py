"""Print the pins of KiCad library symbols: python3 syminfo.py Lib:Name [...]"""
import sys, os
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import design
from sexp import find
for lib_id in sys.argv[1:]:
    try:
        s = design.load_symbol(lib_id)
    except KeyError as e:
        print(lib_id, 'NOT FOUND'); continue
    pins = design.symbol_pins(s)
    fp = [p[2] for p in find(s, 'property') if p[1] == 'Footprint'][0]
    key = lambda p: (p.unit, int(p.number) if p.number.isdigit() else 0, p.number)
    print(f'{lib_id}  fp={fp}  ' + ' '.join(f'{p.number}={p.name}/{p.etype[:3]}' + (f'/u{p.unit}' if p.unit > 1 else '') for p in sorted(pins, key=key)))
