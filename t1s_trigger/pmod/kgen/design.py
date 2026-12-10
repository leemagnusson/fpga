"""Circuit model shared by the schematic and board generators.

A design is a list of parts. Each part names a KiCad symbol and footprint and maps
every pin to a net (or marks it no-connect). Pin numbers, names and types are read
from the KiCad symbol libraries, so a pinout is typed only for the few parts that
have no library symbol (see symlib.box_symbol).

    d = Design('board')
    u = d.add('U1', 'Regulator_Switching:TLV62569DBV', 'Package_TO_SOT_SMD:SOT-23-5', 'TLV62569', sheet='power')
    u['VIN'] = '+5V'; u['GND'] = 'GND'; ...
    d.C('100n', '+5V', 'GND')          # belongs to the last IC added (same schematic block, placed near it)
    d.check()
"""
import copy, os, re
from sexp import parse, find, find1

KICAD_SYM = '/usr/share/kicad/symbols/'
_libcache = {}
CUSTOM = {}          # lib_id -> symbol s-expression for parts without a library symbol


def _lib(lib):
    if lib not in _libcache:
        root = parse(open(os.path.join(KICAD_SYM, lib + '.kicad_sym')).read())
        _libcache[lib] = {s[1]: s for s in find(root, 'symbol')}
    return _libcache[lib]


def load_symbol(lib_id):
    """Return a flattened copy of the symbol (derived symbols get their parent's graphics and pins)."""
    if lib_id in CUSTOM:
        return copy.deepcopy(CUSTOM[lib_id])
    lib, name = lib_id.split(':')
    s = _lib(lib)[name]
    ext = find1(s, 'extends')
    if ext is None:
        return copy.deepcopy(s)
    base = copy.deepcopy(_lib(lib)[ext[1]])
    props = {p[1]: p for p in find(s, 'property')}
    out = [base[0], name]
    for c in base[2:]:
        if isinstance(c, list) and c[0] == 'property':
            out.append(copy.deepcopy(props.get(c[1], c)))
        elif isinstance(c, list) and c[0] == 'symbol':
            c = copy.deepcopy(c); c[1] = c[1].replace(ext[1], name, 1); out.append(c)
        else:
            out.append(c)
    return out


class Pin:
    __slots__ = ('number', 'name', 'etype', 'unit', 'x', 'y', 'angle', 'length', 'hidden')

    def __repr__(self):
        return f'Pin({self.number} {self.name} u{self.unit})'


def symbol_pins(sym):
    pins = []
    for u in find(sym, 'symbol'):
        m = re.match(r'.*_(\d+)_(\d+)$', u[1])
        unit, style = int(m.group(1)), int(m.group(2))
        if style > 1:
            continue                      # De Morgan alternate
        for p in find(u, 'pin'):
            pin = Pin()
            pin.etype = str(p[1])
            at = find1(p, 'at')
            pin.x, pin.y, pin.angle = float(at[1]), float(at[2]), int(float(at[3])) if len(at) > 3 else 0
            pin.length = float(find1(p, 'length')[1])
            pin.name = find1(p, 'name')[1]
            pin.number = find1(p, 'number')[1]
            pin.unit = unit               # 0 = common to all units
            h = find1(p, 'hide')
            pin.hidden = h is not None and (len(h) < 2 or h[1] == 'yes')
            pins.append(pin)
    return pins


NC = object()


class Part:
    def __init__(self, ref, lib_id, footprint, value, sheet, mpn=None, desc='', dnp=False, owner=None, retype=None):
        self.ref, self.lib_id, self.footprint, self.value, self.sheet = ref, lib_id, footprint, value, sheet
        self.mpn, self.desc, self.dnp, self.owner = mpn, desc, dnp, owner or ref
        self.sym = load_symbol(lib_id)
        if retype:
            # electrical type overrides for this part ({pin name: type}), e.g. two regulator outputs that are
            # deliberately tied together, or strap pins the library calls bidirectional. The part gets its own
            # copy of the symbol in the project library.
            old = self.sym[1]
            new = f'{old}_{ref}'
            self.sym[1] = new
            for u in find(self.sym, 'symbol'):
                u[1] = u[1].replace(old, new, 1)
                for p in find(u, 'pin'):
                    if find1(p, 'name')[1] in retype:
                        p[1] = type(p[1])(retype[find1(p, 'name')[1]])
            self.lib_id = lib_id = f'hil:{new}'
            CUSTOM[lib_id] = copy.deepcopy(self.sym)
        self.pins = symbol_pins(self.sym)
        self.bynum = {p.number: p for p in self.pins}
        assert len(self.bynum) == len(self.pins), f'{ref}: duplicate pin numbers in {lib_id}'
        self.net = {}                     # pin number -> net name or NC
        self.unit_sheet = {}              # unit -> sheet (multi-unit parts drawn across sheets)
        self.fields = {}

    @property
    def units(self):
        u = sorted({p.unit for p in self.pins if p.unit})
        return u or [1]

    def _numbers(self, key):
        key = str(key)
        if key in self.bynum:
            return [key]
        nums = [p.number for p in self.pins if p.name == key]
        if not nums:
            raise KeyError(f'{self.ref} ({self.lib_id}) has no pin {key!r}')
        return nums

    def __setitem__(self, key, net):
        for n in self._numbers(key):
            if n in self.net and self.net[n] != net:
                raise ValueError(f'{self.ref}.{n} already on {self.net[n]}, not {net}')
            self.net[n] = net

    def __getitem__(self, key):
        nets = {self.net.get(n) for n in self._numbers(key)}
        assert len(nets) == 1, (self.ref, key, nets)
        return nets.pop()

    def nc(self, *keys):
        for k in keys:
            self[k] = NC

    def match(self, pattern, net):
        """Connect every pin whose name matches the regular expression."""
        hit = [p.number for p in self.pins if re.fullmatch(pattern, p.name)]
        if not hit:
            raise KeyError(f'{self.ref}: no pin name matches {pattern!r}')
        for n in hit:
            self[n] = net
        return hit

    def name_of(self, number):
        return self.bynum[str(number)].name

    def sheet_of(self, unit):
        return self.unit_sheet.get(unit, self.sheet)


PASSIVE = {
    'R': ('Device:R', 'Resistor_SMD:R_{}'), 'C': ('Device:C', 'Capacitor_SMD:C_{}'),
    'L': ('Device:L', 'Inductor_SMD:L_{}'), 'FB': ('Device:FerriteBead', 'Inductor_SMD:L_{}'),
    'D': ('Device:LED', 'LED_SMD:LED_{}'),
}
SIZE = {'0201': '0201_0603Metric', '0402': '0402_1005Metric', '0603': '0603_1608Metric', '0805': '0805_2012Metric', '1206': '1206_3216Metric',
        '1210': '1210_3225Metric'}


class Design:
    def __init__(self, name, title=''):
        self.name, self.title = name, title
        self.parts = []
        self.byref = {}
        self.sheets = []                  # ordered sheet names
        self.sheet_titles = {}
        self.owner = None
        self.sheet = None
        self._n = {}
        self.power_nets = set()           # nets that get a PWR_FLAG (supplied from off-sheet / connector)
        self.mpn = {}                     # (kind, size, value) -> (manufacturer, mpn)
        self.notes = {}                   # sheet -> list of text notes

    def use_sheet(self, name, title=None):
        self.sheet = name
        if name not in self.sheets:
            self.sheets.append(name)
        if title:
            self.sheet_titles[name] = title

    def add(self, ref, lib_id, footprint, value, sheet=None, mpn=None, desc='', dnp=False, owner=None, head=True, retype=None):
        if ref in self.byref:
            raise ValueError(f'duplicate reference {ref}')
        sheet = sheet or self.sheet
        if sheet not in self.sheets:
            self.sheets.append(sheet)
        p = Part(ref, lib_id, footprint, value, sheet, mpn, desc, dnp, owner or (ref if head else self.owner), retype)
        if head and owner is None:
            self.owner = ref
        self.parts.append(p); self.byref[ref] = p
        m = re.match(r'([A-Z#]+)(\d+)$', ref)
        if m:
            self._n[m.group(1)] = max(self._n.get(m.group(1), 0), int(m.group(2)))
        return p

    def ref(self, prefix):
        self._n[prefix] = self._n.get(prefix, 0) + 1
        return f'{prefix}{self._n[prefix]}'

    def two(self, kind, value, a, b, size='0402', sheet=None, mpn=None, desc='', dnp=False, owner=None, lib_id=None, footprint=None):
        sym, fp = PASSIVE[kind]
        part = self.add(self.ref(kind), lib_id or sym, footprint or fp.format(SIZE[size]), value, sheet or self.sheet,
                        mpn or self.mpn.get((kind, size, value)), desc, dnp, owner or self.owner, head=False)
        part.size = size
        part['1'] = a; part['2'] = b
        return part

    def R(self, value, a, b, **kw): return self.two('R', value, a, b, **kw)
    def C(self, value, a, b, **kw): return self.two('C', value, a, b, **kw)
    def L(self, value, a, b, **kw): return self.two('L', value, a, b, **kw)
    def FB(self, value, a, b, **kw): return self.two('FB', value, a, b, **kw)
    def LED(self, value, cathode, anode, **kw): return self.two('D', value, cathode, anode, **kw)

    def nets(self):
        out = {}
        for p in self.parts:
            for num, net in p.net.items():
                if net is not NC:
                    out.setdefault(net, []).append((p.ref, num))
        return out

    def undriven_power_nets(self):
        """Nets with power-input pins and no power-output pin: these need a PWR_FLAG for ERC."""
        has_in, has_out = set(), set()
        for p in self.parts:
            for pin in p.pins:
                net = p.net.get(pin.number)
                if net is NC or net is None:
                    continue
                if pin.etype == 'power_in': has_in.add(net)
                if pin.etype == 'power_out': has_out.add(net)
        return sorted(has_in - has_out)

    def check(self):
        """Every pin must be on a net or marked no-connect; a net with one pin is an error."""
        errs = []
        for p in self.parts:
            for pin in p.pins:
                if pin.number not in p.net:
                    errs.append(f'{p.ref}.{pin.number} ({pin.name}) unassigned')
        for net, pins in sorted(self.nets().items()):
            if len(pins) < 2:
                errs.append(f'net {net} has a single pin {pins[0][0]}.{pins[0][1]}')
        if errs:
            raise SystemExit('design errors:\n  ' + '\n  '.join(errs))
        return True
