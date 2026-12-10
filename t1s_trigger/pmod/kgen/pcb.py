"""Board builder on top of the pcbnew API.

Coordinates given to this module are board-local millimetres, x right, y down, origin at the
board's top left corner; OFFSET moves the board onto the KiCad page. Tracks are written by hand
in the board scripts: track() takes a list of points, each either (x, y) or a pad ('U1', '7').
"""
import math, os, subprocess
import pcbnew
from pcbnew import FromMM, ToMM, VECTOR2I
from design import NC
import clear

FPLIB = '/usr/share/kicad/footprints/'
OFFSET = (50.0, 50.0)
LAYER = {'F': pcbnew.F_Cu, 'B': pcbnew.B_Cu, 'In1': pcbnew.In1_Cu, 'In2': pcbnew.In2_Cu, 'In3': pcbnew.In3_Cu, 'In4': pcbnew.In4_Cu}


def mm(x, y):
    return VECTOR2I(FromMM(x + OFFSET[0]), FromMM(y + OFFSET[1]))


class Board:
    def __init__(self, d, layers, track=0.15, via=(0.5, 0.25), clearance=0.127):
        self.d = d
        self.b = pcbnew.CreateEmptyBoard()
        self.b.SetCopperLayerCount(layers)
        self.tw, self.via_d, self.via_drill = track, via[0], via[1]
        ds = self.b.GetDesignSettings()
        ds.m_MinClearance = FromMM(clearance); ds.m_TrackMinWidth = FromMM(min(track, 0.09)); ds.m_ViasMinSize = FromMM(0.4)
        ds.m_MinThroughDrill = FromMM(0.2); ds.m_CopperEdgeClearance = FromMM(0.3); ds.m_HoleClearance = FromMM(0.2)
        ds.m_HoleToHoleMin = FromMM(0.25); ds.m_ViasMinAnnularWidth = FromMM(0.1)
        nc = ds.m_NetSettings.GetDefaultNetclass()
        nc.SetClearance(FromMM(clearance)); nc.SetTrackWidth(FromMM(track)); nc.SetViaDiameter(FromMM(via[0])); nc.SetViaDrill(FromMM(via[1]))
        self.net = {}
        for name in sorted(d.nets()):
            ni = pcbnew.NETINFO_ITEM(self.b, name); self.b.Add(ni); self.net[name] = ni
        self.fp = {}
        self.n_tracks = self.n_vias = 0
        # clearance bookkeeping (see clear.py): off unless check is set; violations are collected, not raised
        self.clear = clear.Clear(list(LAYER)); self.check = False; self.clr = clearance; self.viol = []; self._pending = []

    # ------------------------------------------------------------ parts
    def place(self, ref, x, y, rot=0, side='F'):
        part = self.d.byref[ref]
        lib, name = part.footprint.split(':')
        fp = pcbnew.FootprintLoad(FPLIB + lib + '.pretty', name)
        assert fp, part.footprint
        fp.SetFPID(pcbnew.LIB_ID(lib, name))
        fp.SetReference(ref); fp.SetValue(part.value)
        fp.SetPosition(mm(x, y))
        self.b.Add(fp)                                     # flipping a footprint that is not on a board crashes pcbnew
        if side == 'B':
            fp.Flip(mm(x, y), pcbnew.FLIP_DIRECTION_LEFT_RIGHT)
        fp.SetOrientationDegrees(rot)
        if part.mpn:
            fp.SetField('Manufacturer', part.mpn[0]); fp.SetField('MPN', part.mpn[1])
            for f in fp.GetFields():
                if f.GetName() in ('Manufacturer', 'MPN'):
                    f.SetVisible(False)
        if part.dnp:
            fp.SetAttributes(fp.GetAttributes() | pcbnew.FP_DNP)
        fp.Value().SetVisible(False)
        fp.SetPath(pcbnew.KIID_PATH(f'/{self._sheet_uuid(part)}/{self._sym_uuid(part)}'))
        for pad in fp.Pads():
            num = pad.GetNumber()
            if num == '':
                continue                                   # mounting / alignment hole
            if num == 'MP' and num not in part.net:        # metal fitting of a connector: soldered to ground
                pad.SetNet(self.net['GND']); continue
            if num not in part.net:
                raise KeyError(f'{ref}: footprint pad {num} has no symbol pin')
            net = part.net[num]
            if net is not NC:
                pad.SetNet(self.net[net])
        self.fp[ref] = fp
        self._pending.append(ref)
        return fp

    # ------------------------------------------------------------ clearance bookkeeping
    def _flush(self):
        """Record the pads of the footprints placed since the last track or via, where they are now."""
        for ref in self._pending:
            if ref not in self.fp:
                continue
            for pad in self.fp[ref].Pads():
                if pad.GetDrillSize().x == 0 and not pad.IsOnLayer(pcbnew.F_Cu) and not pad.IsOnLayer(pcbnew.B_Cu):
                    continue                                   # paste or mask only
                num = pad.GetNumber(); pos = pad.GetPosition()
                x, y = ToMM(pos.x) - OFFSET[0], ToMM(pos.y) - OFFSET[1]
                tht = pad.GetDrillSize().x > 0
                if pad.GetAttribute() == pcbnew.PAD_ATTRIB_NPTH:
                    shape, net = ('seg', x, y, x, y, ToMM(pad.GetDrillSize().x) / 2 + 0.11), None
                elif pad.GetShape(pcbnew.F_Cu if tht or pad.IsOnLayer(pcbnew.F_Cu) else pcbnew.B_Cu) == pcbnew.PAD_SHAPE_CIRCLE:
                    shape = ('seg', x, y, x, y, ToMM(pad.GetSize(pcbnew.PADSTACK.ALL_LAYERS).x) / 2)
                    net = pad.GetNetname() or f'{ref}.{num}'
                else:
                    bb = pad.GetBoundingBox()
                    shape = ('rect', ToMM(bb.GetLeft()) - OFFSET[0], ToMM(bb.GetTop()) - OFFSET[1], ToMM(bb.GetRight()) - OFFSET[0], ToMM(bb.GetBottom()) - OFFSET[1])
                    net = pad.GetNetname() or f'{ref}.{num}'
                layers = '*' if tht or pad.GetAttribute() == pcbnew.PAD_ATTRIB_NPTH else ['F' if pad.IsOnLayer(pcbnew.F_Cu) else 'B']
                self.clear.add(layers, shape, net, f'{ref}.{num}')
        self._pending = []

    def _pad_shapes(self, ref):
        out = []
        for pad in self.fp[ref].Pads():
            if pad.GetDrillSize().x == 0 and not pad.IsOnLayer(pcbnew.F_Cu) and not pad.IsOnLayer(pcbnew.B_Cu):
                continue
            bb = pad.GetBoundingBox()
            shape = ('rect', ToMM(bb.GetLeft()) - OFFSET[0], ToMM(bb.GetTop()) - OFFSET[1], ToMM(bb.GetRight()) - OFFSET[0], ToMM(bb.GetBottom()) - OFFSET[1])
            layers = '*' if pad.GetDrillSize().x > 0 else ['F' if pad.IsOnLayer(pcbnew.F_Cu) else 'B']
            out.append((layers, shape, pad.GetNetname() or f'{ref}.{pad.GetNumber()}'))
        return out

    def yard(self, ref):
        fp = self.fp[ref]
        cy = fp.GetCourtyard(pcbnew.B_CrtYd if fp.GetLayer() == pcbnew.B_Cu else pcbnew.F_CrtYd)
        bb = cy.BBox() if cy.OutlineCount() else fp.GetBoundingBox()
        return ('B' if fp.GetLayer() == pcbnew.B_Cu else 'F', ToMM(bb.GetLeft()) - OFFSET[0], ToMM(bb.GetTop()) - OFFSET[1],
                ToMM(bb.GetRight()) - OFFSET[0], ToMM(bb.GetBottom()) - OFFSET[1])

    def fits(self, ref, margin=0.01):
        """A footprint just placed (not yet recorded): are its pads clear of all copper of other nets, and its
        courtyard clear of the courtyards recorded with keep()?"""
        self._pending = [r for r in self._pending if r != ref]; self._flush(); self._pending.append(ref)
        for layers, shape, net in self._pad_shapes(ref):
            if not self.clear.free(layers, shape, net, self.clr + margin):
                return False
        y = self.yard(ref)
        return not any(o[0] == y[0] and y[1] < o[3] - 0.005 and o[1] < y[3] - 0.005 and y[2] < o[4] - 0.005 and o[2] < y[4] - 0.005
                       for o in getattr(self, 'yards', []))

    def keep(self, ref):
        """Record a footprint's courtyard for later fits() tests."""
        if not hasattr(self, 'yards'): self.yards = []
        self.yards.append(self.yard(ref))

    def unplace(self, ref):
        self.b.Remove(self.fp[ref]); del self.fp[ref]
        self._pending = [r for r in self._pending if r != ref]

    def _test(self, layers, shape, net, what):
        self._flush()
        hit = self.clear.worst(layers, shape, net, self.clr)
        if hit and self.check:
            self.viol.append((what, round(hit[0], 3), hit[1], hit[2][1], hit[2][2]))
        return hit

    def ok_via(self, net, x, y, d=None, margin=0.0):
        self._flush()
        return self.clear.free('*', ('seg', x, y, x, y, (d or self.via_d) / 2), net, self.clr + margin)

    def ok_track(self, net, pts, layer='F', w=None, margin=0.0):
        self._flush()
        pts = [self.pt(p) for p in pts]
        return all(self.clear.free([layer], ('seg', a[0], a[1], c[0], c[1], (w or self.tw) / 2), net, self.clr + margin)
                   for a, c in zip(pts, pts[1:]))

    def report(self, show=12):
        print(f'clearance bookkeeping: {len(self.viol)} problems')
        for v in self.viol[:show]:
            print('   ', v)

    def put(self, ref, p1, direction, side='F'):
        """Two-pin part with pad 1 at p1 and pad 2 from there along direction (dx, dy), axis-aligned.
        Returns the two pad positions."""
        fp = self.place(ref, 0, 0, 0, side)
        a, c = self.pad(ref, 1), self.pad(ref, 2)
        pitch = math.hypot(a[0] - c[0], a[1] - c[1]); n = math.hypot(*direction)
        fp.SetPosition(mm(p1[0] + direction[0] / n * pitch / 2, p1[1] + direction[1] / n * pitch / 2))
        for rot in (0, 90, 180, 270):
            fp.SetOrientationDegrees(rot)
            q, q2 = self.pad(ref, 1), self.pad(ref, 2)
            if abs(q[0] - p1[0]) < 0.01 and abs(q[1] - p1[1]) < 0.01:
                return q, q2
        raise AssertionError((ref, p1, direction))

    def _sheet_uuid(self, part):
        import sch
        return sch.uid(self.d.name, 'sheet', part.sheet_of(part.units[0]))

    def _sym_uuid(self, part):
        import sch
        return sch.uid('sym', part.ref, part.units[0])

    def pad(self, ref, num):
        p = self.fp[ref].FindPadByNumber(str(num))
        assert p, (ref, num)
        pos = p.GetPosition()
        return (round(ToMM(pos.x) - OFFSET[0], 4), round(ToMM(pos.y) - OFFSET[1], 4))

    def pad_net(self, ref, num):
        return self.d.byref[ref].net[str(num)]

    def pads_of(self, ref):
        return {p.GetNumber(): self.pad(ref, p.GetNumber()) for p in self.fp[ref].Pads() if p.GetNumber()}

    def pt(self, p):
        return self.pad(*p) if isinstance(p[0], str) else (float(p[0]), float(p[1]))

    # ------------------------------------------------------------ copper
    def track(self, net, pts, layer='F', w=None):
        pts = [self.pt(p) for p in pts]
        for a, b in zip(pts, pts[1:]):
            if abs(a[0] - b[0]) < 1e-6 and abs(a[1] - b[1]) < 1e-6:
                continue
            shape = ('seg', a[0], a[1], b[0], b[1], (w or self.tw) / 2)
            self._test([layer], shape, net, f'track {net} {layer} ({a[0]:.2f},{a[1]:.2f})-({b[0]:.2f},{b[1]:.2f})')
            self.clear.add([layer], shape, net, f'track {net}')
            t = pcbnew.PCB_TRACK(self.b); t.SetStart(mm(*a)); t.SetEnd(mm(*b)); t.SetWidth(FromMM(w or self.tw))
            t.SetLayer(LAYER[layer]); t.SetNet(self.net[net]); self.b.Add(t); self.n_tracks += 1
        return pts[-1]

    def via(self, net, x, y, d=None, drill=None):
        shape = ('seg', x, y, x, y, (d or self.via_d) / 2)
        self._test('*', shape, net, f'via {net} ({x:.2f},{y:.2f})')
        self.clear.add('*', shape, net, f'via {net}')
        v = pcbnew.PCB_VIA(self.b); v.SetPosition(mm(x, y)); v.SetDrill(FromMM(drill or self.via_drill))
        v.SetWidth(pcbnew.PADSTACK.ALL_LAYERS, FromMM(d or self.via_d))
        v.SetViaType(pcbnew.VIATYPE_THROUGH); v.SetLayerPair(pcbnew.F_Cu, pcbnew.B_Cu); v.SetNet(self.net[net]); self.b.Add(v)
        self.n_vias += 1
        return (x, y)

    def zone(self, net, layer, pts, name='', clearance=0.2, min_w=0.2, solid=True, priority=0, pad_clear=None, holes=()):
        z = pcbnew.ZONE(self.b); z.SetLayer(LAYER[layer]); z.SetNet(self.net[net]); z.SetZoneName(name or f'{net}_{layer}')
        o = z.Outline(); o.NewOutline()
        for x, y in pts:
            o.Append(FromMM(x + OFFSET[0]), FromMM(y + OFFSET[1]))
        for h in holes:                                   # cut-outs in the outline
            hi = o.NewHole()
            for x, y in h:
                o.Append(FromMM(x + OFFSET[0]), FromMM(y + OFFSET[1]), 0, hi)
        z.SetLocalClearance(FromMM(clearance)); z.SetMinThickness(FromMM(min_w)); z.SetAssignedPriority(priority)
        z.SetPadConnection(pcbnew.ZONE_CONNECTION_FULL if solid else pcbnew.ZONE_CONNECTION_THERMAL)
        z.SetThermalReliefGap(FromMM(0.2)); z.SetThermalReliefSpokeWidth(FromMM(0.3))
        z.SetIslandRemovalMode(pcbnew.ISLAND_REMOVAL_MODE_ALWAYS)
        self.b.Add(z)
        return z

    def outline(self, w, h, r=0.0, x0=0.0, y0=0.0):
        self.size = (w, h)
        pts = [(x0, y0), (w, y0), (w, h), (x0, h)]
        for a, b in zip(pts, pts[1:] + pts[:1]):
            s = pcbnew.PCB_SHAPE(self.b); s.SetShape(pcbnew.SHAPE_T_SEGMENT); s.SetStart(mm(*a)); s.SetEnd(mm(*b))
            s.SetLayer(pcbnew.Edge_Cuts); s.SetWidth(FromMM(0.1)); self.b.Add(s)

    def hole(self, x, y, name='MountingHole_2.7mm_M2.5', ref=None):
        fp = pcbnew.FootprintLoad(FPLIB + 'MountingHole.pretty', name)
        assert fp, name
        fp.SetFPID(pcbnew.LIB_ID('MountingHole', name)); fp.SetReference(ref or f'H{len([r for r in self.fp if r.startswith("H")]) + 1}')
        fp.SetPosition(mm(x, y)); fp.Reference().SetVisible(False); fp.Value().SetVisible(False)
        fp.SetAttributes(fp.GetAttributes() | pcbnew.FP_EXCLUDE_FROM_BOM | pcbnew.FP_EXCLUDE_FROM_POS_FILES | pcbnew.FP_BOARD_ONLY)
        self.b.Add(fp); self.fp[fp.GetReference()] = fp
        self._pending.append(fp.GetReference())            # the hole is an obstacle on every layer

    def text(self, s, x, y, layer='F', size=0.8, rot=0):
        t = pcbnew.PCB_TEXT(self.b); t.SetText(s); t.SetPosition(mm(x, y))
        t.SetLayer(pcbnew.F_SilkS if layer == 'F' else pcbnew.B_SilkS)
        t.SetTextSize(VECTOR2I(FromMM(size), FromMM(size))); t.SetTextThickness(FromMM(0.15)); t.SetTextAngleDegrees(rot)   # 0.15: the thinnest silkscreen line JLCPCB prints
        if layer == 'B':
            t.SetMirrored(True)
        self.b.Add(t)

    # ------------------------------------------------------------ output
    def save(self, path, fill=True):
        pcbnew.SaveBoard(path, self.b)
        if fill:
            b = pcbnew.LoadBoard(path)                 # filling a board built in memory crashes the filler
            b.BuildConnectivity()
            pcbnew.ZONE_FILLER(b).Fill(b.Zones())
            pcbnew.SaveBoard(path, b)
        print(f'saved {os.path.basename(path)}: {len(self.fp)} footprints, {self.n_tracks} track segments, {self.n_vias} vias')


def render(pcb, out_png, layers, dpi=300, mirror=False):
    """Plot the given layers to a PNG (through PDF) for inspection."""
    pdf = out_png[:-4] + '.pdf'
    cmd = ['kicad-cli', 'pcb', 'export', 'pdf', '--layers', layers, '--mode-single', '-o', pdf, pcb]
    if mirror:
        cmd.insert(4, '--mirror')
    subprocess.run(cmd, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    subprocess.run(['pdftoppm', '-r', str(dpi), '-png', '-singlefile', pdf, out_png[:-4]], stdout=subprocess.DEVNULL)
    return out_png
