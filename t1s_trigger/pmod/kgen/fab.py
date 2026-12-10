"""JLCPCB upload files for one board: python3 kgen/fab.py <board folder>   (e.g. hil_base)
Writes <board>/fab/: <name>_gerbers.zip (Gerbers + Excellon drill), <name>_bom.csv, <name>_cpl.csv, <name>_placement_check.csv.
JLC part codes come from hw/jlc_parts.json (MPN -> code, filled from kgen/jlc.py look-ups).
A netlist may also define ACCESSORIES: loose parts the assembler fits by hand onto a part of the board, with no pads
of their own (a jumper cap on a header): [{'ref': 'SH1', 'on': 'JP1', 'value': 'shunt', 'mpn': (maker, MPN)}, ...]. They get
a BOM line, a placement line at the centre of the part they sit on, and a line in <name>_order_notes.txt.

Placement angles and centres are JLCPCB's, not KiCad's.  JLCPCB turns ITS OWN footprint of the part (the one in the
JLCEDA/EasyEDA Official Library, https://easyeda.com, which the order page's preview draws) by the angle in the file,
counter-clockwise as seen on the side the part sits on, and puts that footprint's origin at Mid X / Mid Y.  KiCad's
footprint of the same part often has pin 1 somewhere else at angle 0 (a TSSOP: KiCad top left, JLCPCB bottom left).
So for every part the angle and centre are FITTED: the turn and shift that put the pads of JLCPCB's footprint (kgen/jlc_fp.py)
on the pads of the footprint on the board, matched by pad name.  The fit also proves that the two land patterns agree."""
import sys, os, csv, json, subprocess, zipfile, shutil, collections, importlib.util
HW = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
sys.path.insert(0, os.path.join(HW, 'kgen')); sys.path.insert(0, HW)
import pcbnew, math, jlc_fp

def run(*a):
    r = subprocess.run(list(a), capture_output=True, text=True)
    if r.returncode: raise SystemExit(' '.join(a[:4]) + '\n' + r.stdout + r.stderr)

def rot(p, deg):
    """turn counter-clockwise as seen on screen, y pointing down"""
    c, s_ = round(math.cos(math.radians(deg))), round(math.sin(math.radians(deg)))
    return (p[0] * c + p[1] * s_, -p[0] * s_ + p[1] * c)

def jlc_fit(fp, code, part=None):
    """-> dict: angle and centre for JLCPCB's footprint of part `code` so that its pads land on the pads of board footprint fp"""
    mm = pcbnew.ToMM; bot = fp.IsFlipped(); c = fp.GetPosition(); B = {}
    for p in fp.Pads():
        if not p.GetNumber(): continue
        q = p.GetPosition(); B.setdefault(p.GetNumber(), []).append((mm(c.x - q.x) if bot else mm(q.x - c.x), mm(q.y - c.y)))   # as seen on the part's side
    title, E = jlc_fp.pads(code); swapped = False
    if part is not None and sorted(B) == ['1', '2'] and sorted(E) == ['1', '2']:
        # a diode or LED: what counts is cathode on cathode. JLCPCB's library calls the anode pad 1 on some LEDs.
        ours = {n: part.name_of(n).upper() for n in B}; theirs = {n: v.upper() for n, v in jlc_fp.pin_names(code).items()}
        if set(ours.values()) == {'K', 'A'}:
            if set(theirs.values()) != {'K', 'A'}: raise SystemExit(f'{fp.GetReference()} {code}: cannot tell cathode from anode in the JLCPCB symbol {theirs}')
            if ours != theirs: E = {'1': E['2'], '2': E['1']}; swapped = True
    names = sorted(n for n in B if n in E and len(B[n]) == 1 and len(E[n]) == 1)
    nB, nE = sum(map(len, B.values())), sum(map(len, E.values()))
    mid = lambda v: (min(v) + max(v)) / 2
    def by_name(a):
        d = [(B[n][0][0] - rot(E[n][0], a)[0], B[n][0][1] - rot(E[n][0], a)[1]) for n in names]
        t = (mid([x for x, _ in d]), mid([y for _, y in d]))            # the shift that makes the worst pad as good as it can be
        return max(math.hypot(x - t[0], y - t[1]) for x, y in d), a, t
    def by_shape(a):   # every pad to the nearest pad of the other footprint, the pad fields centred on each other
        eb = [rot(e, a) for v in E.values() for e in v]; bb = [q for v in B.values() for q in v]
        t = (mid([q[0] for q in bb]) - mid([e[0] for e in eb]), mid([q[1] for q in bb]) - mid([e[1] for e in eb]))
        near = lambda P, Q, sg: max(min(math.hypot(p[0] - q[0] - sg * t[0], p[1] - q[1] - sg * t[1]) for q in Q) for p in P)
        one = math.hypot(B['1'][0][0] - rot(E['1'][0], a)[0] - t[0], B['1'][0][1] - rot(E['1'][0], a)[1] - t[1]) if '1' in names else 0.0
        return max(near(bb, eb, 1), near(eb, bb, -1)), one, a, t
    res = sorted(by_name(a) for a in (0, 90, 180, 270)) if len(names) >= 2 else []; how = 'names'
    if not res or res[0][0] > 1.0:
        # the two footprints number their pads differently (or name them differently): fit the shapes. A part that looks the
        # same turned by 180 degrees fits two ways; take the way that puts pad 1 nearest to pad 1.
        sh = sorted(by_shape(a) for a in (0, 90, 180, 270)); best = [x for x in sh if x[0] - sh[0][0] < 0.05]
        pick = min(best, key=lambda x: x[1]); rest = [x for x in sh if x[0] - sh[0][0] >= 0.05]
        res = [(pick[0], pick[2], pick[3]), ((rest[0][0] if rest else 99.0), None, None)]
        how = ('pad numbers differ, fitted by shape' if len(names) >= 2 else 'pad names differ, fitted by shape') + (', same either way round' if len(best) > 1 else '')
    err, a, t = res[0]
    if swapped: how = 'names, cathode on cathode (JLCPCB numbers this part anode first)'
    r = fp.GetOrientationDegrees() % 360; base = (180 - r) % 360 if bot else r
    return {'angle': a, 'x': mm(c.x) + (-t[0] if bot else t[0]), 'y': mm(c.y) + t[1], 'err': err, 'next_err': res[1][0], 'how': how, 'matched': len(names),
            'pads': (nB, nE), 'jlc_fp': title, 'turn': (a - base) % 360, 'shift': rot(t, -a)}

def main(board):
    bdir = os.path.join(HW, board); pcb = os.path.join(bdir, board + '.kicad_pcb')
    out = os.path.join(bdir, 'fab'); g = os.path.join(out, 'gerbers')
    shutil.rmtree(out, ignore_errors=True); os.makedirs(g)
    b = pcbnew.LoadBoard(pcb)
    cu = [b.GetLayerName(l) for l in b.GetEnabledLayers().CuStack()]
    layers = cu + ['F.Paste', 'B.Paste', 'F.Silkscreen', 'B.Silkscreen', 'F.Mask', 'B.Mask', 'Edge.Cuts']
    run('kicad-cli', 'pcb', 'export', 'gerbers', '--layers', ','.join(layers), '--subtract-soldermask', '--no-netlist', '-o', g + '/', pcb)
    run('kicad-cli', 'pcb', 'export', 'drill', '--format', 'excellon', '--excellon-units', 'mm', '--excellon-zeros-format', 'decimal',
        '--excellon-oval-format', 'alternate', '--excellon-separate-th', '-o', g + '/', pcb)
    for f in os.listdir(g):
        if f.endswith('.gbrjob'): os.remove(os.path.join(g, f))
    z = os.path.join(out, board + '_gerbers.zip')
    with zipfile.ZipFile(z, 'w', zipfile.ZIP_DEFLATED) as zf:
        for f in sorted(os.listdir(g)): zf.write(os.path.join(g, f), f)
    # the parts, from the netlist (the board is generated from it)
    sys.path.insert(0, bdir)
    spec = importlib.util.spec_from_file_location('netlist_' + board, os.path.join(bdir, 'netlist.py')); m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
    d = m.build(); sys.path.pop(0)
    codes = json.load(open(os.path.join(HW, 'jlc_parts.json')))
    fitted, skipped, lines = {}, [], collections.defaultdict(list)
    acc = list(getattr(m, 'ACCESSORIES', []))
    for a_ in acc:
        if a_['mpn'][1] not in codes: raise SystemExit(f"{a_['ref']}: no JLC code for {a_['mpn'][1]} in jlc_parts.json")
        if a_['on'] not in d.byref: raise SystemExit(f"{a_['ref']}: sits on {a_['on']}, which is not in the netlist")
    for p in d.parts:
        if p.dnp: skipped.append((p.ref, 'not fitted')); continue
        if not p.mpn: skipped.append((p.ref, 'no part (' + p.value + ')')); continue
        code = codes.get(p.mpn[1])
        if not code: raise SystemExit(f'{p.ref}: no JLC code for {p.mpn[1]} in jlc_parts.json')
        fitted[p.ref] = (code, p); lines[code].append(p)
    key = lambda r: (r.rstrip('0123456789'), int(r[len(r.rstrip('0123456789')):] or 0))
    with open(os.path.join(out, board + '_bom.csv'), 'w', newline='') as f:
        w = csv.writer(f); w.writerow(['Comment', 'Designator', 'Footprint', 'LCSC Part #', 'Manufacturer', 'MPN', 'Quantity'])
        for code, ps in sorted(lines.items(), key=lambda kv: key(min((p.ref for p in kv[1]), key=key))):
            w.writerow([ps[0].value if len({p.value for p in ps}) == 1 else ps[0].mpn[1], ','.join(sorted((p.ref for p in ps), key=key)), ps[0].footprint.split(':')[-1], code, ps[0].mpn[0], ps[0].mpn[1], len(ps)])
        by_mpn = collections.defaultdict(list)
        for a_ in acc: by_mpn[a_['mpn']].append(a_)
        for mpn, L in by_mpn.items():
            w.writerow([L[0]['value'], ','.join(x['ref'] for x in L), 'fitted on ' + ' '.join(x['on'] for x in L), codes[mpn[1]], mpn[0], mpn[1], len(L)])
    # placement, from the board: JLCPCB's angle and centre, fitted per part (see the top of this file)
    mm = pcbnew.ToMM; rows = []; onboard = set(); chk = collections.defaultdict(list)
    for fp in b.GetFootprints():
        r = fp.GetReference(); onboard.add(r)
        if r not in fitted: continue
        code = fitted[r][0]; name = str(fp.GetFPID().GetLibItemName()); f = jlc_fit(fp, code, fitted[r][1]); chk[(code, name)].append((r, fp, f))
        rows.append([r, fitted[r][1].value, name, f'{f["x"]:.4f}mm', f'{-f["y"]:.4f}mm', f'{f["angle"]:g}', 'Bottom' if fp.IsFlipped() else 'Top'])
    for a_ in acc:                                     # an accessory goes where the part it sits on goes
        host = [r for r in rows if r[0] == a_['on']]
        if not host: raise SystemExit(f"{a_['ref']}: {a_['on']} is not placed")
        rows.append([a_['ref'], a_['value'], 'on ' + a_['on']] + host[0][3:])
    missing = sorted(set(fitted) - onboard)
    if missing: raise SystemExit('fitted parts not on the board: ' + ' '.join(missing))
    with open(os.path.join(out, board + '_cpl.csv'), 'w', newline='') as f:
        w = csv.writer(f); w.writerow(['Designator', 'Val', 'Package', 'Mid X', 'Mid Y', 'Rotation', 'Layer'])
        for row in sorted(rows, key=lambda r: key(r[0])): w.writerow(row)
    # the check sheet: one line per part type; a part type must need the same turn everywhere, on both sides
    problems = []
    with open(os.path.join(out, board + '_placement_check.csv'), 'w', newline='') as f:
        w = csv.writer(f); w.writerow(['LCSC Part #', 'MPN', 'KiCad footprint', 'JLCPCB footprint', 'Parts', 'Top', 'Bottom', 'JLCPCB angle minus KiCad angle',
                                       'Centre shift X mm', 'Centre shift Y mm', 'Pads KiCad', 'Pads JLCPCB', 'Pads matched by name', 'Worst pad distance mm', 'Next best angle would be off by mm', 'Remark'])
        for (code, name), L in sorted(chk.items(), key=lambda kv: key(kv[1][0][0])):
            f0 = L[0][2]; rem = []
            if len({x[2]['turn'] for x in L}) > 1: rem.append('NOT THE SAME TURN ON ALL PARTS')
            err = max(x[2]['err'] for x in L)
            if f0['how'] != 'names': rem.append(f0['how'].replace('names, ', ''))
            if err > 0.3: rem.append('land patterns differ')
            if f0['next_err'] - err < 0.2: rem.append('angle not certain')
            if f0['pads'][0] != f0['pads'][1]: rem.append('pad count differs')
            if math.hypot(*f0['shift']) > 0.05: rem.append('centre moved')
            if any(k in ' '.join(rem) for k in ('NOT', 'shape', 'land', 'certain')): problems.append((L[0][0], code, name, rem))
            w.writerow([code, fitted[L[0][0]][1].mpn[1], name, f0['jlc_fp'], ' '.join(sorted((x[0] for x in L), key=key)), sum(not x[1].IsFlipped() for x in L), sum(x[1].IsFlipped() for x in L),
                        f0['turn'], f'{f0["shift"][0]:.3f}', f'{f0["shift"][1]:.3f}', f0['pads'][0], f0['pads'][1], f0['matched'], f'{err:.3f}', f'{f0["next_err"]:.3f}', '; '.join(rem)])
    for p_ in problems: print('  CHECK', *p_)
    bb = b.GetBoardEdgesBoundingBox()
    tw = sorted({round(mm(t.GetWidth()), 3) for t in b.GetTracks() if t.GetClass() == 'PCB_TRACK'})
    vias = collections.Counter((round(mm(t.GetWidth(pcbnew.F_Cu)), 2), round(mm(t.GetDrill()), 2)) for t in b.GetTracks() if t.GetClass() == 'PCB_VIA')
    info = {'board': board, 'size_mm': [round(mm(bb.GetWidth()), 2), round(mm(bb.GetHeight()), 2)], 'copper_layers': len(cu), 'gerber_files': sorted(os.listdir(g)),
            'bom_lines': len(lines) + len({a_['mpn'] for a_ in acc}), 'parts_fitted': len(fitted), 'top': sum(r[6] == 'Top' for r in rows), 'bottom': sum(r[6] == 'Bottom' for r in rows),
            'skipped': skipped, 'track_widths_mm': tw, 'vias_pad_drill_count': [[k[0], k[1], n] for k, n in sorted(vias.items())],
            'min_clearance_mm': round(mm(b.GetDesignSettings().m_MinClearance), 3)}
    if acc:
        info['accessories'] = [f"{a_['ref']} on {a_['on']}" for a_ in acc]
        with open(os.path.join(out, board + '_order_notes.txt'), 'w') as f:
            f.write('Fit by hand (manual insertion), after soldering:\n')
            for a_ in acc:
                f.write(f"  {a_['ref']} ({a_['mpn'][1]}, {codes[a_['mpn'][1]]}): push onto the pins of {a_['on']} ({d.byref[a_['on']].value}), across all of its pins.\n")
    json.dump(info, open(os.path.join(out, 'info.json'), 'w'), indent=1)
    print(json.dumps({k: v for k, v in info.items() if k != 'gerber_files'}))
    print('  ', ' '.join(info['gerber_files']))

if __name__ == '__main__':
    main(sys.argv[1])
