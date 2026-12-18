# 从几何数据（geom.json）生成矢量图标的所有产物。只写文件，不联网。
#
# 用法（在仓库根目录）：
#   python -I tool/aip/logo/make_logo.py                 生成 SVG、安卓资源、Flutter 数据、各尺寸 PNG
#   python -I tool/aip/logo/make_logo.py --preview <目录> 另外渲染对比图和动画预览（GIF）
#
# 几何数据怎么来的：python -I tool/aip/logo/build_geom.py <1024 的位图图标> tool/aip/logo/geom.json
# （位图只用来量几何和取色；量完以后图标就完全由这里的矢量数据决定。）
#
# 图标 = 一条“无限 / 莫比乌斯”环（橙 → 紫 → 绿）+ 左边的星形 + 右边的结。
# 环沿路径的渐变在 SVG / VectorDrawable 里没有现成的写法，这里把环切成几十小段，
# 每段一个沿走向的线性渐变；段与段之间多盖一步，所以没有接缝。
import json
import math
import os
import sys

from PIL import Image, ImageChops, ImageDraw

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.dirname(os.path.dirname(os.path.dirname(HERE)))
RES = os.path.join(ROOT, 'android', 'app', 'src', 'main', 'res')
ASSETS = os.path.join(ROOT, 'assets')
sys.path.insert(0, HERE)
from svgpath import flatten  # noqa: E402

GEOM = json.load(open(os.path.join(HERE, 'geom.json')))

# 右边的结：24x24 坐标的路径，放到 1024 坐标里；描一圈同色的边，线条和原图一样粗
KNOT_D = "M22.2819 9.8211a5.9847 5.9847 0 0 0-.5157-4.9108 6.0462 6.0462 0 0 0-6.5098-2.9A6.0651 6.0651 0 0 0 4.9807 4.1818a5.9847 5.9847 0 0 0-3.9977 2.9 6.0462 6.0462 0 0 0 .7427 7.0966 5.98 5.98 0 0 0 .511 4.9107 6.051 6.051 0 0 0 6.5146 2.9001A5.9847 5.9847 0 0 0 13.2599 24a6.0557 6.0557 0 0 0 5.7718-4.2058 5.9894 5.9894 0 0 0 3.9977-2.9001 6.0557 6.0557 0 0 0-.7475-7.0729zm-9.022 12.6081a4.4755 4.4755 0 0 1-2.8764-1.0408l.1419-.0804 4.7783-2.7582a.7948.7948 0 0 0 .3927-.6813v-6.7369l2.02 1.1686a.071.071 0 0 1 .038.052v5.5826a4.504 4.504 0 0 1-4.4945 4.4944zm-9.6607-4.1254a4.4708 4.4708 0 0 1-.5346-3.0137l.142.0852 4.783 2.7582a.7712.7712 0 0 0 .7806 0l5.8428-3.3685v2.3324a.0804.0804 0 0 1-.0332.0615L9.74 19.9502a4.4992 4.4992 0 0 1-6.1408-1.6464zM2.3408 7.8956a4.485 4.485 0 0 1 2.3655-1.9728V11.6a.7664.7664 0 0 0 .3879.6765l5.8144 3.3543-2.0201 1.1685a.0757.0757 0 0 1-.071 0l-4.8303-2.7865A4.504 4.504 0 0 1 2.3408 7.872zm16.5963 3.8558L13.1038 8.364 15.1192 7.2a.0757.0757 0 0 1 .071 0l4.8303 2.7913a4.4944 4.4944 0 0 1-.6765 8.1042v-5.6772a.79.79 0 0 0-.407-.667zm2.0107-3.0231l-.142-.0852-4.7735-2.7818a.7759.7759 0 0 0-.7854 0L9.409 9.2297V6.8974a.0662.0662 0 0 1 .0284-.0615l4.8303-2.7866a4.4992 4.4992 0 0 1 6.6802 4.66zM8.3065 12.863l-2.02-1.1638a.0804.0804 0 0 1-.038-.0567V6.0742a4.4992 4.4992 0 0 1 7.3757-3.4537l-.142.0805L8.704 5.459a.7948.7948 0 0 0-.3927.6813zm1.0976-2.3654l2.602-1.4998 2.6069 1.4998v2.9994l-2.5974 1.4997-2.6067-1.4997Z"
KNOT_SCALE = 10.1614
KNOT_OX = 557.06
KNOT_OY = 392.05
KNOT_STROKE = 0.36  # 24x24 坐标里的描边宽度
KNOT_DARK = (20, 20, 20)
KNOT_LIGHT = (242, 242, 242)  # 深色背景上用

# 白色圆角底板（完整图标才有）
PLATE = (61.0, 61.0, 963.0, 963.0)
PLATE_R = 225.0
PLATE_BORDER = (229, 228, 221)

# 标志本身（不含底板）的范围和中心
LOGO_BOX = (177.0, 317.0, 873.0, 707.0)
LOGO_CX = (LOGO_BOX[0] + LOGO_BOX[2]) / 2
LOGO_CY = (LOGO_BOX[1] + LOGO_BOX[3]) / 2
LOGO_W = LOGO_BOX[2] - LOGO_BOX[0]

PER_PIECE = 5  # 每段包含几个细分步

# 系统启动画面动画的时间线（毫秒）
T_RING = 520  # 环画完
T_LOGO_START = 250  # 两个标志开始出现（环画到一半左右）
T_LOGO = 350  # 标志淡入 + 放大的时长
T_TOTAL = T_LOGO_START + T_LOGO
LOGO_FROM_SCALE = 0.86


def mid(s):
    return ((s['o'][0] + s['i'][0]) / 2, (s['o'][1] + s['i'][1]) / 2)


def build_pieces(per=PER_PIECE, split_fade=False):
    """把环切成段。每段：poly 多边形、p0/p1 渐变起止点、stops [(位置, (r,g,b), 透明度)]、s0/s1 弧长。"""
    ring = GEOM['ring']
    n = len(ring)
    runs = []
    start = 0
    for k in range(1, n):
        if ring[k].get('brk'):
            runs.append((start, k - 1))
            start = k
    runs.append((start, n - 1))
    out = []
    for ri, (lo, hi) in enumerate(runs):
        last_run = ri == len(runs) - 1
        # 这一串里从哪里开始变透明（渐隐的那一截整个做成一段，多个色标，避免半透明的段互相叠深）
        fade_from = None
        for k in range(lo, hi + 1):
            if ring[k]['a'] < 0.98:
                fade_from = k
                break
        solid_hi = hi if fade_from is None else fade_from
        i = lo
        while i < solid_hi:
            j = min(solid_hi, i + per)
            k = min(hi, j + 1)  # 多盖一步，压在下一段下面
            outer = [ring[m]['o'] for m in range(i, k + 1)]
            inner = [ring[m]['i'] for m in range(i, k + 1)]
            if last_run and j >= hi:
                poly = outer + GEOM['cap'][1:-1] + inner[::-1]
            else:
                poly = outer + inner[::-1]
            out.append({
                'poly': poly, 'p0': mid(ring[i]), 'p1': mid(ring[j]),
                'stops': [(0.0, tuple(ring[i]['c']), 1.0), (1.0, tuple(ring[j]['c']), 1.0)],
                's0': ring[i]['s'], 's1': ring[j]['s'],
            })
            i = j
        if split_fade and fade_from is not None:
            # 栅格化用：渐隐的那一截按细分步切开，各用各的颜色和透明度（不重叠）
            for m in range(fade_from, hi):
                out.append({
                    'poly': [ring[m]['o'], ring[m + 1]['o'], ring[m + 1]['i'], ring[m]['i']],
                    'p0': mid(ring[m]), 'p1': mid(ring[m + 1]),
                    'stops': [(0.0, tuple(ring[m]['c']), ring[m]['a']), (1.0, tuple(ring[m + 1]['c']), ring[m + 1]['a'])],
                    's0': ring[m]['s'], 's1': ring[m + 1]['s'],
                })
        elif fade_from is not None and fade_from < hi:
            outer = [ring[m]['o'] for m in range(fade_from, hi + 1)]
            inner = [ring[m]['i'] for m in range(fade_from, hi + 1)]
            p0, p1 = mid(ring[fade_from]), mid(ring[hi])
            dx, dy = p1[0] - p0[0], p1[1] - p0[1]
            ll = dx * dx + dy * dy
            stops = []
            for m in range(fade_from, hi + 1):
                q = mid(ring[m])
                t = ((q[0] - p0[0]) * dx + (q[1] - p0[1]) * dy) / ll
                t = max(0.0, min(1.0, t))
                if stops and t <= stops[-1][0]:
                    continue
                stops.append((round(t, 4), tuple(ring[m]['c']), ring[m]['a']))
            # 色标太密没有意义：隔一个取一个，首尾保留
            keep = stops[:1] + stops[1:-1:2] + stops[-1:]
            out.append({
                'poly': outer + inner[::-1], 'p0': p0, 'p1': p1, 'stops': keep,
                's0': ring[fade_from]['s'], 's1': ring[hi]['s'],
            })
    return out


PIECES = build_pieces()
RING_LEN = GEOM['ring_len']
STAR = GEOM['star']
STAR_COLOR = tuple(GEOM['star_color'])
STAR_C = tuple(GEOM['star_center'])
KNOT_C = tuple(GEOM['knot_center'])


def hexc(c, a=1.0, android=False):
    if android:
        return '#%02X%02X%02X%02X' % (int(round(a * 255)), c[0], c[1], c[2])
    return '#%02x%02x%02x' % tuple(c)


def fmt(v):
    s = '%.1f' % v
    return s[:-2] if s.endswith('.0') else s


def poly_d(poly):
    return 'M' + ' L'.join('%s,%s' % (fmt(x), fmt(y)) for x, y in poly) + ' Z'


def ease_out(t):
    t = max(0.0, min(1.0, t))
    return 1 - (1 - t) ** 3


def ease_out_inv(x):
    x = max(0.0, min(1.0, x))
    return 1 - (1 - x) ** (1.0 / 3.0)


def piece_timing(p):
    """环“画出来”时这一段的出现时刻和淡入时长（毫秒）。画笔位置按缓出走。"""
    t0 = T_RING * ease_out_inv(p['s0'] / RING_LEN)
    t1 = T_RING * ease_out_inv(p['s1'] / RING_LEN)
    return int(round(t0)), max(40, int(round(t1 - t0)))


def write(path, text):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    with open(path, 'w', encoding='utf-8', newline='\n') as f:
        f.write(text)
    print('wrote', os.path.relpath(path, ROOT))


# ---------------------------------------------------------------- SVG

def emit_svg(path, plate):
    o = ['<?xml version="1.0" encoding="UTF-8"?>',
         '<!-- AI Pilot 图标（矢量）。由 tool/aip/logo/make_logo.py 生成，不要手改。 -->',
         '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024" width="1024" height="1024">',
         '  <defs>']
    for n, p in enumerate(PIECES):
        o.append('    <linearGradient id="r%d" gradientUnits="userSpaceOnUse" x1="%s" y1="%s" x2="%s" y2="%s">' % (
            n, fmt(p['p0'][0]), fmt(p['p0'][1]), fmt(p['p1'][0]), fmt(p['p1'][1])))
        for t, c, a in p['stops']:
            op = '' if a >= 0.999 else ' stop-opacity="%.3f"' % a
            o.append('      <stop offset="%s" stop-color="%s"%s/>' % (('%.4f' % t).rstrip('0').rstrip('.') or '0', hexc(c), op))
        o.append('    </linearGradient>')
    o.append('  </defs>')
    if plate:
        o.append('  <rect id="plate" x="%s" y="%s" width="%s" height="%s" rx="%s" fill="#ffffff" stroke="%s" stroke-width="5"/>' % (
            fmt(PLATE[0] + 2.5), fmt(PLATE[1] + 2.5), fmt(PLATE[2] - PLATE[0] - 5), fmt(PLATE[3] - PLATE[1] - 5),
            fmt(PLATE_R), hexc(PLATE_BORDER)))
    o.append('  <g id="ring">')
    for n, p in enumerate(PIECES):
        o.append('    <path d="%s" fill="url(#r%d)"/>' % (poly_d(p['poly']), n))
    o.append('  </g>')
    o.append('  <path id="spark" d="%s" fill="%s"/>' % (poly_d(STAR), hexc(STAR_COLOR)))
    o.append('  <g id="knot" transform="translate(%s %s) scale(%s)">' % (KNOT_OX, KNOT_OY, KNOT_SCALE))
    o.append('    <path d="%s" fill="%s" stroke="%s" stroke-width="%s" stroke-linejoin="round"/>' % (
        KNOT_D, hexc(KNOT_DARK), hexc(KNOT_DARK), KNOT_STROKE))
    o.append('  </g>')
    o.append('</svg>')
    write(path, '\n'.join(o) + '\n')


# ---------------------------------------------------------------- Android

VD_HEAD = '''<?xml version="1.0" encoding="utf-8"?>
<!-- AI Pilot 标志（矢量）。由 tool/aip/logo/make_logo.py 生成，不要手改。 -->
'''


def vd_paths(indent, knot_color, animated):
    """环、星、结的 <path>/<group>。animated=True 时初始全透明、带名字，供动画用。"""
    o = []
    a0 = ' android:fillAlpha="0"' if animated else ''
    for n, p in enumerate(PIECES):
        name = ' android:name="r%d"' % n if animated else ''
        o.append('%s<path%s android:pathData="%s"%s>' % (indent, name, poly_d(p['poly']), a0))
        o.append('%s  <aapt:attr name="android:fillColor">' % indent)
        o.append('%s    <gradient android:type="linear" android:startX="%s" android:startY="%s" android:endX="%s" android:endY="%s">' % (
            indent, fmt(p['p0'][0]), fmt(p['p0'][1]), fmt(p['p1'][0]), fmt(p['p1'][1])))
        for t, c, a in p['stops']:
            o.append('%s      <item android:offset="%s" android:color="%s"/>' % (
                indent, ('%.4f' % t).rstrip('0').rstrip('.') or '0', hexc(c, a, android=True)))
        o.append('%s    </gradient>' % indent)
        o.append('%s  </aapt:attr>' % indent)
        o.append('%s</path>' % indent)
    s0 = ' android:scaleX="%s" android:scaleY="%s"' % (LOGO_FROM_SCALE, LOGO_FROM_SCALE) if animated else ''
    o.append('%s<group%s android:pivotX="%s" android:pivotY="%s"%s>' % (
        indent, ' android:name="spark"' if animated else '', fmt(STAR_C[0]), fmt(STAR_C[1]), s0))
    o.append('%s  <path%s android:pathData="%s" android:fillColor="%s"%s/>' % (
        indent, ' android:name="sparkPath"' if animated else '', poly_d(STAR), hexc(STAR_COLOR, android=True), a0))
    o.append('%s</group>' % indent)
    o.append('%s<group%s android:pivotX="%s" android:pivotY="%s"%s>' % (
        indent, ' android:name="knot"' if animated else '', fmt(KNOT_C[0]), fmt(KNOT_C[1]), s0))
    o.append('%s  <group android:translateX="%s" android:translateY="%s" android:scaleX="%s" android:scaleY="%s">' % (
        indent, KNOT_OX, KNOT_OY, KNOT_SCALE, KNOT_SCALE))
    o.append('%s    <path%s android:pathData="%s" android:fillColor="%s" android:strokeColor="%s" android:strokeWidth="%s" android:strokeLineJoin="round"%s%s/>' % (
        indent, ' android:name="knotPath"' if animated else '', KNOT_D, knot_color, knot_color, KNOT_STROKE,
        a0, ' android:strokeAlpha="0"' if animated else ''))
    o.append('%s  </group>' % indent)
    o.append('%s</group>' % indent)
    return o


def vd_vector(indent, dp, logo_dp, knot_color, animated):
    """一个 dp x dp 的 <vector>，标志宽 logo_dp、居中。路径坐标保持 1024 坐标，用 group 缩放平移。"""
    k = logo_dp / LOGO_W
    tx = dp / 2 - LOGO_CX * k
    ty = dp / 2 - LOGO_CY * k
    o = ['%s<vector xmlns:android="http://schemas.android.com/apk/res/android"' % indent,
         '%s    xmlns:aapt="http://schemas.android.com/aapt"' % indent,
         '%s    android:width="%ddp" android:height="%ddp"' % (indent, dp, dp),
         '%s    android:viewportWidth="%d" android:viewportHeight="%d">' % (indent, dp, dp),
         '%s  <group android:scaleX="%.5f" android:scaleY="%.5f" android:translateX="%.3f" android:translateY="%.3f">' % (
             indent, k, k, tx, ty)]
    o += vd_paths(indent + '    ', knot_color, animated)
    o.append('%s  </group>' % indent)
    o.append('%s</vector>' % indent)
    return o


def anim(prop, t0, dur, v0, v1, interp='@android:interpolator/decelerate_cubic'):
    return ('<objectAnimator android:propertyName="%s" android:startOffset="%d" android:duration="%d" '
            'android:valueFrom="%s" android:valueTo="%s" android:valueType="floatType" '
            'android:interpolator="%s"/>') % (prop, t0, dur, v0, v1, interp)


def emit_android():
    # 启动画面用的静态标志：288dp 画布，标志宽 160dp（落在系统要求的中间 192dp 圆内）。
    # 结的颜色走资源：浅色模式黑、深色模式白。
    write(os.path.join(RES, 'drawable', 'aip_logo.xml'),
          VD_HEAD + '\n'.join(vd_vector('', 288, 160, '@color/aip_logo_knot', False)) + '\n')
    # 桌面图标（自适应图标）的前景：108dp 画布，标志宽约 63dp；背景是白色，结固定用黑色。
    write(os.path.join(RES, 'drawable', 'aip_logo_fg.xml'),
          VD_HEAD + '\n'.join(vd_vector('', 108, 63.2, hexc(KNOT_DARK, android=True), False)) + '\n')
    # Android 12 及以上的系统启动画面：环沿路径“画出来”，画到一半两侧标志淡入并放大到原大小。
    o = [VD_HEAD.rstrip('\n'),
         '<!-- 时间线：环 0～%dms（缓出），标志 %d～%dms 淡入 + 从 %s 倍放大到原大小。' % (
             T_RING, T_LOGO_START, T_TOTAL, LOGO_FROM_SCALE),
         '     系统“动画时长缩放”为 0（关闭动画）时，动画直接跳到最后一帧，等于静态图。 -->',
         '<animated-vector xmlns:android="http://schemas.android.com/apk/res/android"',
         '    xmlns:aapt="http://schemas.android.com/aapt">',
         '  <aapt:attr name="android:drawable">']
    o += vd_vector('    ', 288, 160, '@color/aip_logo_knot', True)
    o.append('  </aapt:attr>')
    for n, p in enumerate(PIECES):
        t0, dur = piece_timing(p)
        o.append('  <target android:name="r%d"><aapt:attr name="android:animation">%s</aapt:attr></target>' % (
            n, anim('fillAlpha', t0, dur, 0, 1, '@android:interpolator/linear')))
    for grp, pth in (('spark', 'sparkPath'), ('knot', 'knotPath')):
        o.append('  <target android:name="%s"><aapt:attr name="android:animation"><set>%s%s</set></aapt:attr></target>' % (
            grp, anim('scaleX', T_LOGO_START, T_LOGO, LOGO_FROM_SCALE, 1), anim('scaleY', T_LOGO_START, T_LOGO, LOGO_FROM_SCALE, 1)))
        inner = anim('fillAlpha', T_LOGO_START, T_LOGO, 0, 1)
        if pth == 'knotPath':
            inner = '<set>%s%s</set>' % (inner, anim('strokeAlpha', T_LOGO_START, T_LOGO, 0, 1))
        o.append('  <target android:name="%s"><aapt:attr name="android:animation">%s</aapt:attr></target>' % (pth, inner))
    o.append('</animated-vector>')
    write(os.path.join(RES, 'drawable', 'aip_splash_anim.xml'), '\n'.join(o) + '\n')

    write(os.path.join(RES, 'values', 'colors.xml'), '''<?xml version="1.0" encoding="utf-8"?>
<resources>
    <color name="ic_launcher_background">#FFFFFF</color>
    <!-- 启动画面：背景色，以及标志里右边那个结的颜色（深色模式下换成浅色） -->
    <color name="aip_splash_background">#FFFFFF</color>
    <color name="aip_logo_knot">%s</color>
</resources>
''' % hexc(KNOT_DARK, android=True))
    write(os.path.join(RES, 'values-night', 'colors.xml'), '''<?xml version="1.0" encoding="utf-8"?>
<resources>
    <color name="aip_splash_background">#000000</color>
    <color name="aip_logo_knot">%s</color>
</resources>
''' % hexc(KNOT_LIGHT, android=True))
    # Android 11 及以下的启动页：纯色背景 + 居中的矢量标志（和 12 以上同样大小）
    launch = '''<?xml version="1.0" encoding="utf-8"?>
<!-- 由 tool/aip/logo/make_logo.py 生成。纯色背景 + 居中的矢量标志，各种屏幕密度都清晰。 -->
<layer-list xmlns:android="http://schemas.android.com/apk/res/android">
    <item android:drawable="@color/aip_splash_background"/>
    <item android:drawable="@drawable/aip_logo" android:gravity="center" android:width="288dp" android:height="288dp"/>
</layer-list>
'''
    write(os.path.join(RES, 'drawable', 'launch_background.xml'), launch)
    write(os.path.join(RES, 'mipmap-anydpi-v26', 'ic_launcher.xml'), '''<?xml version="1.0" encoding="utf-8"?>
<adaptive-icon xmlns:android="http://schemas.android.com/apk/res/android">
  <background android:drawable="@color/ic_launcher_background"/>
  <foreground android:drawable="@drawable/aip_logo_fg"/>
</adaptive-icon>
''')


# ---------------------------------------------------------------- Flutter

def emit_dart():
    def dl(vals):
        return ', '.join(fmt(v) for v in vals)

    o = ['// GENERATED by tool/aip/logo/make_logo.py — 不要手改。',
         '// AI Pilot 标志的矢量数据（1024 坐标系）。画法见 aip_logo.dart。',
         '// dart format off',
         '',
         'const double kAipLogoLeft = %s, kAipLogoTop = %s, kAipLogoRight = %s, kAipLogoBottom = %s;' % (
             fmt(LOGO_BOX[0]), fmt(LOGO_BOX[1]), fmt(LOGO_BOX[2]), fmt(LOGO_BOX[3])),
         'const double kAipRingLength = %s;' % fmt(RING_LEN),
         '',
         '/// 环的每一段：多边形顶点 x,y,x,y,…',
         'const List<List<double>> kAipRingPolys = [']
    for p in PIECES:
        o.append('  [%s],' % dl([v for q in p['poly'] for v in q]))
    o += ['];', '', '/// 每一段的渐变：起点 x,y、终点 x,y', 'const List<List<double>> kAipRingGradLines = [']
    for p in PIECES:
        o.append('  [%s],' % dl([p['p0'][0], p['p0'][1], p['p1'][0], p['p1'][1]]))
    o += ['];', '', '/// 每一段的色标位置', 'const List<List<double>> kAipRingGradStops = [']
    for p in PIECES:
        o.append('  [%s],' % ', '.join(('%.4f' % t).rstrip('0').rstrip('.') or '0' for t, _, _ in p['stops']))
    o += ['];', '', '/// 每一段的色标颜色（0xAARRGGBB）', 'const List<List<int>> kAipRingGradColors = [']
    for p in PIECES:
        o.append('  [%s],' % ', '.join('0x%02X%02X%02X%02X' % (int(round(a * 255)), c[0], c[1], c[2]) for _, c, a in p['stops']))
    o += ['];', '', '/// 每一段在环上的起止弧长', 'const List<List<double>> kAipRingArcs = [']
    for p in PIECES:
        o.append('  [%s],' % dl([p['s0'], p['s1']]))
    o += ['];', '', '/// 环的中线：x,y,弧长,x,y,弧长,…（高光沿着它走）', 'const List<double> kAipRingSpine = [']
    ring = GEOM['ring']
    row = []
    for k in range(0, len(ring), 3):
        m = mid(ring[k])
        row += [m[0], m[1], ring[k]['s']]
    o.append('  %s,' % dl(row))
    o += ['];', '', '/// 左边的星形：多边形顶点', 'const List<double> kAipSparkPoly = [', '  %s,' % dl([v for q in STAR for v in q]), '];',
          'const int kAipSparkColor = 0xFF%02X%02X%02X;' % STAR_COLOR,
          'const double kAipSparkCx = %s, kAipSparkCy = %s;' % (fmt(STAR_C[0]), fmt(STAR_C[1])),
          '', '/// 右边的结：若干闭合折线（奇偶填充），再描一圈边', 'const List<List<double>> kAipKnotPolys = [']
    for sub in knot_subpaths():
        o.append('  [%s],' % ', '.join('%.2f' % v for q in sub for v in q))
    o += ['];', 'const double kAipKnotStroke = %.3f;' % (KNOT_STROKE * KNOT_SCALE),
          'const double kAipKnotCx = %s, kAipKnotCy = %s;' % (fmt(KNOT_C[0]), fmt(KNOT_C[1])), '']
    write(os.path.join(ROOT, 'lib', 'aip', 'aip_logo_data.dart'), '\n'.join(o))


# ---------------------------------------------------------------- 栅格化（出 PNG、预览）

def knot_subpaths(steps=16):
    subs = flatten(KNOT_D, steps=steps)
    return [[(x * KNOT_SCALE + KNOT_OX, y * KNOT_SCALE + KNOT_OY) for x, y in s] for s in subs]


FINE = build_pieces(per=1, split_fade=True)
_KNOT = knot_subpaths()


def lerp_c(a, b, t):
    return tuple(int(round(a[k] + (b[k] - a[k]) * t)) for k in range(3))


def spine_point(pos):
    ring = GEOM['ring']
    s = pos * RING_LEN
    for k in range(1, len(ring)):
        if ring[k]['s'] >= s:
            return mid(ring[k])
    return mid(ring[-1])


def render(size, box, bg=(255, 255, 255), knot=KNOT_DARK, plate=False, head=None, logo_alpha=1.0,
           logo_scale=1.0, spot=None, transparent=False, ss=4):
    """把 box=(x0,y0,x1,y1)（1024 坐标，正方形）渲染成 size x size。
    head：环画到的弧长（None = 画完）；spot：高光中心在环上的位置 0..1（None = 没有）。"""
    W = size * ss
    sc = W / (box[2] - box[0])

    def tr(p, c=None, k=1.0):
        if c is not None:
            p = (c[0] + (p[0] - c[0]) * k, c[1] + (p[1] - c[1]) * k)
        return ((p[0] - box[0]) * sc, (p[1] - box[1]) * sc)

    img = Image.new('RGBA', (W, W), (0, 0, 0, 0) if transparent else bg + (255,))
    d = ImageDraw.Draw(img)
    under = bg
    if plate:
        x0, y0 = tr((PLATE[0], PLATE[1]))
        x1, y1 = tr((PLATE[2], PLATE[3]))
        d.rounded_rectangle((x0, y0, x1, y1), radius=PLATE_R * sc, fill=PLATE_BORDER + (255,))
        b = 5 * sc
        d.rounded_rectangle((x0 + b, y0 + b, x1 - b, y1 - b), radius=(PLATE_R - 5) * sc, fill=(255, 255, 255, 255))
        under = (255, 255, 255)
    sp = spine_point(spot) if spot is not None else None
    for p in FINE:
        if head is not None and p['s0'] >= head:
            continue
        (_, c0, a0), (_, c1, a1) = p['stops'][0], p['stops'][-1]
        c = lerp_c(c0, c1, 0.5)
        a = (a0 + a1) / 2
        if head is not None:
            a *= max(0.0, min(1.0, (head - p['s0']) / 60.0))  # 画笔头部软一点
        if sp is not None:
            m = ((p['p0'][0] + p['p1'][0]) / 2, (p['p0'][1] + p['p1'][1]) / 2)
            w = math.exp(-((math.hypot(m[0] - sp[0], m[1] - sp[1])) / 95.0) ** 2)
            c = lerp_c(c, (255, 255, 255), 0.62 * w)
        if transparent and not plate:
            layer = Image.new('RGBA', (W, W), (0, 0, 0, 0))
            ImageDraw.Draw(layer).polygon([tr(q) for q in p['poly']], fill=c + (int(round(a * 255)),))
            img.alpha_composite(layer) if a < 0.999 else d.polygon([tr(q) for q in p['poly']], fill=c + (255,))
        else:
            d.polygon([tr(q) for q in p['poly']], fill=lerp_c(under, c, a) + (255,))
    if logo_alpha > 0:
        m = Image.new('L', (W, W), 0)
        ImageDraw.Draw(m).polygon([tr(q, STAR_C, logo_scale) for q in STAR], fill=int(round(255 * logo_alpha)))
        img.paste(Image.new('RGBA', (W, W), STAR_COLOR + (255,)), (0, 0), m)
        acc = Image.new('1', (W, W), 0)
        lines = Image.new('L', (W, W), 0)
        ld = ImageDraw.Draw(lines)
        lw = max(1, int(round(KNOT_STROKE * KNOT_SCALE * sc * logo_scale)))
        for s in _KNOT:
            pts = [tr(q, KNOT_C, logo_scale) for q in s]
            mm = Image.new('1', (W, W), 0)
            ImageDraw.Draw(mm).polygon(pts, fill=1)
            acc = ImageChops.logical_xor(acc, mm)
            ld.line(pts + pts[:2], fill=255, width=lw, joint='curve')
        km = ImageChops.lighter(acc.convert('L'), lines)
        if logo_alpha < 1:
            km = km.point(lambda v: int(v * logo_alpha))
        img.paste(Image.new('RGBA', (W, W), knot + (255,)), (0, 0), km)
    return img.resize((size, size), Image.LANCZOS)


def logo_box(fill):
    """让标志的宽度占画面宽度的 fill，居中。"""
    side = LOGO_W / fill
    return (LOGO_CX - side / 2, LOGO_CY - side / 2, LOGO_CX + side / 2, LOGO_CY + side / 2)


def save_png(img, path):
    os.makedirs(os.path.dirname(path), exist_ok=True)
    img.save(path)
    print('wrote', os.path.relpath(path, ROOT), img.size)


def emit_pngs():
    full = (0.0, 0.0, 1024.0, 1024.0)
    # 旧系统的桌面图标：带白色圆角底板的完整图标（裁到底板范围）
    for name, size in [('mdpi', 48), ('hdpi', 72), ('xhdpi', 96), ('xxhdpi', 144), ('xxxhdpi', 192)]:
        save_png(render(size, PLATE, plate=True, transparent=True), os.path.join(RES, 'mipmap-' + name, 'ic_launcher.png'))
    icon = render(1024, full, plate=True, transparent=True)
    for name in ('app_icon.png', 'app_icon_2.png', 'app_icon_dark.png', 'app_icon_macos.png', 'app_icon_macos2.png', 'icon_mac.png'):
        save_png(icon, os.path.join(ASSETS, name))
    save_png(render(512, logo_box(0.92), transparent=True), os.path.join(ASSETS, 'start.png'))
    ico = os.path.join(ASSETS, 'app_icon.ico')
    render(256, PLATE, plate=True, transparent=True).save(ico, sizes=[(256, 256), (64, 64), (48, 48), (32, 32), (16, 16)])
    print('wrote', os.path.relpath(ico, ROOT))


# ---------------------------------------------------------------- 预览

def emit_preview(out):
    os.makedirs(out, exist_ok=True)
    # 1) 系统启动画面动画（按 aip_splash_anim.xml 的时间线模拟），浅色 / 深色并排
    box = logo_box(160.0 / 288.0)
    frames = []
    step = 20
    for t in list(range(0, T_TOTAL + 1, step)) + [T_TOTAL] * 25:
        head = RING_LEN * ease_out(t / T_RING) if t < T_RING else None
        la = ease_out((t - T_LOGO_START) / T_LOGO) if t > T_LOGO_START else 0.0
        ls = LOGO_FROM_SCALE + (1 - LOGO_FROM_SCALE) * la
        row = Image.new('RGB', (720, 360), (255, 255, 255))
        row.paste(render(360, box, head=head, logo_alpha=la, logo_scale=ls, ss=2).convert('RGB'), (0, 0))
        row.paste(render(360, box, bg=(0, 0, 0), knot=KNOT_LIGHT, head=head, logo_alpha=la, logo_scale=ls, ss=2).convert('RGB'), (360, 0))
        frames.append(row)
    frames[0].save(os.path.join(out, 'splash-anim.gif'), save_all=True, append_images=frames[1:], duration=step, loop=0)
    print('wrote splash-anim.gif', len(frames), 'frames')
    # 2) App 内等待时的高光流动（一圈 1.6 秒）
    frames = []
    n = 48
    for k in range(n):
        row = Image.new('RGB', (720, 360), (255, 255, 255))
        row.paste(render(360, box, spot=k / n, ss=2).convert('RGB'), (0, 0))
        row.paste(render(360, box, bg=(0, 0, 0), knot=KNOT_LIGHT, spot=k / n, ss=2).convert('RGB'), (360, 0))
        frames.append(row)
    frames[0].save(os.path.join(out, 'loading-loop.gif'), save_all=True, append_images=frames[1:], duration=33, loop=0)
    print('wrote loading-loop.gif', n, 'frames')
    # 3) 静态图：浅色 / 深色启动画面（按 1008px = 288dp@3.5x 的真实大小），以及完整图标
    save_png(render(1008, box).convert('RGB'), os.path.join(out, 'splash-light-1008.png'))
    save_png(render(1008, box, bg=(0, 0, 0), knot=KNOT_LIGHT).convert('RGB'), os.path.join(out, 'splash-dark-1008.png'))
    save_png(render(1024, (0.0, 0.0, 1024.0, 1024.0), plate=True, transparent=True), os.path.join(out, 'icon-1024.png'))


if __name__ == '__main__':
    if len(sys.argv) > 2 and sys.argv[1] == '--preview':
        emit_preview(sys.argv[2])
    else:
        emit_svg(os.path.join(ROOT, 'tool', 'aip', 'icon.svg'), plate=True)
        emit_svg(os.path.join(ROOT, 'tool', 'aip', 'logo', 'logo.svg'), plate=False)
        emit_android()
        emit_dart()
        emit_pngs()
        print('pieces', len(PIECES), 'ring length', RING_LEN)
