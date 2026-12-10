"""JLCPCB's own land pattern for a part, by its JLC code (from the EasyEDA part library, the one JLCPCB's placement preview draws).
Source: JLCEDA/EasyEDA Official Library, https://easyeda.com (https://lceda.cn/).
The replies are kept in hw/jlc_fp/<code>.json; nothing but the part code is sent.
  python3 kgen/jlc_fp.py C71629 ...     fetch and print the pads
"""
import sys, os, json, subprocess, time
HW = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
CACHE = os.path.join(HW, 'jlc_fp')
U = 0.254      # one library unit is 10 mil

def fetch(code):
    assert code[0] == 'C' and code[1:].isdigit(), code
    f = os.path.join(CACHE, code + '.json')
    if not os.path.exists(f):
        os.makedirs(CACHE, exist_ok=True)
        r = subprocess.run(['curl', '-s', '-m', '40', '--compressed', f'https://easyeda.com/api/products/{code}/components?version=6.4.19.5'], capture_output=True)
        try: ok = json.loads(r.stdout).get('success')
        except Exception: ok = False
        if not ok: raise SystemExit(f'{code}: no footprint from the part library ({r.stdout[:80]!r})')
        open(f, 'wb').write(r.stdout); time.sleep(0.4)
    return json.load(open(f))['result']

def pads(code):
    """-> (package name, {pad name: [(x, y), ...]} in mm from the footprint's origin, y down, as seen on the part's side)"""
    pd = fetch(code)['packageDetail']; ds = pd['dataStr']; ox, oy = float(ds['head']['x']), float(ds['head']['y']); out = {}
    for s in ds['shape']:
        f = s.split('~')
        if f[0] != 'PAD': continue
        out.setdefault(f[8], []).append(((float(f[2]) - ox) * U, (float(f[3]) - oy) * U))
    return pd['title'], out

def pin_names(code):
    """-> {pad number: pin name} from JLCPCB's symbol of the part (empty if the symbol has another form)"""
    out = {}
    for s in fetch(code)['dataStr']['shape']:
        if not s.startswith('P~'): continue
        seg = s.split('^^')
        try: out[seg[4].split('~')[4]] = seg[3].split('~')[4]
        except IndexError: pass
    return out

if __name__ == '__main__':
    for c in sys.argv[1:]:
        t, p = pads(c); print(c, t, {k: [(round(x, 3), round(y, 3)) for x, y in v] for k, v in list(p.items())[:8]}, len(p))
