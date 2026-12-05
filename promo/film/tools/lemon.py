"""The lemon of Oscuru's icon (ios/App/Icon/AppIcon.svg), drawn with Skia in the icon's own units
(1024 to its width, its centre at 512, 512), as an aperture.

The icon is an iris already: eight segments of flesh around an octagonal pupil, each edge a side of
the octagon flowing into a curve out to the rind. So the film's aperture is the icon's own
construction with its opening (rho, the octagon's radius: 96 in the icon) and its blades' sweep
free to change. At rho 96 it is the icon; opened past the flesh (rho 392) it is a lens, all glass.
"""
import math
import os
import re

import skia

HERE = os.path.dirname(os.path.abspath(__file__))
ICON = os.path.join(HERE, '..', '..', '..', 'ios', 'App', 'Icon', 'AppIcon.svg')
FONTS = os.path.join(HERE, '..', 'fonts')

C = 512.0
R_FLESH, R_PITH, R_RIND = 336.0, 352.0, 392.0
RHO_ICON, SWEEP_ICON, REACH_ICON = 96.0, math.radians(62), 150.0


def color(hex_, a=1.0):
    hex_ = hex_.lstrip('#')
    r, g, b = (int(hex_[i:i + 2], 16) for i in (0, 2, 4))
    return skia.Color4f(r / 255, g / 255, b / 255, a)


def mix(c1, c2, t):
    return skia.Color4f(*(a + (b - a) * t for a, b in zip(
        (c1.fR, c1.fG, c1.fB, c1.fA), (c2.fR, c2.fG, c2.fB, c2.fA))))


def _vesicles():
    """The juice vesicles of each segment, as the icon has them: (cx, cy, rx, ry, opacity, degrees)."""
    svg = open(ICON).read()
    out = []
    for k in range(8):
        group = re.search(r'<g clip-path="url\(#seg%d\)">(.*?)</g>' % k, svg).group(1)
        out.append([tuple(map(float, m)) for m in re.findall(
            r'<ellipse cx="([\d.]+)" cy="([\d.]+)" rx="([\d.]+)" ry="([\d.]+)" fill="#fff" opacity="([\d.]+)" transform="rotate\(([\d.]+)', group)])
    return out


VESICLES = _vesicles()

# The leaf (the icon's, at translate(790 236) rotate(-36)) and its veins.
LEAF = 'M-156 4 C -96 -86 64 -104 168 -6 C 70 84 -88 92 -156 4 Z'
LEAF_MID = 'M-156 4 C -50 -6 60 -10 168 -6'
LEAF_VEINS = [(x, y) for x, y in ((-96, 2.9), (-44, 1.3), (8, -0.2), (60, -1.8))]


def svg_path(d):
    """A path from SVG path data (absolute M, L, Q, C, A and Z: what the icon uses)."""
    tokens = re.findall(r'[MLQCAZ]|-?[\d.]+', d)
    p, i, cmd = skia.Path(), 0, None
    take = lambda n: [float(t) for t in tokens[i:i + n]]
    while i < len(tokens):
        if tokens[i] in 'MLQCAZ':
            cmd = tokens[i]
            i += 1
            if cmd == 'Z':
                p.close()
                continue
        n = {'M': 2, 'L': 2, 'Q': 4, 'C': 6, 'A': 7}[cmd]
        v = take(n)
        i += n
        if cmd == 'M':
            p.moveTo(*v)
            cmd = 'L'
        elif cmd == 'L':
            p.lineTo(*v)
        elif cmd == 'Q':
            p.quadTo(*v)
        elif cmd == 'C':
            p.cubicTo(*v)
        else:
            rx, ry, rot, large, sweep, x, y = v
            p.arcTo(rx, ry, rot, skia.Path.ArcSize.kLarge_ArcSize if large else skia.Path.ArcSize.kSmall_ArcSize,
                    skia.PathDirection.kCW if sweep else skia.PathDirection.kCCW, x, y)
    return p


def typeface(name):
    return skia.Typeface.MakeFromFile(os.path.join(FONTS, name + '.ttf'))


# --- Geometry -------------------------------------------------------------------------------------

def geometry(rho, rot=0.0):
    """Vertices, control points and rim ends of the eight edges, for an opening of radius rho.

    In the icon each edge leaves vertex V_k along the side it ends (from V_k-1), reaches 150 units
    out as a quadratic's control point, and ends on the flesh's rim 62 degrees round from V_k. A
    closing iris winds its blades further round and reaches further; an opening one unwinds them."""
    t = (R_FLESH - rho) / (R_FLESH - RHO_ICON)            # 1 at the icon, 0 fully open
    sweep = SWEEP_ICON * max(t, 0) ** 0.9 if t > 0 else 0.0
    reach = REACH_ICON * max(t, 0)
    a = [math.radians(22.5 + 45 * k) + rot for k in range(8)]
    V = [(C + rho * math.cos(x), C + rho * math.sin(x)) for x in a]
    ctrl, ends = [], []
    for k in range(8):
        px, py = V[k - 1]
        dx, dy = V[k][0] - px, V[k][1] - py
        n = math.hypot(dx, dy) or 1
        ctrl.append((V[k][0] + reach * dx / n, V[k][1] + reach * dy / n))
        e = a[k] + sweep
        ends.append((C + R_FLESH * math.cos(e), C + R_FLESH * math.sin(e)))
    return {'V': V, 'C': ctrl, 'E': ends, 'a': a, 'sweep': sweep, 'rho': rho, 'rot': rot}


def octagon(g):
    p = skia.Path()
    p.moveTo(*g['V'][0])
    for v in g['V'][1:]:
        p.lineTo(*v)
    p.close()
    return p


def edge(g, k):
    p = skia.Path()
    p.moveTo(*g['V'][k])
    p.quadTo(*g['C'][k], *g['E'][k])
    return p


def segment(g, k):
    """Segment k: from V_k out along edge k, round the rim, back along edge k+1, then the side."""
    j = (k + 1) % 8
    p = skia.Path()
    p.moveTo(*g['V'][k])
    p.quadTo(*g['C'][k], *g['E'][k])
    a0 = math.degrees(g['a'][k] + g['sweep'])
    p.arcTo(skia.Rect(C - R_FLESH, C - R_FLESH, C + R_FLESH, C + R_FLESH), a0, 45, False)
    p.quadTo(*g['C'][j], *g['V'][j])
    p.close()
    return p


def disc(r, cx=C, cy=C):
    p = skia.Path()
    p.addCircle(cx, cy, r)
    return p


def opening(g):
    """What is seen through: the octagon, within the flesh's rim."""
    return skia.Op(octagon(g), disc(R_FLESH), skia.PathOp.kIntersect_PathOp)


# --- Painting -------------------------------------------------------------------------------------

def paint(c=None, shader=None, stroke=None, cap=skia.Paint.kRound_Cap, join=skia.Paint.kRound_Join, blur=0, blend=None):
    p = skia.Paint(AntiAlias=True)
    if c is not None:
        p.setColor4f(c)
    if shader is not None:
        p.setShader(shader)
    if stroke:
        p.setStyle(skia.Paint.kStroke_Style)
        p.setStrokeWidth(stroke)
        p.setStrokeCap(cap)
        p.setStrokeJoin(join)
    if blur:
        p.setMaskFilter(skia.MaskFilter.MakeBlur(skia.kNormal_BlurStyle, blur))
    if blend is not None:
        p.setBlendMode(blend)
    return p


def radial(cx, cy, r, stops):
    pos = [s[0] for s in stops]
    cols = [s[1] for s in stops]
    return skia.GradientShader.MakeRadial(skia.Point(cx, cy), r, [c.toColor() for c in cols], pos)


def linear(p0, p1, stops):
    return skia.GradientShader.MakeLinear([skia.Point(*p0), skia.Point(*p1)], [s[1].toColor() for s in stops], [s[0] for s in stops])


def sea(canvas, rect, night=0.0):
    """The icon's background: its sea (or, as night goes to 1, its dark), and the glow of sky in it."""
    stops = [(0, mix(color('#1557a3'), color('#12203a'), night)), (0.5, mix(color('#0b3570'), color('#080e1c'), night)),
             (1, mix(color('#051a38'), color('#030509'), night))]
    canvas.drawRect(rect, paint(shader=radial(0.42 * 1024, 0.30 * 1024, 0.90 * 1024, stops)))
    canvas.drawCircle(430, 420, 520, paint(shader=radial(430, 420, 520, [(0, color('#5aa0ff', 0.18 * (1 - night))), (1, color('#5aa0ff', 0))])))


def leaf(canvas, grow):
    """The leaf, unfurling from where it meets the lemon (grow 0..1)."""
    if grow <= 0:
        return
    base = (-156, 4)
    canvas.save()
    canvas.translate(790, 236)
    canvas.rotate(-36)
    canvas.translate(*base)
    canvas.rotate(-50 * (1 - grow) ** 2)
    s = 0.15 + 0.85 * grow
    canvas.scale(s, s * (0.55 + 0.45 * grow))
    canvas.translate(-base[0], -base[1])
    shape = svg_path(LEAF)
    canvas.save()
    canvas.translate(6, 10)
    canvas.drawPath(shape, paint(color('#000000', 0.35 * grow), blur=6))
    canvas.restore()
    canvas.drawPath(shape, paint(shader=linear((-156, -100), (168, 92), [(0, color('#62b04b')), (1, color('#2b6b2c'))])))
    canvas.save()
    canvas.clipPath(shape, doAntiAlias=True)
    vein = paint(color('#c4e7a0', 0.35), stroke=4)
    for x, y in LEAF_VEINS:
        for side in (-1, 1):
            v = skia.Path()
            v.moveTo(x, y)
            v.quadTo(x + 30, side * 30.0, x + 58, side * 62.0)
            canvas.drawPath(v, vein)
    canvas.drawPath(svg_path(LEAF_MID), paint(color('#c4e7a0', 0.7), stroke=6))
    canvas.restore()
    canvas.restore()


def outline(canvas, g, alpha=1.0):
    """The white round the pupil, drawn over it as the icon does."""
    canvas.drawPath(octagon(g), paint(color('#fff7d6', alpha), stroke=12))


def pupil(canvas, g, light=0.0, mat=1.0, hole=False, glass=1.0, glints=1.0, coating=0.0):
    """The glass in the opening: the icon's dark pupil, the light through it, its glints and, when it
    is wide open like a lens, the reflections of its coating. With hole, only what lies over what
    is behind."""
    rho = g['rho']
    half = rho * math.cos(math.radians(22.5))
    x0, size = C - half, 2 * half
    shape = opening(g)
    canvas.save()
    canvas.clipPath(shape, doAntiAlias=True)
    if glass > 0:
        stops = [(0, mix(color('#141c28'), color('#2b2112'), mat)), (0.55, mix(color('#06080c'), color('#0c0804'), mat)), (1, color('#000000'))]
        stops = [(p, skia.Color4f(c.fR, c.fG, c.fB, glass)) for p, c in stops]
        canvas.drawPaint(paint(shader=radial(x0 + 0.42 * size, x0 + 0.38 * size, 0.72 * size, stops)))
    if light > 0:
        canvas.drawPaint(paint(shader=radial(C, C, max(half * 1.15, 1), [
            (0, color('#fffaf0', light)), (0.55, color('#ffe2a8', light * 0.95)), (1, color('#ffb547', light * 0.55))])))
    if coating > 0:
        # A lens's front element: faint violet and green rings from its coating, a broad soft reflection.
        for r, col, a in ((0.64, '#8f78ff', 0.16), (0.40, '#6fe3a8', 0.12), (0.22, '#ffb36b', 0.10)):
            canvas.drawCircle(C, C, half * r, paint(color(col, a * coating), stroke=half * 0.035, blur=half * 0.01))
        canvas.drawPath(svg_path('M%.1f %.1f A %.1f %.1f 0 0 1 %.1f %.1f' % (C - 0.80 * half, C - 0.10 * half, 0.82 * half, 0.82 * half,
                                                                         C - 0.10 * half, C - 0.80 * half)),
                        paint(color('#ffffff', 0.10 * coating), stroke=half * 0.09, blur=half * 0.03))
    if glints > 0 and rho > 8:
        k = min(rho / RHO_ICON, 2.2)
        canvas.save()
        canvas.translate(C, C)
        canvas.scale(k, k)
        canvas.translate(-C, -C)
        canvas.drawCircle(C, C, 58, paint(color('#ffffff', 0.06 * glints), stroke=3))
        canvas.drawPath(svg_path('M452 480 A66 66 0 0 1 496 450 A76 76 0 0 0 468 494 Z'), paint(color('#ffffff', 0.6 * glints)))
        canvas.drawCircle(546, 546, 7, paint(color('#ffb347', 0.65 * glints)))
        canvas.drawCircle(560, 560, 3.5, paint(color('#7fe0d2', 0.6 * glints)))
        canvas.restore()
    canvas.restore()


def sheen(canvas, at, strength):
    """Light running round the rind: a bright arc centred at angle `at` (degrees, clockwise from 3 o'clock)."""
    if strength <= 0:
        return
    rect = skia.Rect(C - 372, C - 372, C + 372, C + 372)
    arc = skia.Path()
    arc.addArc(rect, at - 28, 56)
    canvas.drawPath(arc, paint(color('#ffffff', 0.55 * strength), stroke=26, blur=9, cap=skia.Paint.kButt_Cap))
    canvas.drawPath(arc, paint(color('#fff6d0', 0.35 * strength), stroke=60, blur=30, cap=skia.Paint.kButt_Cap))


def lemon(canvas, g, rind=1.0, hole=False):
    """The icon's lemon: shadow, rind, pith, the eight segments with their vesicles, the white
    between them; the pupil is drawn by pupil()."""
    shape = opening(g)
    canvas.save()
    if hole:
        canvas.clipPath(shape, skia.ClipOp.kDifference, True)
    canvas.drawCircle(522, 534, R_RIND, paint(color('#000000', 0.5 * rind), blur=18))
    canvas.drawCircle(C, C, R_RIND, paint(shader=radial(C, C, R_RIND, [
        (0.88, color('#f9dc2c')), (0.975, color('#e8b005')), (1, color('#c48a00'))])))
    canvas.drawCircle(C, C, R_PITH, paint(color('#fff7d6')))
    flesh = disc(R_FLESH)
    for k in range(8):
        seg = skia.Op(segment(g, k), flesh, skia.PathOp.kIntersect_PathOp)
        tip = '#ffcd12' if k % 2 == 0 else '#ffd622'
        canvas.drawPath(seg, paint(shader=radial(C, C, 332, [(0.28, color('#fff3b4')), (1, color(tip))])))
        canvas.save()
        canvas.clipPath(seg, doAntiAlias=True)
        canvas.drawPath(edge(g, (k + 1) % 8), paint(color('#b07a00', 0.32), stroke=34, cap=skia.Paint.kButt_Cap, blur=6))
        canvas.save()
        canvas.translate(C, C)
        canvas.rotate(math.degrees(g['rot']))
        canvas.translate(-C, -C)
        for cx, cy, rx, ry, op, deg in VESICLES[k]:
            canvas.save()
            canvas.rotate(deg, cx, cy)
            canvas.drawOval(skia.Rect(cx - rx, cy - ry, cx + rx, cy + ry), paint(color('#ffffff', op)))
            canvas.restore()
        canvas.restore()
        canvas.restore()
    canvas.save()
    canvas.clipPath(flesh, doAntiAlias=True)
    for k in range(8):
        canvas.drawPath(edge(g, k), paint(color('#fff7d6'), stroke=12))
    canvas.restore()
    gloss = svg_path('M148.6 407.8 A 378 378 0 0 1 459.4 137.7')
    canvas.drawPath(gloss, paint(shader=linear((148.6, 137.7), (459.4, 407.8), [(0, color('#ffffff', 0.55)), (0.6, color('#ffffff', 0))]), stroke=12))
    canvas.restore()
