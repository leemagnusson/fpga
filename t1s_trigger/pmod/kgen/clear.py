"""Clearance bookkeeping for hand-written routing: every pad, track and via is recorded per copper layer so a new
track or via can be checked the moment it is written, with a message that names what it hits. KiCad's DRC stays
the final word; this only makes mistakes show up where they are made.

Shapes: ('seg', ax, ay, bx, by, half_width) (a via or round pad is a zero-length segment) and
('rect', x0, y0, x1, y1). All in board mm.
"""
import math

CELL = 1.0


def _pt_seg(px, py, ax, ay, bx, by):
    dx, dy = bx - ax, by - ay
    L2 = dx * dx + dy * dy
    if L2 < 1e-12:
        return math.hypot(px - ax, py - ay)
    u = max(0.0, min(1.0, ((px - ax) * dx + (py - ay) * dy) / L2))
    return math.hypot(px - ax - u * dx, py - ay - u * dy)


def _cross(ax, ay, bx, by, cx, cy):
    return (bx - ax) * (cy - ay) - (by - ay) * (cx - ax)


def _seg_seg(a, b, c, d):
    (ax, ay), (bx, by), (cx, cy), (dx, dy) = a, b, c, d
    d1, d2 = _cross(cx, cy, dx, dy, ax, ay), _cross(cx, cy, dx, dy, bx, by)
    d3, d4 = _cross(ax, ay, bx, by, cx, cy), _cross(ax, ay, bx, by, dx, dy)
    if d1 * d2 < 0 and d3 * d4 < 0:
        return 0.0
    return min(_pt_seg(ax, ay, cx, cy, dx, dy), _pt_seg(bx, by, cx, cy, dx, dy),
               _pt_seg(cx, cy, ax, ay, bx, by), _pt_seg(dx, dy, ax, ay, bx, by))


def _seg_rect(a, b, r):
    x0, y0, x1, y1 = r
    for px, py in (a, b):
        if x0 <= px <= x1 and y0 <= py <= y1:
            return 0.0
    c = ((x0, y0), (x1, y0), (x1, y1), (x0, y1))
    return min(_seg_seg(a, b, c[i], c[(i + 1) % 4]) for i in range(4))


def gap(s, t):
    """Copper-to-copper distance between two shapes (negative values are clipped to 0)."""
    if s[0] == 'rect' and t[0] == 'rect':
        dx = max(s[1] - t[3], t[1] - s[3], 0.0); dy = max(s[2] - t[4], t[2] - s[4], 0.0)
        return math.hypot(dx, dy)
    if s[0] == 'rect':
        s, t = t, s
    a, b_ = (s[1], s[2]), (s[3], s[4])
    if t[0] == 'rect':
        return max(0.0, _seg_rect(a, b_, t[1:5]) - s[5])
    return max(0.0, _seg_seg(a, b_, (t[1], t[2]), (t[3], t[4])) - s[5] - t[5])


def _bbox(s):
    if s[0] == 'rect':
        return s[1], s[2], s[3], s[4]
    h = s[5]
    return min(s[1], s[3]) - h, min(s[2], s[4]) - h, max(s[1], s[3]) + h, max(s[2], s[4]) + h


class Clear:
    def __init__(self, layers):
        self.layers = list(layers)
        self.grid = {l: {} for l in self.layers}

    def _cells(self, bb, pad=0.0):
        x0, y0, x1, y1 = bb
        for i in range(int(math.floor((x0 - pad) / CELL)), int(math.floor((x1 + pad) / CELL)) + 1):
            for j in range(int(math.floor((y0 - pad) / CELL)), int(math.floor((y1 + pad) / CELL)) + 1):
                yield (i, j)

    def add(self, layers, shape, net, what=''):
        item = (shape, net, what)
        for l in (self.layers if layers == '*' else layers):
            g = self.grid[l]
            for c in self._cells(_bbox(shape)):
                g.setdefault(c, []).append(item)

    def worst(self, layers, shape, net, limit):
        """The nearest item of another net on any of the layers, if closer than limit: (gap, layer, item) or None."""
        best = None
        for l in (self.layers if layers == '*' else layers):
            g = self.grid[l]; seen = set()
            for c in self._cells(_bbox(shape), limit):
                for item in g.get(c, ()):
                    if item[1] == net and net is not None:
                        continue
                    if id(item) in seen:
                        continue
                    seen.add(id(item))
                    dist = gap(shape, item[0])
                    if dist < limit - 1e-6 and (best is None or dist < best[0]):
                        best = (dist, l, item)
        return best

    def free(self, layers, shape, net, limit):
        return self.worst(layers, shape, net, limit) is None
