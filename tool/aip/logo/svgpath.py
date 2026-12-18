# 极简 SVG path 解析 + 拍平 + 栅格化（只为对比验证用）
import math
import re

from PIL import Image, ImageChops, ImageDraw

NUM = re.compile(r'[-+]?(?:\d*\.\d+|\d+\.?)(?:[eE][-+]?\d+)?')
NEED = {'M': 2, 'L': 2, 'H': 1, 'V': 1, 'C': 6, 'S': 4, 'Q': 4, 'T': 2, 'A': 7, 'Z': 0}


def tokenize(d):
    out = []
    i = 0
    cmd = None
    n = len(d)
    while i < n:
        ch = d[i]
        if ch.isspace() or ch == ',':
            i += 1
            continue
        if ch.isalpha():
            cmd = ch
            i += 1
            if cmd in 'Zz':
                out.append((cmd, []))
            continue
        k = NEED[cmd.upper()]
        args = []
        for j in range(k):
            while i < n and (d[i].isspace() or d[i] == ','):
                i += 1
            if cmd.upper() == 'A' and j in (3, 4):
                args.append(float(d[i]))
                i += 1
                continue
            m = NUM.match(d, i)
            assert m, (d[i:i + 20], cmd)
            args.append(float(m.group()))
            i = m.end()
        out.append((cmd, args))
        if cmd == 'M':
            cmd = 'L'
        if cmd == 'm':
            cmd = 'l'
    return out


def arc_points(x1, y1, rx, ry, phi, fa, fs, x2, y2, steps=24):
    if rx == 0 or ry == 0:
        return [(x2, y2)]
    phi = math.radians(phi)
    c, s = math.cos(phi), math.sin(phi)
    dx, dy = (x1 - x2) / 2, (y1 - y2) / 2
    x1p, y1p = c * dx + s * dy, -s * dx + c * dy
    rx, ry = abs(rx), abs(ry)
    lam = x1p ** 2 / rx ** 2 + y1p ** 2 / ry ** 2
    if lam > 1:
        rx *= math.sqrt(lam)
        ry *= math.sqrt(lam)
    num = rx ** 2 * ry ** 2 - rx ** 2 * y1p ** 2 - ry ** 2 * x1p ** 2
    den = rx ** 2 * y1p ** 2 + ry ** 2 * x1p ** 2
    co = math.sqrt(max(0, num / den)) * (-1 if fa == fs else 1)
    cxp, cyp = co * rx * y1p / ry, -co * ry * x1p / rx
    cx = c * cxp - s * cyp + (x1 + x2) / 2
    cy = s * cxp + c * cyp + (y1 + y2) / 2

    def ang(ux, uy, vx, vy):
        return math.atan2(ux * vy - uy * vx, ux * vx + uy * vy)

    t1 = ang(1, 0, (x1p - cxp) / rx, (y1p - cyp) / ry)
    dt = ang((x1p - cxp) / rx, (y1p - cyp) / ry, (-x1p - cxp) / rx, (-y1p - cyp) / ry)
    if not fs and dt > 0:
        dt -= 2 * math.pi
    if fs and dt < 0:
        dt += 2 * math.pi
    pts = []
    for k in range(1, steps + 1):
        t = t1 + dt * k / steps
        px, py = rx * math.cos(t), ry * math.sin(t)
        pts.append((c * px - s * py + cx, s * px + c * py + cy))
    return pts


def flatten(d, steps=24):
    subs = []
    cur = []
    x = y = 0
    sx = sy = 0
    lastc = None
    for cmd, a in tokenize(d):
        rel = cmd.islower()
        C = cmd.upper()
        if C == 'M':
            if cur:
                subs.append(cur)
            x, y = (x + a[0], y + a[1]) if rel else (a[0], a[1])
            sx, sy = x, y
            cur = [(x, y)]
        elif C == 'L':
            x, y = (x + a[0], y + a[1]) if rel else (a[0], a[1])
            cur.append((x, y))
        elif C == 'H':
            x = x + a[0] if rel else a[0]
            cur.append((x, y))
        elif C == 'V':
            y = y + a[0] if rel else a[0]
            cur.append((x, y))
        elif C in 'CS':
            if C == 'S':
                c1 = (2 * x - lastc[0], 2 * y - lastc[1]) if lastc else (x, y)
                rest = [x + a[0], y + a[1], x + a[2], y + a[3]] if rel else a
                p = [c1[0], c1[1]] + list(rest)
            else:
                p = [x + a[0], y + a[1], x + a[2], y + a[3], x + a[4], y + a[5]] if rel else a
            for k in range(1, steps + 1):
                t = k / steps
                u = 1 - t
                cur.append((
                    u ** 3 * x + 3 * u * u * t * p[0] + 3 * u * t * t * p[2] + t ** 3 * p[4],
                    u ** 3 * y + 3 * u * u * t * p[1] + 3 * u * t * t * p[3] + t ** 3 * p[5],
                ))
            lastc = (p[2], p[3])
            x, y = p[4], p[5]
            continue
        elif C == 'A':
            ex, ey = (x + a[5], y + a[6]) if rel else (a[5], a[6])
            cur.extend(arc_points(x, y, a[0], a[1], a[2], int(a[3]), int(a[4]), ex, ey, steps))
            x, y = ex, ey
        elif C == 'Z':
            x, y = sx, sy
            if cur:
                subs.append(cur)
                cur = []
        lastc = None
    if cur:
        subs.append(cur)
    return subs


def raster_evenodd(subs, size, scale=1.0, ox=0.0, oy=0.0, ss=4):
    W = size * ss
    acc = Image.new('1', (W, W), 0)
    for s in subs:
        if len(s) < 3:
            continue
        m = Image.new('1', (W, W), 0)
        ImageDraw.Draw(m).polygon(
            [((px * scale + ox) * ss, (py * scale + oy) * ss) for px, py in s], fill=1)
        acc = ImageChops.logical_xor(acc, m)
    return acc.convert('L').resize((size, size), Image.LANCZOS)
