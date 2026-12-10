"""Schematic writer: a root sheet plus one sheet per design sheet.

Blocks are joined by net names, never by long wires; inside a block the small circuits are drawn:

  * A block is an IC (the owner) with the parts declared after it, in a dashed box titled with the IC's
    reference and value. Blocks flow down the page in columns; the paper size is chosen per sheet.
  * Supply nets (Design.power_nets) end in power symbols, ground pointing down and the others up. Names
    without a symbol in KiCad's power library get a project-local copy of one (hil:<net>).
  * A two-pin part on a net that has nothing else but one IC pin is drawn in line with that pin; chains of
    two-pin parts joined by such nets become one horizontal chain.
  * Parts from a pin's net to a supply (pull-ups, dividers, filter capacitors) hang off the pin's stub,
    which ends in the net's global label. Neighbouring pins on one net share a bar.
  * Parts between two supplies (bypass capacitors, ferrites) stand in a row beside or under their IC.
  * Everything else is a symbol with a stub and a global label on each pin, as are the big connectors.

Every wire group carries one name, because KiCad's netlist must match the model net for net: a power
symbol, the global label at its end, or a small global label on a riser for the short nets inside a chain
(a label that appears once is fine for ERC here). Everything is placed by a search over the rectangles and
wires already drawn (class Cell), so nothing lands on anything else; the price is some long stubs.

Also holds box_symbol(), which builds a plain rectangular symbol for the few parts that have no KiCad
library symbol.
"""
import collections, copy, os, re, uuid
from sexp import Sym, dumps, find, find1
import design
from design import NC

S = Sym
NS = uuid.UUID('6b1d2c3e-7a55-4f0e-9d21-0c0ffee0a11c')
GRID = 1.27
STUB = 2.54
E = 0.05                         # rectangles closer than this do not count as overlapping
FAR = 500.0


def uid(*parts):
    return str(uuid.uuid5(NS, '/'.join(str(p) for p in parts)))


def snap(v):
    return round(round(v / GRID) * GRID, 4)


def q(v):
    return round(v, 4)


def _font(size=1.27, *extra):
    return [S('effects'), [S('font'), [S('size'), size, size]], *extra]


# ------------------------------------------------------------------ custom symbols
def box_symbol(lib_id, left, right, ref='U', footprint='', datasheet='', description='', top=(), bottom=()):
    """Rectangular symbol. left/right/top/bottom: lists of (number, name, type); None leaves a gap."""
    name = lib_id.split(':')[1]
    rows = max(len(left), len(right), 1)
    cols = max(len(top), len(bottom))
    longest = max([len(p[1]) for p in list(left) + list(right) if p] + [4])
    w = snap(max((2 * longest + 4) * 1.0, cols * 2.54 + 5.08, 15.24) / 2) * 2
    h = (rows + 1) * 2.54
    x0, y0 = -w / 2, snap(h / 2)
    pins = []

    def pin(p, x, y, ang):
        num, nm, typ = p
        pins.append([S('pin'), S(typ), S('line'), [S('at'), x, y, ang], [S('length'), 2.54],
                     [S('name'), nm, _font()], [S('number'), str(num), _font()]])
    for i, p in enumerate(left):
        if p: pin(p, snap(x0 - 2.54), snap(y0 - 2.54 * (i + 1)), 0)
    for i, p in enumerate(right):
        if p: pin(p, snap(-x0 + 2.54), snap(y0 - 2.54 * (i + 1)), 180)
    for i, p in enumerate(top):
        if p: pin(p, snap((i - (len(top) - 1) / 2) * 2.54), snap(y0 + 2.54), 270)
    for i, p in enumerate(bottom):
        if p: pin(p, snap((i - (len(bottom) - 1) / 2) * 2.54), snap(y0 - h - 2.54), 90)

    def prop(k, v, y, hide=False):
        e = _font(1.27, [S('hide'), S('yes')]) if hide else _font()
        return [S('property'), k, v, [S('at'), 0, y, 0], e]
    sym = [S('symbol'), name, [S('exclude_from_sim'), S('no')], [S('in_bom'), S('yes')], [S('on_board'), S('yes')],
           prop('Reference', ref, snap(y0 + 5.08)), prop('Value', name, snap(y0 + 2.54)),
           prop('Footprint', footprint, 0, True), prop('Datasheet', datasheet, 0, True),
           prop('Description', description, 0, True),
           [S('symbol'), name + '_0_1',
            [S('rectangle'), [S('start'), x0, y0], [S('end'), -x0, snap(y0 - h)],
             [S('stroke'), [S('width'), 0.254], [S('type'), S('default')]], [S('fill'), [S('type'), S('background')]]]],
           [S('symbol'), name + '_1_1', *pins]]
    design.CUSTOM[lib_id] = sym
    return sym


# ------------------------------------------------------------------ text and symbol geometry
# advance width of the KiCad stroke font per character (ASCII 32..126), in 1/1000 of the text size
_ADV = [762, 476, 762, 1000, 952, 1143, 1238, 476, 667, 667, 762, 1238, 476, 1238, 476, 1048, 952, 952, 952, 952, 952, 952,
        952, 952, 952, 952, 476, 476, 1238, 1238, 1238, 857, 1286, 857, 1000, 1000, 1000, 905, 857, 1000, 1048, 476, 762,
        1000, 810, 1143, 1048, 1048, 1000, 1048, 1000, 952, 762, 1048, 857, 1143, 952, 857, 952, 667, 667, 667, 571, 762,
        381, 905, 905, 857, 905, 857, 571, 905, 905, 476, 476, 810, 524, 1333, 905, 905, 905, 905, 619, 810, 571, 905, 762,
        1048, 810, 762, 810, 667, 952, 667, 714]


def text_w(s, size=1.27):
    return sum(_ADV[ord(c) - 32] if 32 <= ord(c) < 127 else 1000 for c in s) * size / 1000 + 0.15 * size


def trect(cx, cy, s, size=1.27, vert=False):
    """Rectangle of a centred text."""
    w, h = text_w(s, size) / 2 + 0.3, size / 2 + 0.1
    return (cx - h, cy - w, cx + h, cy + w) if vert else (cx - w, cy - h, cx + w, cy + h)


def label_len(net, size=1.27):
    return text_w(net, size) + size


def unit_pins(part, unit):
    return [p for p in part.pins if p.unit in (0, unit)]


def end_dir(pin):
    """Direction the connection leaves the symbol: pin.angle points from the end into the body."""
    return {0: (-1, 0), 180: (1, 0), 90: (0, -1), 270: (0, 1)}[pin.angle]


def rot(dx, dy, r):
    """Sheet offset (y down) of a symbol point after the symbol is turned r degrees (KiCad: counter-clockwise)."""
    for _ in range(r // 90 % 4):
        dx, dy = dy, -dx
    return dx, dy


def pin_off(pin, r=0):
    return rot(pin.x, -pin.y, r)


_gfx = {}


def gfx_box(part, unit=1, r=0):
    """Bounding box (x0, y0, x1, y1) of the unit's graphics and pins, sheet orientation, symbol turned r degrees."""
    key = (part.lib_id, unit, r)
    if key not in _gfx:
        pts = []
        for u in find(part.sym, 'symbol'):
            m = re.match(r'.*_(\d+)_(\d+)$', u[1])
            if int(m.group(1)) not in (0, unit) or int(m.group(2)) > 1:
                continue
            for g in u[2:]:
                if not isinstance(g, list):
                    continue
                if g[0] == 'rectangle':
                    pts += [find1(g, 'start')[1:3], find1(g, 'end')[1:3]]
                elif g[0] in ('polyline', 'bezier'):
                    pts += [xy[1:3] for xy in find(find1(g, 'pts'), 'xy')]
                elif g[0] == 'circle':
                    c, rad = find1(g, 'center'), float(find1(g, 'radius')[1])
                    pts += [(float(c[1]) - rad, float(c[2]) - rad), (float(c[1]) + rad, float(c[2]) + rad)]
                elif g[0] == 'arc':
                    pts += [find1(g, n)[1:3] for n in ('start', 'mid', 'end')]
        for p in unit_pins(part, unit):
            if not p.hidden:
                dx, dy = end_dir(p)
                pts += [(p.x, p.y), (p.x - dx * p.length, p.y - dy * p.length)]
        pts = [rot(float(x), -float(y), r) for x, y in pts] or [(0.0, 0.0)]
        _gfx[key] = (min(x for x, y in pts), min(y for x, y in pts), max(x for x, y in pts), max(y for x, y in pts))
    return _gfx[key]


def two_pin(part):
    """A part that can be drawn in a chain: two pins facing away from each other on one axis."""
    if len(part.pins) != 2 or len(part.units) != 1:
        return False
    a, b = part.pins
    if part.net.get(a.number) in (NC, None) or part.net.get(b.number) in (NC, None):
        return False
    return abs(a.x + b.x) < 0.01 and abs(a.y + b.y) < 0.01 and (abs(a.x) < 0.01) != (abs(a.y) < 0.01)


def plen(part):
    a, b = part.pins
    return q(abs(a.x - b.x) + abs(a.y - b.y))


def far_pin(part, num):
    return [p.number for p in part.pins if p.number != num][0]


def turn_for(part, num, ux, uy):
    """Rotation that puts pin num on the (ux, uy) side of the symbol centre (sheet directions)."""
    for r in (0, 90, 180, 270):
        dx, dy = pin_off(part.bynum[num], r)
        if dx * ux + dy * uy > 0.01:
            return r
    raise ValueError(part.ref)


def slim(part):
    """Fits between two pin rows 2.54 mm apart when it lies along its row."""
    b = gfx_box(part, 1, turn_for(part, part.pins[0].number, -1, 0))
    return max(-b[1], b[3]) <= 1.1


# ------------------------------------------------------------------ the design seen by the drawing code
class Ctx:
    def __init__(self, d):
        self.d = d
        self.nets = d.nets()
        self.total = {n: len(p) for n, p in self.nets.items()}
        self.power = set(d.power_nets)
        self._psym = {}

    def is_power(self, net):
        return net in self.power

    def power_sym(self, net):
        """(lib_id, symbol, points up, value offset x, y, body box) of the power symbol for a net."""
        if net not in self._psym:
            lib = design._lib('power')
            if net in lib:
                lib_id, sym = 'power:' + net, design.load_symbol('power:' + net)
            else:
                base = 'GND' if re.match(r'(?i)(A|D|P)?(GND|VSS)', net) else '+3V3'
                name = re.sub(r'[^A-Za-z0-9_+.\-]', '_', net)
                sym = design.load_symbol('power:' + base)
                sym[1] = name
                for c in sym[2:]:
                    if isinstance(c, list) and c[0] == 'symbol':
                        c[1] = c[1].replace(base, name, 1)
                        for p in find(c, 'pin'):
                            find1(p, 'name')[1] = net
                    elif isinstance(c, list) and c[0] == 'property' and c[1] == 'Value':
                        c[2] = net
                    elif isinstance(c, list) and c[0] == 'property' and c[1] == 'Description':
                        c[2] = f'Power symbol creates a global label with name "{net}"'
                lib_id = 'hil:' + name
                design.CUSTOM[lib_id] = sym
            val = [p for p in find(sym, 'property') if p[1] == 'Value'][0]
            fx, fy = float(val[3][1]), -float(val[3][2])
            pts = []
            for u in find(sym, 'symbol'):
                for g in find(u, 'polyline'):
                    pts += [(float(xy[1]), -float(xy[2])) for xy in find(find1(g, 'pts'), 'xy')]
                for g in find(u, 'rectangle'):
                    pts += [(float(find1(g, k)[1]), -float(find1(g, k)[2])) for k in ('start', 'end')]
                for g in find(u, 'circle'):
                    c, rad = find1(g, 'center'), float(find1(g, 'radius')[1])
                    pts += [(float(c[1]) - rad, -float(c[2]) - rad), (float(c[1]) + rad, -float(c[2]) + rad)]
            pts = pts or [(0.0, 0.0)]
            box = (min(x for x, y in pts), min(y for x, y in pts), max(x for x, y in pts), max(y for x, y in pts))
            self._psym[net] = (lib_id, sym, fy < 0, fx, fy, box)
        return self._psym[net]

    def up(self, net):
        return self.power_sym(net)[2]

    def pwr_rects(self, net, x, y, vert=False):
        """Rectangles of a power symbol at (x, y); vert: value text written upwards."""
        lib_id, sym, up, fx, fy, b = self.power_sym(net)
        body = (x + min(b[0], -0.8), y + b[1], x + max(b[2], 0.8), y + b[3])
        if vert:
            w = text_w(net) / 2
            cy = y + b[1] - 0.6 - w if up else y + b[3] + 0.6 + w
            return [body, trect(x, cy, net, 1.27, True)], (x, cy, 90)
        return [body, trect(x + fx, y + fy, net)], (x + fx, y + fy, 0)


# ------------------------------------------------------------------ a drawing with collision bookkeeping
class Cell:
    """Drawing operations in local coordinates plus what they occupy. Solids (symbols, texts, labels) may not
    overlap anything; wires may only cross other wires at right angles, away from the ends of both."""

    def __init__(self, ctx):
        self.ctx = ctx
        self.ops = []
        self.solids = []
        self.wires = []                   # (x0, y0, x1, y1, group)
        self.virt = {}                    # group -> wire kept free for a row that is not drawn yet
        self.pinpts = collections.Counter()

    # --- tests
    def _lines(self, skip):
        yield from self.wires
        for g, w in self.virt.items():
            if g != skip:
                yield w

    def solid_free(self, r, skip=None):
        x0, y0, x1, y1 = r
        for a in self.solids:
            if x0 < a[2] - E and a[0] < x1 - E and y0 < a[3] - E and a[1] < y1 - E:
                return False
        for w in self._lines(skip):
            if x0 < w[2] + 0.15 and w[0] - 0.15 < x1 and y0 < w[3] + 0.15 and w[1] - 0.15 < y1:
                return False
        return True

    def wire_free(self, a, b, grp=None):
        x0, x1 = min(a[0], b[0]), max(a[0], b[0])
        y0, y1 = min(a[1], b[1]), max(a[1], b[1])
        for s in self.solids:
            if x0 - 0.15 < s[2] and s[0] < x1 + 0.15 and y0 - 0.15 < s[3] and s[1] < y1 + 0.15:
                return False
        horiz = y1 - y0 < 0.01
        for w in self._lines(grp):
            if w[4] == grp and grp is not None:
                continue
            if not (x0 - 0.3 < w[2] and w[0] < x1 + 0.3 and y0 - 0.3 < w[3] and w[1] < y1 + 0.3):
                continue
            if (w[3] - w[1] < 0.01) == horiz:
                return False              # parallel and touching
            if horiz:
                ok = x0 + 0.3 < w[0] < x1 - 0.3 and w[1] + 0.3 < y0 < w[3] - 0.3
            else:
                ok = w[0] + 0.3 < x0 < w[2] - 0.3 and y0 + 0.3 < w[1] < y1 - 0.3
            if not ok:
                return False
        return True

    def snap(self):
        return len(self.ops), len(self.solids), len(self.wires), dict(self.virt), dict(self.pinpts)

    def restore(self, state):
        del self.ops[state[0]:], self.solids[state[1]:], self.wires[state[2]:]
        self.virt = dict(state[3])
        self.pinpts = collections.Counter(state[4])

    # --- drawing
    def solid(self, r):
        self.solids.append(tuple(q(v) for v in r))

    def wire(self, a, b, grp=None):
        a, b = (q(a[0]), q(a[1])), (q(b[0]), q(b[1]))
        if a == b:
            return
        self.ops.append(('wire', a, b))
        self.wires.append((min(a[0], b[0]), min(a[1], b[1]), max(a[0], b[0]), max(a[1], b[1]), grp))

    def path(self, pts, grp=None):
        for a, b in zip(pts, pts[1:]):
            self.wire(a, b, grp)

    def label(self, net, x, y, ang, size=1.27):
        n, h = label_len(net, size), size
        r = {0: (x, y - h, x + n, y + h), 180: (x - n, y - h, x, y + h),
             90: (x - h, y - n, x + h, y), 270: (x - h, y, x + h, y + n)}[ang]
        self.ops.append(('label', net, q(x), q(y), ang, size))
        self.solid(r)

    def label_rect(self, net, x, y, ang, size=1.27):
        n, h = label_len(net, size), size
        return {0: (x, y - h, x + n, y + h), 180: (x - n, y - h, x, y + h),
                90: (x - h, y - n, x + h, y), 270: (x - h, y, x + h, y + n)}[ang]

    def power(self, net, x, y, vert=False):
        rects, tpos = self.ctx.pwr_rects(net, x, y, vert)
        for r in rects:
            self.solid(r)
        self.ops.append(('power', net, q(x), q(y), tpos))
        self.pinpts[(q(x), q(y))] += 1

    def noconn(self, x, y):
        self.ops.append(('nc', q(x), q(y)))
        self.solid((x - 0.7, y - 0.7, x + 0.7, y + 0.7))

    def sym(self, part, unit, x, y, r, fields):
        self.ops.append(('sym', part, unit, q(x), q(y), r, fields))
        for p in unit_pins(part, unit):
            dx, dy = pin_off(p, r)
            self.pinpts[(q(x + dx), q(y + dy))] += 1

    def bbox(self):
        rs = self.solids + [w[:4] for w in self.wires]
        return (min(r[0] for r in rs), min(r[1] for r in rs), max(r[2] for r in rs), max(r[3] for r in rs))

    def junctions(self):
        ends = collections.Counter()
        for op in self.ops:
            if op[0] == 'wire':
                ends[op[1]] += 1; ends[op[2]] += 1
        return sorted(p for p, n in ends.items() if n + self.pinpts.get(p, 0) >= 3 and n >= 2)


def chain_fields(part, cx, cy, r, box, size, beside=0):
    """Reference and value of a two-pin part: above and below it when it lies flat, beside it when it stands.
    Returns ({field: (x, y, stored angle, size, justify)}, [rectangles])."""
    ang = 90 if r in (90, 270) else 0     # KiCad turns field text with the symbol; this keeps it horizontal
    if beside:
        gap = 1.1 if size > 1.1 else 0.9
        out, rects = {}, []
        for k, s, dy in (('Reference', part.ref, -gap), ('Value', part.value, gap)):
            w = text_w(s, size)
            x = cx + box[2] + 0.5 + w / 2 if beside > 0 else cx + box[0] - 0.5 - w / 2
            out[k] = (q(x), q(cy + dy), ang, size, None)
            rects.append(trect(x, cy + dy, s, size))
        return out, rects
    gap = 0.45 if size > 1.1 else 0.31
    y0, y1 = cy + box[1] - gap - size / 2, cy + box[3] + gap + size / 2
    return ({'Reference': (q(cx), q(y0), ang, size, None), 'Value': (q(cx), q(y1), ang, size, None)},
            [trect(cx, y0, part.ref, size), trect(cx, y1, part.value, size)])


# ------------------------------------------------------------------ rows: a pin's stub or a free chain
class Seg:
    """One net along a row with the parts that hang from it to a supply."""
    def __init__(self, net, shunts=()):
        self.net, self.shunts = net, list(shunts)


class Row:
    """A horizontal run from (x0, y) in direction d (+1 right, -1 left): segments joined by parts in line.

    segs[i] is a net, links[i] the (part, near pin) between segs[i] and segs[i + 1]. The last segment ends in
    a power symbol or a global label; the segments before it get a small label on a riser."""

    def __init__(self, cell, rid, x0, y, d, segs, links, tight, first=STUB, named=False):
        self.cell, self.ctx, self.rid = cell, cell.ctx, rid
        self.x0, self.y, self.d, self.segs, self.links, self.tight = x0, y, d, segs, links, tight
        self.i, self.o, self.first, self.named, self.done = 0, 0.0, first, named, False
        self.pts = [0.0]                  # offsets of the nodes on the current segment
        self.floor = self.label_floor = 0.0   # where the first part in line and the end label may start (kept equal
        self.name_end = 0.0                   # for neighbouring rows, so their parts stand in columns)
        self.leads = 0.0                      # cost of the parts standing off the row: how far out, how long their leads

    def snap(self):
        return self.i, self.o, list(self.pts), self.named, self.done, self.leads

    def restore(self, state):
        self.i, self.o, self.pts, self.named, self.done, self.leads = state[0], state[1], list(state[2]), *state[3:]

    def X(self, o):
        return q(self.x0 + self.d * o)

    def vertical(self):
        """Directions (-1 up, +1 down) of what is still to be drawn off the row line."""
        out = set()
        for s in self.segs[self.i:]:
            for part, near in s.shunts:
                net = part.net[far_pin(part, near)]
                out.add(1 if self.ctx.is_power(net) and not self.ctx.up(net) else -1)
        if self.ctx.is_power(self.segs[-1].net):
            out.add(-1 if self.ctx.up(self.segs[-1].net) else 1)
        return out

    def advance(self, stage):
        """Stage 1 draws the parts in line up to the first thing that leaves the row line; later stages finish."""
        while not self.done:
            seg, last = self.segs[self.i], self.i == len(self.segs) - 1
            pw = self.ctx.is_power(seg.net)
            if stage <= 1 and (seg.shunts or last):
                return
            if not last and not pw and not self.named:
                self.riser(seg.net)
                self.named = True
            if stage == 0:
                return
            for part, near in seg.shunts:
                self.hang(part, near)
            if last:
                if pw and not self.named:
                    self.hang(None, None, seg.net)
                    self.flush(max(self.pts))
                elif not self.named:
                    self.end_label(seg.net)
                else:
                    self.flush(max(self.pts))
                self.done = True
            else:
                self.inline(*self.links[self.i])
                self.i += 1
                self.named = False
        self.cell.virt.pop(self.rid, None)

    def lo(self):
        return self.o + (self.first if self.i == 0 else STUB)

    def flush(self, end):
        """Wire the current segment from its start through its nodes to offset end."""
        nodes = sorted(set(q(p) for p in self.pts + [end]))
        self.cell.path([(self.X(o), self.y) for o in nodes], self.rid)

    def riser(self, net):
        size, rise = (1.0, GRID) if self.tight else (1.27, STUB)
        n = label_len(net, size)
        o = self.o + GRID
        while True:
            for sgn in (-1, 1):
                x, ya = self.X(o), q(self.y + sgn * rise)
                r = (min(x, x + self.d * n), ya - size, max(x, x + self.d * n), ya + size)
                if self.cell.wire_free((x, self.y), (x, ya), self.rid) and self.cell.solid_free(r, self.rid):
                    self.cell.wire((x, self.y), (x, ya), self.rid)
                    self.cell.label(net, x, ya, 0 if self.d > 0 else 180, size)
                    self.pts.append(o)
                    self.name_end = o + n
                    return
            o += GRID

    def inline(self, part, near):
        """The part lies on the row line, its near pin at the first free offset."""
        size = 0.9 if self.tight else 1.27
        n = plen(part)
        r = turn_for(part, near, -self.d, 0)
        box = gfx_box(part, 1, r)
        o = max(self.lo(), max(self.pts) + GRID, self.floor if self.i == 0 else 0.0)
        while True:
            xn, xf = self.X(o), self.X(o + n)
            cx = q((xn + xf) / 2)
            fields, rects = chain_fields(part, cx, self.y, r, box, size)
            rects.append((min(xn, xf), self.y + min(box[1], -0.6), max(xn, xf), self.y + max(box[3], 0.6)))
            if all(self.cell.solid_free(t, self.rid) for t in rects):
                break
            o += GRID
        self.flush(o)
        for t in rects:
            self.cell.solid(t)
        self.cell.sym(part, 1, cx, self.y, r, fields)
        self.o = q(o + n)
        self.pts = [self.o]

    def vrects(self, x, y1, up, part, near, net, side):
        """Rectangles and drawing data of a part standing on (x, y1) with the power symbol of net at its far end."""
        rects, sym = [], None
        yf = y1
        if part:
            n = plen(part)
            yf = q(y1 - n if up else y1 + n)
            cy = q((y1 + yf) / 2)
            r = turn_for(part, near, 0, 1 if up else -1)
            box = gfx_box(part, 1, r)
            fields, rects = chain_fields(part, x, cy, r, box, 1.27, side)
            rects.append((x + min(box[0], -0.6), min(y1, yf), x + max(box[2], 0.6), max(y1, yf)))
            sym = (part, 1, x, cy, r, fields)
        if self.ctx.is_power(net):
            rects += self.ctx.pwr_rects(net, x, yf)[0]
        else:
            rects.append(self.cell.label_rect(net, x, yf, 90 if up else 270))
        return rects, sym, yf

    def hang(self, part, near, net=None):
        """A part from the row to a supply (or just the supply symbol): the nearest place where it is free.
        It may stand off the row on a lead that crosses other rows' wires."""
        cell, y = self.cell, self.y
        if part:
            net = part.net[far_pin(part, near)]
            o_min = self.lo()
        else:
            o_min = max(self.pts) + (0.0 if self.tight else STUB) if self.i else max(self.lo(), max(self.pts))
        pw = self.ctx.is_power(net)
        up = self.ctx.up(net) if pw else True
        best = None
        for k in range(160):
            co = k * GRID
            if best and co >= best[0]:
                break
            x = self.X(o_min + co)
            for j in range(80):
                lead = j * STUB
                cost = co + 3.0 * lead
                if best and cost >= best[0]:
                    break
                y1 = q(y - lead if up else y + lead)
                if lead and not cell.wire_free((x, y), (x, y1), self.rid):
                    continue
                for side in (self.d, -self.d):
                    rects, sym, yf = self.vrects(x, y1, up, part, near, net, side)
                    if all(cell.solid_free(t, self.rid) for t in rects):
                        best = (cost, q(o_min + co), y1, side)
                        break
                if best and best[0] == cost:
                    break
        assert best, ('no room', self.rid, net)
        cost, o, y1, side = best
        x = self.X(o)
        rects, sym, yf = self.vrects(x, y1, up, part, near, net, side)
        cell.wire((x, y), (x, y1), self.rid)
        self.leads += abs(y1 - y) * 3 + o
        if sym:
            for t in rects[:3]:
                cell.solid(t)
            cell.sym(*sym)
        if pw:
            cell.power(net, x, yf)
        else:
            cell.label(net, x, yf, 90)
        self.pts.append(o)

    def end_label(self, net):
        o = max(self.lo(), max(self.pts) + STUB if len(self.pts) > 1 else 0, self.label_floor)
        ang = 0 if self.d > 0 else 180
        while not self.cell.solid_free(self.cell.label_rect(net, self.X(o), self.y, ang), self.rid):
            o += GRID
        self.flush(o)
        self.cell.label(net, self.X(o), self.y, ang)


# ------------------------------------------------------------------ an IC (one unit) with its pin drawings
class PinRow:
    """Pins of one unit that share a net and stand next to each other on one side."""
    def __init__(self, side, net):
        self.side, self.net, self.pts, self.npins, self.spec = side, net, [], 0, None


SIDE = {(-1, 0): 'L', (1, 0): 'R', (0, 1): 'T', (0, -1): 'B'}


def pin_rows(part, unit):
    """Connection points of a unit grouped into rows: same side, same net, neighbours."""
    at = {}
    for p in unit_pins(part, unit):
        net = part.net[p.number]
        if p.hidden and net is NC and p.etype == 'no_connect':
            continue
        key = (SIDE[end_dir(p)], q(p.x), q(-p.y))
        if key in at:                                    # stacked pins share one connection point
            assert at[key][0] == net or net is NC or at[key][0] is NC, (part.ref, p.number, net, at[key][0])
            at[key] = (net if at[key][0] is NC else at[key][0], at[key][1] + 1)
        else:
            at[key] = (net, 1)
    rows = []
    for side in 'LRTB':
        along = 2 if side in 'LR' else 1
        prev = None
        for key in sorted((k for k in at if k[0] == side), key=lambda k: (k[along], k[3 - along])):
            net, n = at[key]
            if (prev is not None and net is not NC and rows[-1].net == net and abs(key[along] - prev[along]) <= 5.09
                    and abs(key[3 - along] - prev[3 - along]) < 0.01):
                rows[-1].pts.append(key[1:]); rows[-1].npins += n
            else:
                row = PinRow(side, net); row.pts.append(key[1:]); row.npins = n
                rows.append(row)
            prev = key
    return rows


def head_fields(part, unit, rows, box):
    """Where the reference and value of an IC go: the library's place if no pin points at it, else a free corner."""
    props = {p[1]: p for p in find(part.sym, 'property')}

    def rect(x, y, s, ang, just):
        w, h = text_w(s) + 0.3, 1.27 / 2 + 0.2
        a = -w / 2 if just is None else 0 if just == 'left' else -w
        return (x - h, y - a - w, x + h, y - a) if ang == 90 else (x + a, y - h, x + a + w, y + h)

    def clear(rs):
        for r in rs:
            for row in rows:
                for x, y in row.pts:
                    ray = {'L': (-FAR, y - 1.4, x, y + 1.4), 'R': (x, y - 1.4, FAR, y + 1.4),
                           'T': (x - 1.4, -FAR, x + 1.4, y), 'B': (x - 1.4, y, x + 1.4, FAR)}[row.side]
                    if r[0] < ray[2] and ray[0] < r[2] and r[1] < ray[3] and ray[1] < r[3]:
                        return False
        return True
    cands = []
    if len(part.units) == 1 and 'Reference' in props and 'Value' in props:
        c = {}
        for k, s in (('Reference', part.ref), ('Value', part.value)):
            at = props[k][3]
            just = [str(j) for e in find(props[k], 'effects') for jj in find(e, 'justify') for j in jj[1:] if str(j) in ('left', 'right')]
            ang = int(float(at[3])) if len(at) > 3 else 0
            c[k] = (q(float(at[1])), q(-float(at[2])), ang, 1.27, just[0] if just else None)
        if c['Reference'][:2] != c['Value'][:2]:
            cands.append(c)
    x0, y0, x1, y1 = box
    for x, just in ((x0, 'left'), (x1, 'right')):
        cands.append({'Reference': (q(x), q(y0 - 3.4), 0, 1.27, just), 'Value': (q(x), q(y0 - 1.4), 0, 1.27, just)})
    for x, just in ((x0, 'left'), (x1, 'right')):
        cands.append({'Reference': (q(x), q(y1 + 1.4), 0, 1.27, just), 'Value': (q(x), q(y1 + 3.4), 0, 1.27, just)})
    tops = [x for row in rows if row.side == 'T' for x, y in row.pts]
    if tops:                                             # beside the pins on the top edge
        for x, just in ((max(tops) + 1.8, 'left'), (min(tops) - 1.8, 'right')):
            cands.append({'Reference': (q(x), q(y0 - 3.4), 0, 1.27, just), 'Value': (q(x), q(y0 - 1.4), 0, 1.27, just)})
    ym = (y0 + y1) / 2
    for x, just in ((x1 + 1.0, 'left'), (x0 - 1.0, 'right')):
        cands.append({'Reference': (q(x), q(ym - 1.1), 0, 1.27, just), 'Value': (q(x), q(ym + 1.1), 0, 1.27, just)})
    texts = {'Reference': part.ref + ('A' if len(part.units) > 1 else ''), 'Value': part.value}
    for c in cands:
        rs = [rect(c[k][0], c[k][1], texts[k], c[k][2], c[k][4]) for k in c]
        if clear(rs):
            return c, rs
    c = cands[-1]
    return c, [rect(c[k][0], c[k][1], texts[k], c[k][2], c[k][4]) for k in c]


def head_cell(ctx, part, unit, rows):
    """The unit at (0, 0), not turned, with every pin drawn out."""
    cell = Cell(ctx)
    g = gfx_box(part, unit)
    fields, frects = head_fields(part, unit, rows, g)
    cell.solid((g[0] + 0.3, g[1] + 0.3, g[2] - 0.3, g[3] - 0.3))     # the pin tips stay free for their wires
    for r in frects:
        cell.solid(r)
    cell.sym(part, unit, 0, 0, 0, fields)
    rid = 0
    # pins on the top and bottom edges: supply symbols straight on, the rest labelled
    for row in rows:
        if row.side in 'LR':
            continue
        sgn = -1 if row.side == 'T' else 1
        if row.net is NC:
            for x, y in row.pts:
                cell.noconn(x, y)
            continue
        if not ctx.is_power(row.net):
            for x, y in row.pts:
                n = STUB
                ang = 90 if sgn < 0 else 270
                while not cell.solid_free(cell.label_rect(row.net, x, y + sgn * n, ang)):
                    n += STUB
                cell.wire((x, y), (x, y + sgn * n))
                cell.label(row.net, x, y + sgn * n, ang)
            continue
        up = ctx.up(row.net)
        xs = [x for x, y in row.pts]
        y = row.pts[0][1]
        xm = xs[(len(xs) - 1) // 2]
        others = [x for o in rows if o.side == row.side and o is not row for x, yy in o.pts]
        done = False
        if up == (sgn < 0):
            for vert in (False, True):
                for k in range(1, 12):
                    ye = q(y + sgn * k * STUB)
                    rects, _ = ctx.pwr_rects(row.net, xm, ye, vert)
                    if any(r[0] - 0.3 < x < r[2] + 0.3 for r in rects for x in others):
                        break                            # the name would lie across a neighbour's stub
                    if (all(cell.solid_free(r) for r in rects) and all(cell.wire_free((x, y), (x, ye)) for x in xs)
                            and (len(xs) == 1 or cell.wire_free((xs[0], ye), (xs[-1], ye)))):
                        for x in xs:
                            cell.wire((x, y), (x, ye), 'b')
                        cell.path([(x, ye) for x in xs], 'b')
                        cell.power(row.net, xm, ye, vert)
                        done = True
                        break
                if done:
                    break
        else:                                            # symbol would point into the body: step aside first
            for k in range(2, 14):
                ye = q(y + sgn * k * STUB)
                for j in (1, -1, 2, -2, 3, -3, 4, -4, 5, -5, 6, -6):
                    xj = q((xs[-1] if j > 0 else xs[0]) + j * STUB)
                    rects, _ = ctx.pwr_rects(row.net, xj, ye)
                    if (all(cell.solid_free(r) for r in rects) and all(cell.wire_free((x, y), (x, ye)) for x in xs)
                            and cell.wire_free((min(xs[0], xj), ye), (max(xs[-1], xj), ye))):
                        for x in xs:
                            cell.wire((x, y), (x, ye), 'b')
                        cell.path([(x, ye) for x in sorted(xs + [xj])], 'b')
                        cell.power(row.net, xj, ye)
                        done = True
                        break
                if done:
                    break
        assert done, ('no room for supply pin', part.ref, row.net)
    # pins on the left and right edges
    todo = []
    for row in rows:
        if row.side not in 'LR':
            continue
        d = -1 if row.side == 'L' else 1
        if row.net is NC:
            for x, y in row.pts:
                cell.noconn(x, y)
            continue
        rid += 1
        segs, links = row.spec or ([Seg(row.net)], [])
        pw = ctx.is_power(row.net)
        x0, ys = row.pts[0][0], [y for x, y in row.pts]
        y = ys[-1] if pw and not ctx.up(row.net) else ys[0]
        first = STUB
        if len(ys) > 1:                                  # neighbours on one net: joined by a bar one stub out
            xb = q(x0 + d * STUB)
            for yy in ys:
                cell.wire((x0, yy), (xb, yy), rid)
            cell.path([(xb, yy) for yy in ys], rid)
            x0, first = xb, (0.0 if pw and len(segs) == 1 else STUB)
        r = Row(cell, rid, x0, y, d, segs, links, True, first)
        cell.virt[rid] = (min(x0, x0 + d * FAR), y, max(x0, x0 + d * FAR), y, rid)
        todo.append(r)
    groups = []                                          # neighbouring rows that start with a part in line
    for r in todo:
        r.advance(0)
        if len(r.segs) > 1 and not r.segs[0].shunts:
            if groups and groups[-1][-1].d == r.d and abs(groups[-1][-1].y - r.y) < 2.6:
                groups[-1].append(r)
            else:
                groups.append([r])
    for grp in groups:
        for r in grp:
            r.floor = snap(max(o.name_end for o in grp) + GRID)
    for r in todo:
        r.advance(1)
    for grp in groups:
        ends = [r for r in grp if r.i == len(r.segs) - 1 and not r.vertical()]
        for r in ends:
            r.label_floor = max(o.o for o in ends) + STUB
    for r in todo:
        if not r.vertical():
            r.advance(2)
    todo = [r for r in todo if not r.done]
    while todo:                                          # next: the row that needs the shortest leads now
        best = None
        for r in todo:
            before = cell.snap(), r.snap()
            r.advance(3)
            cost = r.leads
            cell.restore(before[0]); r.restore(before[1])
            if best is None or cost < best[0] - 0.01:
                best = (cost, r)
            if cost < 0.01:
                break
        best[1].advance(3)
        todo.remove(best[1])
    return cell


# ------------------------------------------------------------------ what is wired to what inside a block
def plan_block(ctx, heads, twos):
    """heads: [(part, unit, pin rows)], twos: the block's two-pin parts in declaration order.
    Sets row.spec = (segs, links) on the pin rows that carry parts; returns (free rows, supply parts)."""
    P = ctx.is_power
    supply, tp = [], {}
    for p in twos:
        a, b = (p.net[x.number] for x in p.pins)
        if P(a) and P(b):
            supply.append(p)
            continue
        for x in p.pins:
            if not P(p.net[x.number]):
                tp.setdefault(p.net[x.number], []).append((p, x.number))
    claimed = set(p.ref for p in supply)
    hp = collections.Counter()
    anchor = {}
    for k, (part, unit, rows) in enumerate(heads):
        for i, row in enumerate(rows):
            if row.net is NC:
                continue
            hp[row.net] += row.npins
            if row.side in 'LR' and row.net in tp:
                rank = (len(part.pins), k, i)
                if row.net not in anchor or rank < anchor[row.net][0]:
                    anchor[row.net] = (rank, row)

    def other(p, num):
        return p.net[far_pin(p, num)]

    def split(net):
        sh, se = [], []
        for p, num in tp.get(net, []):
            if p.ref not in claimed:
                (sh if P(other(p, num)) else se).append((p, num))
        return sh, se

    def claim(items):
        for p, num in items:
            claimed.add(p.ref)

    def walk(net, cover, tight, segs, links, at_pin=False):
        """Follow the chain from a node: cover = pins of the net already on the row."""
        while True:
            seg = Seg(net)
            segs.append(seg)
            if not at_pin and net in anchor:
                return                                   # that pin draws the net's parts
            sh, se = split(net)
            se = [x for x in se if other(*x) != net]
            closed = cover + len(sh) + len(se) == ctx.total[net] and hp[net] == (cover if at_pin else 0)
            fits = lambda x: not tight or slim(x[0])
            if closed and len(se) == 1 and fits(se[0]):
                seg.shunts = sh
                claim(sh + se)
                links.append(se[0])
                net, cover, at_pin = other(*se[0]), 1, False
                continue
            if closed and not se and len(sh) == 1 and fits(sh[0]):
                claim(sh)
                links.append(sh[0])
                segs.append(Seg(other(*sh[0])))
                return
            if at_pin:                                   # a part to another pin's net stands here too, under that net's label
                sh += [x for x in se if other(*x) in anchor and ctx.total[net] <= ctx.total[other(*x)]]
            seg.shunts = sh
            claim(sh)
            return

    for part, unit, rows in heads:
        for row in rows:
            if anchor.get(row.net, (0, None))[1] is row:
                segs, links = [], []
                walk(row.net, row.npins, True, segs, links, True)
                row.spec = (segs, links)
    free = []
    for p in twos:
        if p.ref in claimed:
            continue
        a, b = p.pins[0].number, p.pins[1].number
        na, nb = p.net[a], p.net[b]
        claimed.add(p.ref)
        if P(na) or P(nb):
            sig, pw = (b, a) if P(na) else (a, b)
            net = p.net[sig]
            sh, se = split(net)
            if 1 + len(sh) + len(se) == ctx.total[net] and hp[net] == 0 and len(sh) + len(se) == 1:
                segs, links = [Seg(p.net[pw])], [(p, pw)]           # supply - part - node - ...
                walk(net, 1, False, segs, links)
            else:
                segs, links = [Seg(net, [(p, sig)] + sh)], []       # label with the net's parts hanging from it
                claim(sh)
        else:
            left, llinks, segs, links = [], [], [], []
            walk(na, 1, False, left, llinks)
            walk(nb, 1, False, segs, links)
            segs = left[::-1] + segs
            links = [(x, far_pin(x, num)) for x, num in llinks[::-1]] + [(p, a)] + links
        rank = lambda n: 1 if not P(n) else 0 if ctx.up(n) else 2
        if rank(segs[0].net) > rank(segs[-1].net):
            segs, links = segs[::-1], [(x, far_pin(x, num)) for x, num in links[::-1]]
        free.append((segs, links))
    return free, supply


def free_cell(ctx, segs, links):
    """A chain or a labelled node on its own: starts with a label or power symbol at the left."""
    cell = Cell(ctx)
    net = segs[0].net
    if ctx.is_power(net):
        cell.power(net, 0, 0)
    else:
        cell.label(net, 0, 0, 180)
    Row(cell, 1, 0.0, 0.0, 1, segs, links, False, STUB, True).advance(3)
    return cell


def supply_cells(ctx, parts, maxw):
    """Parts between two supplies: links (ferrite, shunt resistor, diode) lying flat, capacitors standing on ground."""
    links, caps = [], []
    for p in parts:
        ups = [ctx.up(p.net[x.number]) for x in p.pins]
        (caps if ups[0] != ups[1] else links).append(p)
    order = {}
    for p in caps:
        top = [p.net[x.number] for x in p.pins if ctx.up(p.net[x.number])][0]
        order.setdefault(top, []).append(p)
    cells, cell, x = [], None, 0.0
    for p in links + [c for grp in order.values() for c in grp]:
        if cell is None:
            cell, x = Cell(ctx), 0.0
            cells.append(cell)
        a, b = p.pins[0].number, p.pins[1].number
        if p in links:
            n = plen(p)
            r = turn_for(p, a, -1, 0)
            box = gfx_box(p, 1, r)
            wa = max(text_w(p.net[a]) / 2 + 0.3, 1.5)
            wb = max(text_w(p.net[b]) / 2 + 0.3, 1.5)
            tw = max(text_w(p.ref), text_w(p.value)) / 2 + 0.6          # keep the part's texts clear of the supply names
            xa = snap(x + wa + GRID)
            xn = q(xa + max(STUB, snap(wa + tw - n / 2 + GRID / 2)))
            xb = q(xn + n + max(STUB, snap(wb + tw - n / 2 + GRID / 2)))
            y = 3.81
            fields, rects = chain_fields(p, q(xn + n / 2), y, r, box, 1.27)
            for t in rects:
                cell.solid(t)
            cell.solid((xn, y + min(box[1], -0.6), xn + n, y + max(box[3], 0.6)))
            cell.sym(p, 1, q(xn + n / 2), y, r, fields)
            cell.wire((xa, y), (xn, y)); cell.wire((q(xn + n), y), (xb, y))
            cell.power(p.net[a], xa, y); cell.power(p.net[b], xb, y)
            x = xb + wb
        else:
            top = a if ctx.up(p.net[a]) else b
            r = turn_for(p, top, 0, -1)
            box = gfx_box(p, 1, r)
            n = plen(p)
            wt = max(text_w(p.net[top]) / 2 + 0.3, text_w(p.net[far_pin(p, top)]) / 2 + 0.3, -box[0] + 0.3)
            xc = snap(x + wt + GRID)
            fields, rects = chain_fields(p, xc, q(n / 2), r, box, 1.27, 1)
            for t in rects:
                cell.solid(t)
            cell.solid((xc + box[0], 0, xc + box[2], n))
            cell.sym(p, 1, xc, q(n / 2), r, fields)
            cell.power(p.net[top], xc, 0); cell.power(p.net[far_pin(p, top)], xc, n)
            x = max(xc + wt, max(t[2] for t in rects) + 0.6)
        if x > maxw:
            cell = None
    return cells


# ------------------------------------------------------------------ blocks and pages
class Block:
    def __init__(self, title):
        self.title, self.cells, self.w, self.h = title, [], 0.0, 0.0


GAP = 5.08


def flow(cells, maxw, x0=0.0, y0=0.0):
    """Cells left to right from x0, wrapping at maxw. Returns ([(cell, dx, dy)], right edge, y below the last row)."""
    out, x, y, rowh, w = [], x0, y0, 0.0, x0
    for c in cells:
        b = c.bbox()
        cw, ch = snap(b[2] - b[0] + GRID), snap(b[3] - b[1] + GRID)
        if x > x0 and x + cw > maxw:
            x, y, rowh = x0, y + rowh + GAP, 0.0
        out.append((c, snap(x - b[0] + GRID / 2), snap(y - b[1] + GRID / 2)))
        w = max(w, x + cw)
        x += cw + GAP
        rowh = max(rowh, ch)
    return out, w, y + rowh


def build_block(ctx, sheet, owner, members):
    """Draw the block's cells and arrange them: either in rows (ICs, then the supply row, then the loose
    circuits), or the first IC on the left with everything else flowing beside it. The smaller box wins."""
    d = ctx.d
    head = d.byref.get(owner)
    blk = Block(f'{owner}  {head.value}' if head else owner)
    twos = [p for p, u in members if two_pin(p)]
    heads = [(p, u, pin_rows(p, u)) for p, u in members if not two_pin(p)]
    free, supply = plan_block(ctx, heads, twos)
    hcells = [head_cell(ctx, p, u, rows) for p, u, rows in heads]
    fcells = [free_cell(ctx, s, l) for s, l in free]
    best = None
    for kind, width in (('rows', 380.0), ('rows', 250.0), ('rows', 180.0), ('rows', 120.0), ('side', 70.0), ('side', 110.0), ('side', 150.0)):
        if kind == 'side' and len(hcells) < 1:
            continue
        if kind == 'rows':
            placed, w, y = flow(hcells, width, GAP, GAP)
            maxw = max(w, min(width, 170.0))
            for group in (supply_cells(ctx, supply, maxw - GAP), fcells):
                if group:
                    more, w2, y = flow(group, maxw, GAP, y + GAP if placed else GAP)
                    placed, w = placed + more, max(w, w2)
        else:
            placed, w0, y0 = flow(hcells[:1], FAR, GAP, GAP)
            x0, maxw = w0 + GAP, w0 + GAP + width
            w, y = w0, GAP - GAP
            for group in (hcells[1:], supply_cells(ctx, supply, width), fcells):
                if group:
                    more, w2, y = flow(group, maxw, x0, y + GAP)
                    placed, w = placed + more, max(w, w2)
            y = max(y, y0)
        w, h = snap(max(w, text_w(blk.title, 1.9)) + GAP), snap(y + GAP)
        paper = min(i for i, (pw, ph) in enumerate(PAPERS.values()) if (w <= pw - 30 and h <= ph - 40) or i == 4)
        score = (max(paper, 1), round(w * h * (1.3 if w > 185 else 1.0)))    # smallest paper first (A4 counts as A3)
        if best is None or score < best[0]:
            best = (score, placed, w, h)
    blk.cells, blk.w, blk.h = best[1:]
    return blk


def flag_block(ctx, flags):
    """One PWR_FLAG per undriven supply net, each wired to the net's power symbol (or label)."""
    blk = Block('PWR_FLAG  supplies without a regulator output')
    cells = []
    for net in flags:
        c = Cell(ctx)
        c.ops.append(('flag', net, 0.0, 0.0))
        c.solid(trect(0, -4.6, 'PWR_FLAG', 1.0)); c.solid((-1.1, -2.6, 1.1, 0))
        c.pinpts[(0.0, 0.0)] += 1
        if ctx.is_power(net) and not ctx.up(net):
            c.wire((0, 0), (0, STUB)); c.power(net, 0, STUB)
        elif ctx.is_power(net):
            c.wire((0, 0), (10.16, 0)); c.power(net, 10.16, 0)
        else:
            c.wire((0, 0), (5.08, 0)); c.label(net, 5.08, 0, 0)
        cells.append(c)
    blk.cells, w, y = flow(cells, 180.0, GAP, GAP)
    blk.w, blk.h = snap(max(w, text_w(blk.title, 1.9)) + GAP), snap(y + GAP)
    return blk


PAPERS = {'A4': (297, 210), 'A3': (420, 297), 'A2': (594, 420), 'A1': (841, 594), 'A0': (1189, 841)}
MARGIN = 15.0
TITLE_W, TITLE_H = 112.0, 36.0           # KiCad's title block, bottom right


def layout_pack(blocks, pw, ph, foot=0.0):
    """Each block in turn goes to the highest free place, leftmost first (skyline). Returns ([(block, x, y)], fits)."""
    top, right, bottom = MARGIN + 6, pw - MARGIN, ph - MARGIN - foot
    sky = [(MARGIN, top)]                                # (x, y): the page is used down to y from x to the next entry
    out, fits = [], True
    for b in blocks:
        w, h = b.w + 10, b.h + 9
        best = None
        for i, (x, _) in enumerate(sky):
            if x + b.w > right:
                break
            y = max(yy for xx, yy in sky[i:] if xx < x + w)
            if y + b.h > (bottom - TITLE_H if x + b.w > pw - 10 - TITLE_W else bottom):
                continue
            if best is None or y < best[1] - 0.01:
                best = (x, y)
        if best is None:
            fits = False
            best = (MARGIN, max(yy for xx, yy in sky))
        x, y = best
        out.append((b, snap(x), snap(y)))
        after = [yy for xx, yy in sky if xx <= x + w][-1]  # level right of the block stays as it was
        sky = [(xx, yy) for xx, yy in sky if xx < x] + [(x, y + h), (x + w, after)] + [(xx, yy) for xx, yy in sky if xx > x + w]
    return out, fits


def layout(blocks, pw, ph, foot=0.0):
    """Blocks flow down the page in columns. Returns ([(block, x, y)], fits)."""
    top = MARGIN + 6
    cols, col, y = [], [], top
    for b in blocks:
        if col and y + b.h > ph - MARGIN - foot:
            cols.append(col); col, y = [], top
        col.append((b, y))
        y += b.h + 9
    if col:
        cols.append(col)
    out, x, fits = [], MARGIN, True
    for col in cols:
        w = max(b.w for b, y in col)
        for b, y in col:
            bottom = ph - MARGIN - foot - (TITLE_H if x + b.w > pw - 10 - TITLE_W else 0)
            if y + b.h > bottom or x + b.w > pw - MARGIN:
                fits = False
            out.append((b, snap(x), snap(y)))
        x += w + 10
    return out, fits


# ------------------------------------------------------------------ writer
class SheetWriter:
    def __init__(self, d, project, root_uuid, sheet, sheet_uuid, paper, count):
        self.d, self.project, self.root, self.sheet, self.suuid, self.paper = d, project, root_uuid, sheet, sheet_uuid, paper
        self.items = []
        self.libsyms = {}
        self.count = count               # project-wide counters for power symbol and flag references

    def lib(self, lib_id, sym):
        if lib_id not in self.libsyms:
            s = copy.deepcopy(sym); s[1] = lib_id
            self.libsyms[lib_id] = s

    def wire(self, a, b):
        self.items.append([S('wire'), [S('pts'), [S('xy'), a[0], a[1]], [S('xy'), b[0], b[1]]],
                           [S('stroke'), [S('width'), 0], [S('type'), S('default')]], [S('uuid'), uid(self.sheet, 'w', a, b)]])

    def junction(self, p):
        self.items.append([S('junction'), [S('at'), p[0], p[1]], [S('diameter'), 0], [S('color'), 0, 0, 0, 0],
                           [S('uuid'), uid(self.sheet, 'j', p)]])

    def glabel(self, net, p, ang, size=1.27):
        just = 'right' if ang in (180, 270) else 'left'
        self.items.append([S('global_label'), net, [S('shape'), S('passive')], [S('at'), p[0], p[1], ang],
                           _font(size, [S('justify'), S(just)]), [S('uuid'), uid(self.sheet, 'gl', net, p)],
                           [S('property'), 'Intersheetrefs', '${INTERSHEET_REFS}', [S('at'), p[0], p[1], 0],
                            _font(1.27, [S('hide'), S('yes')])]])

    def noconn(self, p):
        self.items.append([S('no_connect'), [S('at'), p[0], p[1]], [S('uuid'), uid(self.sheet, 'nc', p)]])

    def text(self, s, p, size=1.5, bold=False):
        f = [S('font'), [S('size'), size, size]] + ([S('bold')] if bold else [])
        self.items.append([S('text'), s, [S('exclude_from_sim'), S('no')], [S('at'), p[0], p[1], 0],
                           [S('effects'), f, [S('justify'), S('left'), S('bottom')]], [S('uuid'), uid(self.sheet, 't', s, p)]])

    def box(self, title, x0, y0, x1, y1):
        self.items.append([S('rectangle'), [S('start'), x0, y0], [S('end'), x1, y1],
                           [S('stroke'), [S('width'), 0.15], [S('type'), S('dash')]], [S('fill'), [S('type'), S('none')]],
                           [S('uuid'), uid(self.sheet, 'box', title, x0, y0)]])
        self.text(title, (x0 + 1.27, y0 - 0.6), 1.6, True)

    def symbol(self, part, unit, x, y, r, fields):
        """Symbol unit at (x, y) turned r degrees. fields: {name: (x, y, angle, size, justify)} for the visible ones."""
        self.lib(part.lib_id, part.sym)
        node = [S('symbol'), [S('lib_id'), part.lib_id], [S('at'), x, y, r], [S('unit'), unit],
                [S('exclude_from_sim'), S('no')], [S('in_bom'), S('yes')], [S('on_board'), S('yes')],
                [S('dnp'), S('yes' if part.dnp else 'no')], [S('uuid'), uid('sym', part.ref, unit)]]
        props = {p[1]: p for p in find(part.sym, 'property')}
        vals = {'Reference': part.ref, 'Value': part.value, 'Footprint': part.footprint,
                'Datasheet': props['Datasheet'][2] if 'Datasheet' in props else '', 'Description': part.desc or
                (props['Description'][2] if 'Description' in props else '')}
        if part.mpn:
            vals['Manufacturer'], vals['MPN'] = part.mpn
        for k, v in part.fields.items():
            vals[k] = v
        for k, v in vals.items():
            if k in fields:
                fx, fy, ang, size, just = fields[k]
                eff = _font(size, [S('justify'), S(just)]) if just else _font(size)
                node.append([S('property'), k, v, [S('at'), fx, fy, ang], eff])
            else:
                node.append([S('property'), k, v, [S('at'), x, y, 0], _font(1.27, [S('hide'), S('yes')])])
        for p in part.pins:
            node.append([S('pin'), p.number, [S('uuid'), uid('pin', part.ref, p.number)]])
        node.append([S('instances'), [S('project'), self.project,
                     [S('path'), '/' + self.root + '/' + self.suuid, [S('reference'), part.ref], [S('unit'), unit]]]])
        self.items.append(node)

    def _power(self, lib_id, sym, ref, value, x, y, tpos, key, size=1.27):
        self.lib(lib_id, sym)
        hid = _font(1.27, [S('hide'), S('yes')])
        self.items.append(
            [S('symbol'), [S('lib_id'), lib_id], [S('at'), x, y, 0], [S('unit'), 1], [S('exclude_from_sim'), S('no')],
             [S('in_bom'), S('yes')], [S('on_board'), S('yes')], [S('dnp'), S('no')], [S('uuid'), uid(*key)],
             [S('property'), 'Reference', ref, [S('at'), x, y, 0], hid],
             [S('property'), 'Value', value, [S('at'), tpos[0], tpos[1], tpos[2]], _font(size)],
             [S('property'), 'Footprint', '', [S('at'), x, y, 0], hid],
             [S('property'), 'Datasheet', '', [S('at'), x, y, 0], hid],
             [S('property'), 'Description', '', [S('at'), x, y, 0], hid],
             [S('pin'), '1', [S('uuid'), uid(*key, 'pin')]],
             [S('instances'), [S('project'), self.project,
              [S('path'), '/' + self.root + '/' + self.suuid, [S('reference'), ref], [S('unit'), 1]]]]])

    def power(self, ctx, net, x, y, tpos):
        lib_id, sym = ctx.power_sym(net)[:2]
        self.count['pwr'] += 1
        self._power(lib_id, sym, f"#PWR{self.count['pwr']:04d}", net, x, y, tpos, ('pwr', self.sheet, net, x, y))

    def power_flag(self, net, x, y):
        self.count['flg'] += 1
        self._power('power:PWR_FLAG', design.load_symbol('power:PWR_FLAG'), f"#FLG{self.count['flg']:02d}", 'PWR_FLAG',
                    x, y, (x, q(y - 4.6), 0), ('flg', net), 1.0)

    def draw(self, ctx, cell, ox, oy):
        """Copy a cell's drawing to the sheet at offset (ox, oy)."""
        P = lambda x, y: (q(x + ox), q(y + oy))
        for op in cell.ops:
            if op[0] == 'wire':
                self.wire(P(*op[1]), P(*op[2]))
            elif op[0] == 'label':
                self.glabel(op[1], P(op[2], op[3]), op[4], op[5])
            elif op[0] == 'power':
                tx, ty, ta = op[4]
                self.power(ctx, op[1], *P(op[2], op[3]), (q(tx + ox), q(ty + oy), ta))
            elif op[0] == 'nc':
                self.noconn(P(op[1], op[2]))
            elif op[0] == 'flag':
                self.power_flag(op[1], *P(op[2], op[3]))
            elif op[0] == 'sym':
                part, unit, x, y, r, fields = op[1:]
                f = {k: (q(v[0] + ox), q(v[1] + oy)) + tuple(v[2:]) for k, v in fields.items()}
                self.symbol(part, unit, q(x + ox), q(y + oy), r, f)
        for p in cell.junctions():
            self.junction(P(*p))

    def dump(self, title, page, company):
        libs = [S('lib_symbols')] + list(self.libsyms.values())
        sch = [S('kicad_sch'), [S('version'), 20250114], [S('generator'), 'eeschema'], [S('generator_version'), '9.0'],
               [S('uuid'), self.suuid], [S('paper'), self.paper],
               [S('title_block'), [S('title'), title], [S('rev'), 'A'], [S('company'), company]],
               libs] + self.items + [[S('embedded_fonts'), S('no')]]
        return dumps(sch) + '\n'


def write(d, outdir, company=''):
    project = d.name
    root = uid(project, 'root')
    ctx = Ctx(d)
    count = {'pwr': 0, 'flg': 0}
    sheets = []
    # PWR_FLAGs: the nets the model reports, plus supply nets without a power output (their power symbols are power inputs)
    driven = {p.net.get(pin.number) for p in d.parts for pin in p.pins if pin.etype == 'power_out'}
    flags = sorted(set(d.undriven_power_nets()) | {n for n in ctx.power if n in ctx.nets and n not in driven})
    home = {}                            # each flag goes on the first sheet that has a pin of its net (ERC wants it there)
    for p in d.parts:
        for pin in p.pins:
            n = p.net.get(pin.number)
            if n is not NC and n is not None:
                k = d.sheets.index(p.sheet_of(pin.unit or p.units[0]))
                home[n] = min(home.get(n, k), k)
    home = {n: d.sheets[k] for n, k in home.items()}
    for i, name in enumerate(d.sheets):
        suuid = uid(project, 'sheet', name)
        groups = {}
        for p in d.parts:
            for u in p.units:
                if p.sheet_of(u) == name:
                    groups.setdefault(p.owner, []).append((p, u))
        blocks = [build_block(ctx, name, owner, members) for owner, members in groups.items()]
        here = [n for n in flags if home[n] == name]
        if here:
            blocks.append(flag_block(ctx, here))
        notes = d.notes.get(name, [])
        for paper in ('A4', 'A3', 'A2', 'A1', 'A0'):
            pw, ph = PAPERS[paper]
            for fn in (layout, layout_pack):
                placed, fits = fn(blocks, pw, ph, 3.0 * len(notes) + (2 if notes else 0))
                if fits: break
            if fits: break
        w = SheetWriter(d, project, root, name, suuid, paper, count)
        for b, x, y in placed:
            w.box(b.title, x, y, q(x + b.w), q(y + b.h))
            for cell, dx, dy in b.cells:
                w.draw(ctx, cell, q(x + dx), q(y + dy))
        for k, note in enumerate(notes):
            w.text(note, (snap(MARGIN), snap(ph - MARGIN - 2 - 3.0 * k)), 1.5)
        title = d.sheet_titles.get(name, name)
        open(os.path.join(outdir, f'{name}.kicad_sch'), 'w').write(w.dump(title, i + 2, company))
        sheets.append((name, title, suuid, i + 2))
    # root sheet
    items = []
    for i, (name, title, suuid, page) in enumerate(sheets):
        x, y = 25 + (i % 4) * 65, 30 + (i // 4) * 35

        def prop(k, v, py):
            return [S('property'), k, v, [S('at'), x, py, 0], _font(1.27, [S('justify'), S('left'), S('bottom')])]
        items.append([S('sheet'), [S('at'), x, y], [S('size'), 50, 18], [S('exclude_from_sim'), S('no')], [S('in_bom'), S('yes')],
                      [S('on_board'), S('yes')], [S('dnp'), S('no')], [S('fields_autoplaced'), S('yes')],
                      [S('stroke'), [S('width'), 0.15], [S('type'), S('solid')]], [S('fill'), [S('color'), 0, 0, 0, 0.0]],
                      [S('uuid'), suuid], prop('Sheetname', title, y - 0.7), prop('Sheetfile', f'{name}.kicad_sch', y + 21.5),
                      [S('instances'), [S('project'), project, [S('path'), '/' + root, [S('page'), str(page)]]]]])
    rootsch = [S('kicad_sch'), [S('version'), 20250114], [S('generator'), 'eeschema'], [S('generator_version'), '9.0'],
               [S('uuid'), root], [S('paper'), 'A4'],
               [S('title_block'), [S('title'), d.title], [S('rev'), 'A'], [S('company'), company]],
               [S('lib_symbols')]] + items + [[S('sheet_instances'), [S('path'), '/', [S('page'), '1']]], [S('embedded_fonts'), S('no')]]
    open(os.path.join(outdir, f'{project}.kicad_sch'), 'w').write(dumps(rootsch) + '\n')
    # project-local symbol library for the custom symbols, so the schematic's lib_ids resolve
    libs = {}
    for lib_id, sym in design.CUSTOM.items():
        libs.setdefault(lib_id.split(':')[0], []).append(sym)
    table = ['(sym_lib_table', '\t(version 7)']
    for lib, syms in libs.items():
        doc = [S('kicad_symbol_lib'), [S('version'), 20241209], [S('generator'), 'kicad_symbol_editor'], [S('generator_version'), '9.0']] + syms
        open(os.path.join(outdir, f'{lib}.kicad_sym'), 'w').write(dumps(doc) + '\n')
        table.append(f'\t(lib (name "{lib}")(type "KiCad")(uri "${{KIPRJMOD}}/{lib}.kicad_sym")(options "")(descr "project symbols"))')
    open(os.path.join(outdir, 'sym-lib-table'), 'w').write('\n'.join(table) + '\n)\n')
    return root, sheets
