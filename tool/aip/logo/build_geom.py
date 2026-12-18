# 从 1024 的位图图标里量出几何，生成矢量图标的几何数据 geom.json。
# 用法：python -I build_geom.py <icon.png> <输出 geom.json>
# 坐标系 = 源图的 1024x1024 像素坐标。
import json
import math
import sys

import numpy as np
from PIL import Image

SRC = sys.argv[1]
OUT = sys.argv[2]

im = Image.open(SRC).convert('RGBA')
assert im.size == (1024, 1024)
a = np.asarray(im).astype(float)
rgb = a[..., :3]
ink = 1.0 - rgb.min(axis=2) / 255.0

LC = (370.0, 510.0)  # 左环的极坐标原点
RC = (680.0, 512.0)  # 右环的极坐标原点


def bil(arr, x, y):
    x0 = int(math.floor(x))
    y0 = int(math.floor(y))
    fx = x - x0
    fy = y - y0
    return (arr[y0, x0] * (1 - fx) * (1 - fy) + arr[y0, x0 + 1] * fx * (1 - fy)
            + arr[y0 + 1, x0] * (1 - fx) * fy + arr[y0 + 1, x0 + 1] * fx * fy)


def pol(c, r, deg):
    t = math.radians(deg)
    return (c[0] + r * math.cos(t), c[1] - r * math.sin(t))


def ring_edges(c, deg):
    """沿射线从外往里找到环：返回（外沿半径, 内沿半径），按半峰值取亚像素边界。"""
    t = math.radians(deg)
    dx, dy = math.cos(t), -math.sin(t)
    step = 0.25
    rs = np.arange(240.0, 100.0, -step)
    v = np.array([bil(ink, c[0] + dx * r, c[1] + dy * r) for r in rs])
    i0 = int(np.argmax(v > 0.15))
    assert v[i0] > 0.15, deg
    i1 = i0
    while i1 < len(v) and v[i1] > 0.15:
        i1 += 1
    peak = float(np.median(v[i0:i1]))
    thr = peak * 0.5

    def cross(i_from, direction):
        i = i_from
        while 0 < i < len(v) - 1 and v[i] > thr:
            i += direction
        # v[i] <= thr < v[i - direction]
        j = i - direction
        f = (v[j] - thr) / max(1e-9, v[j] - v[i])
        return rs[j] + (rs[i] - rs[j]) * f

    mid = (i0 + i1) // 2
    return cross(mid, -1), cross(mid, +1)


def smooth(vals, k=3):
    vals = np.asarray(vals, float)
    out = vals.copy()
    n = len(vals)
    for i in range(n):
        lo, hi = max(0, i - k), min(n, i + k + 1)
        w = np.array([math.exp(-((j - i) / (k * 0.6)) ** 2) for j in range(lo, hi)])
        out[i] = (vals[lo:hi] * w).sum() / w.sum()
    return out


def smooth_lobe(vals):
    """环的内外沿半径：中间一大段用力平滑（位图边缘有一两个像素的抖动），
    靠近两端的地方只轻轻平滑——两端要和交叉处量出来的带子对齐，不能被拉偏。"""
    light = smooth(vals, 3)
    heavy = smooth(vals, 8)
    n = len(light)
    out = light.copy()
    for i in range(n):
        w = min(1.0, min(i, n - 1 - i) / 14.0)
        out[i] = light[i] * (1 - w) + heavy[i] * w
    return out


def color_at(x, y):
    acc = np.zeros(3)
    n = 0
    for ox in (-2, 0, 2):
        for oy in (-2, 0, 2):
            acc += bil(rgb, x + ox, y + oy)
            n += 1
    return acc / n


samples = []  # 每个细分点：外沿点 o、内沿点 i、颜色 c；按“画出来”的顺序

# ---- 左环：40° → 310°（上 → 左 → 下）
STEP = 2
angs = list(range(40, 311, STEP))
eo = []
ei = []
for d in angs:
    o, i = ring_edges(LC, d)
    eo.append(o)
    ei.append(i)
eo = smooth_lobe(eo)
ei = smooth_lobe(ei)
left = []
for d, o, i in zip(angs, eo, ei):
    po, pi = pol(LC, o, d), pol(LC, i, d)
    mid = ((po[0] + pi[0]) / 2, (po[1] + pi[1]) / 2)
    left.append({'o': po, 'i': pi, 'c': color_at(*mid)})

# ---- 起点：紫色那一段从左环 40° 处沿切线向右下延伸，末端藏在后面那条带子下面
p_a, p_b = left[2], left[0]


def mid_of(s):
    return ((s['o'][0] + s['i'][0]) / 2, (s['o'][1] + s['i'][1]) / 2)


ma, mb = mid_of(p_a), mid_of(p_b)
tl = math.hypot(mb[0] - ma[0], mb[1] - ma[1])
tx, ty = (mb[0] - ma[0]) / tl, (mb[1] - ma[1]) / tl
head = []
EXT = 40.0
n_ext = 8
for k in range(n_ext, 0, -1):
    s = EXT * k / n_ext
    c = color_at(mb[0] + tx * min(s, 22.0), mb[1] + ty * min(s, 22.0))
    head.append({
        'o': (left[0]['o'][0] + tx * s, left[0]['o'][1] + ty * s),
        'i': (left[0]['i'][0] + tx * s, left[0]['i'][1] + ty * s),
        'c': c,
    })

# ---- 右环：140° → -140°（上 → 右 → 下）
angs = list(range(140, -141, -STEP))
eo = []
ei = []
for d in angs:
    o, i = ring_edges(RC, d)
    eo.append(o)
    ei.append(i)
eo = smooth_lobe(eo)
ei = smooth_lobe(ei)
right = []
for d, o, i in zip(angs, eo, ei):
    po, pi = pol(RC, o, d), pol(RC, i, d)
    mid = ((po[0] + pi[0]) / 2, (po[1] + pi[1]) / 2)
    right.append({'o': po, 'i': pi, 'c': color_at(*mid)})

# ---- 交叉处照原图画（带子在这里“扭”了一下）：
#   P：左环下方出来、向右上走的那条，越走越淡，淡到没有；
#   Q：右环上方下来、向左下走的那条，末端斜着切掉；紫色那段的末端就压在 Q 下面。
# 两条都用“沿着带子走、每一步横切一刀找两边”的办法从位图上量。
WHITE = np.array([255.0, 255.0, 255.0])


def track(start, direction, steps, step=3.0, min_ink=0.0, max_half=30.0):
    out = []
    cx, cy = start
    dx, dy = direction
    for _ in range(steps):
        px, py = cx + dx * step, cy + dy * step
        nx, ny = -dy, dx
        cc = color_at(px, py)
        thr = max(14.0, 0.5 * float(np.linalg.norm(cc - WHITE)))
        ink_c = float(bil(ink, px, py))

        def walk(sign):
            s = 0.0
            while s < max_half:
                s += 0.5
                qx, qy = px + nx * s * sign, py + ny * s * sign
                c = bil(rgb, qx, qy)
                # 颜色明显变了（进了旁边的带子），或者墨色掉到一半以下（到了白缝），都算边
                if float(np.linalg.norm(c - cc)) > thr or float(bil(ink, qx, qy)) < 0.5 * ink_c:
                    return s - 0.25
            return s

        a_, b_ = walk(+1), walk(-1)
        e1 = (px + nx * a_, py + ny * a_)
        e2 = (px - nx * b_, py - ny * b_)
        mx, my = (e1[0] + e2[0]) / 2, (e1[1] + e2[1]) / 2
        iv = float(bil(ink, mx, my))
        if iv < min_ink or a_ + b_ < 2.5:
            break
        ndx, ndy = mx - cx, my - cy
        nl = math.hypot(ndx, ndy)
        dx, dy = dx * 0.6 + ndx / nl * 0.4, dy * 0.6 + ndy / nl * 0.4
        dl_ = math.hypot(dx, dy)
        dx, dy = dx / dl_, dy / dl_
        cx, cy = mx, my
        out.append({'o': e1, 'i': e2, 'c': color_at(mx, my), 'ink': iv, 'w': a_ + b_})
    return out


def unit(p, q):
    d = math.hypot(q[0] - p[0], q[1] - p[1])
    return ((q[0] - p[0]) / d, (q[1] - p[1]) / d)


# P：从左环末端顺着走，量到墨色很淡为止，再把透明度做成渐隐
p_raw = track(mid_of(left[-1]), unit(mid_of(left[-3]), mid_of(left[-1])), 60, min_ink=0.035)
ink0 = float(bil(ink, *mid_of(left[-1])))
c_ref = left[-1]['c']
for s_ in p_raw:
    al = max(0.0, min(1.0, s_['ink'] / ink0))
    s_['a'] = al
    # 位图上看到的是“颜色叠在白底上”，还原成“颜色 + 透明度”
    s_['c'] = np.clip(WHITE - (WHITE - s_['c']) / max(al, 0.08), 0, 255)
# 宽度在很淡的地方量不准：最后一截沿用前面稳定处的方向和宽度直线外推
stable = [k for k, s_ in enumerate(p_raw) if s_['a'] > 0.3]
ks = stable[-1]
d_p = unit(mid_of(p_raw[max(0, ks - 6)]), mid_of(p_raw[ks]))
for k in range(ks + 1, len(p_raw)):
    dist = 3.0 * (k - ks)
    p_raw[k]['o'] = (p_raw[ks]['o'][0] + d_p[0] * dist, p_raw[ks]['o'][1] + d_p[1] * dist)
    p_raw[k]['i'] = (p_raw[ks]['i'][0] + d_p[0] * dist, p_raw[ks]['i'][1] + d_p[1] * dist)
    p_raw[k]['c'] = p_raw[ks]['c']
p_raw[-1]['a'] = 0.0
# 量出来的两条边有一两个像素的抖动（旁边紧挨着圆头和白缝）：沿带子方向平滑一下。
# 把左环最后几个点接在前面一起平滑，保证接头处不折。
orient_ref = left[-8:]
for key_ in ('o', 'i'):
    # 左环的 o/i 与这里量出来的 o/i 可能不在同一侧：按离得近的那一侧接
    first = p_raw[0][key_]
    lk = min(('o', 'i'), key=lambda kk: math.hypot(left[-1][kk][0] - first[0], left[-1][kk][1] - first[1]))
    xs = [q[lk][0] for q in orient_ref] + [q[key_][0] for q in p_raw]
    ys = [q[lk][1] for q in orient_ref] + [q[key_][1] for q in p_raw]
    xs = smooth(xs, 4)
    ys = smooth(ys, 4)
    for k in range(len(p_raw)):
        w_ = min(1.0, (k + 1) / 4.0)  # 头几个点逐渐过渡，接头处保持原样
        p_raw[k][key_] = (p_raw[k][key_][0] * (1 - w_) + xs[len(orient_ref) + k] * w_,
                          p_raw[k][key_][1] * (1 - w_) + ys[len(orient_ref) + k] * w_)
print('P samples', len(p_raw), 'stable until', ks, 'end', mid_of(p_raw[-1]))

# Q：从右环起点倒着往左下走，走到带子被斜切掉为止；再倒过来接在右环前面
q_raw = track(mid_of(right[0]), unit(mid_of(right[2]), mid_of(right[0])), 60)
q_raw.reverse()
for s_ in q_raw:
    s_['a'] = 1.0
# 末端几步紧挨着紫色那段，量出来的边不干净：用后面稳定的一段把两条边直线外推过来，
# 再按原图的斜切线（位图上量的两个角点）切齐。
CUT_A = (496.7, 448.3)
CUT_B = (513.3, 474.0)


def line_hit(p, d, a, b):
    """从 p 沿方向 d 的直线与直线 ab 的交点。"""
    ex, ey = b[0] - a[0], b[1] - a[1]
    den = d[0] * ey - d[1] * ex
    t = ((a[0] - p[0]) * ey - (a[1] - p[1]) * ex) / den
    return (p[0] + d[0] * t, p[1] + d[1] * t)


K0, K1 = 7, 14
for key_ in ('o', 'i'):
    d_ = unit(q_raw[K1][key_], q_raw[K0][key_])
    end_ = line_hit(q_raw[K0][key_], d_, CUT_A, CUT_B)
    for k in range(K0):
        t = k / K0
        q_raw[k][key_] = (end_[0] + (q_raw[K0][key_][0] - end_[0]) * t,
                          end_[1] + (q_raw[K0][key_][1] - end_[1]) * t)
for k in range(K0):
    q_raw[k]['c'] = q_raw[K0]['c'] * 0.5 + q_raw[k]['c'] * 0.5
print('Q samples', len(q_raw), 'cut', q_raw[0]['o'], q_raw[0]['i'])

for s_ in head + left + right:
    s_['a'] = 1.0


def orient(seq):
    """让每个点的 o 都在行进方向的同一侧（屏幕坐标里的右手边）。"""
    for k, s_ in enumerate(seq):
        a_ = mid_of(seq[max(0, k - 1)])
        b_ = mid_of(seq[min(len(seq) - 1, k + 1)])
        m_ = mid_of(s_)
        cr = (b_[0] - a_[0]) * (s_['o'][1] - m_[1]) - (b_[1] - a_[1]) * (s_['o'][0] - m_[0])
        if cr < 0:
            s_['o'], s_['i'] = s_['i'], s_['o']


part1 = head + left + p_raw
part2 = q_raw + right
orient(part1)
orient(part2)
part2[0]['brk'] = True  # 这里和前一段不相连
chain = part1 + part2

# ---- 收尾：右环 -140° 处直接收成圆头
tail = right[-1]
pm = mid_of(tail)
pp = mid_of(right[-3])
dl = math.hypot(pm[0] - pp[0], pm[1] - pp[1])
ux, uy = (pm[0] - pp[0]) / dl, (pm[1] - pp[1]) / dl
hw = math.hypot(tail['o'][0] - tail['i'][0], tail['o'][1] - tail['i'][1]) / 2
vx, vy = (tail['o'][0] - pm[0]) / hw, (tail['o'][1] - pm[1]) / hw
cap = []
for k in range(0, 13):
    ang = math.pi * k / 12
    cap.append((pm[0] + vx * hw * math.cos(ang) + ux * hw * math.sin(ang),
                pm[1] + vy * hw * math.cos(ang) + uy * hw * math.sin(ang)))

# 颜色沿路径再平滑一下（两段各自平滑，不跨断点）
cols = np.array([s['c'] for s in chain])
n1 = len(part1)
for ch in range(3):
    cols[:n1, ch] = smooth(cols[:n1, ch], 3)
    cols[n1:, ch] = smooth(cols[n1:, ch], 3)

# 弧长（按中线）
mids = [mid_of(s) for s in chain]
arc = [0.0]
for k in range(1, len(mids)):
    arc.append(arc[-1] + math.hypot(mids[k][0] - mids[k - 1][0], mids[k][1] - mids[k - 1][1]))

# ---- 左边的星形：等值线追踪（marching squares），再平滑、抽稀
SC = (350, 512)
SR = 128
x0, y0, x1, y1 = SC[0] - SR - 2, SC[1] - SR - 2, SC[0] + SR + 2, SC[1] + SR + 2
sub = ink[y0:y1 + 1, x0:x1 + 1].copy()
yy, xx = np.mgrid[y0:y1 + 1, x0:x1 + 1]
sub[(xx - SC[0]) ** 2 + (yy - SC[1]) ** 2 > SR ** 2] = 0
peak = float(np.percentile(sub[sub > 0.3], 80))
f = sub / peak - 0.5
H, W = f.shape
segs = {}


def interp(pa, pb, va, vb):
    t = va / (va - vb)
    return (pa[0] + (pb[0] - pa[0]) * t, pa[1] + (pb[1] - pa[1]) * t)


def edge_pt(x, y, e):
    # e: 0 上、1 右、2 下、3 左
    if e == 0:
        return interp((x, y), (x + 1, y), f[y, x], f[y, x + 1])
    if e == 1:
        return interp((x + 1, y), (x + 1, y + 1), f[y, x + 1], f[y + 1, x + 1])
    if e == 2:
        return interp((x, y + 1), (x + 1, y + 1), f[y + 1, x], f[y + 1, x + 1])
    return interp((x, y), (x, y + 1), f[y, x], f[y + 1, x])


TABLE = {
    1: [(3, 0)], 2: [(0, 1)], 3: [(3, 1)], 4: [(1, 2)], 5: [(3, 0), (1, 2)], 6: [(0, 2)],
    7: [(3, 2)], 8: [(2, 3)], 9: [(2, 0)], 10: [(0, 1), (2, 3)], 11: [(2, 1)], 12: [(1, 3)],
    13: [(1, 0)], 14: [(0, 3)],
}
edges = []
for y in range(H - 1):
    for x in range(W - 1):
        code = ((f[y, x] > 0) * 1 + (f[y, x + 1] > 0) * 2 + (f[y + 1, x + 1] > 0) * 4
                + (f[y + 1, x] > 0) * 8)
        for ea, eb in TABLE.get(int(code), []):
            edges.append((edge_pt(x, y, ea), edge_pt(x, y, eb)))


def key(p):
    return (round(p[0] * 1000), round(p[1] * 1000))


nxt = {}
for pa, pb in edges:
    nxt.setdefault(key(pa), []).append(pb)
    nxt.setdefault(key(pb), []).append(pa)
loops = []
seen = set()
for pa, pb in edges:
    if key(pa) in seen:
        continue
    loop = [pa]
    seen.add(key(pa))
    cur = pb
    prev = pa
    while key(cur) not in seen:
        seen.add(key(cur))
        loop.append(cur)
        cands = [q for q in nxt[key(cur)] if key(q) != key(prev)]
        if not cands:
            break
        prev, cur = cur, cands[0]
    loops.append(loop)
loops.sort(key=len, reverse=True)
print('star loops', [len(l) for l in loops[:5]])
star = np.array(loops[0]) + np.array([x0, y0])


def resample(pts, step):
    d = np.hypot(*(np.roll(pts, -1, axis=0) - pts).T)
    cum = np.concatenate([[0], np.cumsum(d)])
    total = cum[-1]
    n = int(total / step)
    out = []
    closed = np.vstack([pts, pts[:1]])
    for k in range(n):
        s = total * k / n
        j = int(np.searchsorted(cum, s, side='right') - 1)
        t = (s - cum[j]) / max(1e-9, d[j])
        out.append(closed[j] * (1 - t) + closed[j + 1] * t)
    return np.array(out)


def smooth_closed(pts, sigma):
    n = len(pts)
    r = int(sigma * 3) + 1
    w = np.array([math.exp(-(k / sigma) ** 2 / 2) for k in range(-r, r + 1)])
    w /= w.sum()
    out = np.zeros_like(pts)
    for k, wk in zip(range(-r, r + 1), w):
        out += np.roll(pts, k, axis=0) * wk
    return out


def simplify(pts, eps):
    # Douglas-Peucker（开放折线）
    keep = np.zeros(len(pts), bool)
    keep[0] = keep[-1] = True
    stack = [(0, len(pts) - 1)]
    while stack:
        i, j = stack.pop()
        if j <= i + 1:
            continue
        p, q = pts[i], pts[j]
        seg = q - p
        L = math.hypot(*seg)
        rel = pts[i + 1:j] - p
        if L < 1e-9:
            dist = np.hypot(rel[:, 0], rel[:, 1])
        else:
            dist = np.abs(rel[:, 0] * seg[1] - rel[:, 1] * seg[0]) / L
        k = int(np.argmax(dist))
        if dist[k] > eps:
            keep[i + 1 + k] = True
            stack.append((i, i + 1 + k))
            stack.append((i + 1 + k, j))
    return pts[keep]


star = smooth_closed(resample(star, 0.75), 2.0)
half = len(star) // 2
star = np.vstack([simplify(star[:half + 1], 0.12)[:-1], simplify(np.vstack([star[half:], star[:1]]), 0.12)[:-1]])
print('star points', len(star), 'bbox', star.min(axis=0), star.max(axis=0))

geom = {
    'size': 1024,
    'ring': [dict({'o': [round(v, 2) for v in s['o']], 'i': [round(v, 2) for v in s['i']],
                   'c': [int(round(v)) for v in c], 's': round(al, 2), 'a': round(s['a'], 3)},
                  **({'brk': 1} if s.get('brk') else {}))
             for s, c, al in zip(chain, cols, arc)],
    'ring_len': round(arc[-1], 2),
    'cap': [[round(x, 2), round(y, 2)] for x, y in cap],
    'star': [[round(float(x), 2), round(float(y), 2)] for x, y in star],
    'star_color': [int(round(v)) for v in color_at(330, 512)],
    'star_center': [348.0, 512.0],
    'knot_center': [677.0, 514.5],
}
json.dump(geom, open(OUT, 'w'), separators=(',', ':'))
print('ring samples', len(chain), 'length', arc[-1], 'star color', geom['star_color'])
