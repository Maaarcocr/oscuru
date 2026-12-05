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


def ring_segment(r0, r1, a0, a1, cx=C, cy=C):
    """The part of a ring between radii r0 < r1 and angles a0 < a1 (degrees, clockwise from 3 o'clock)."""
    p = skia.Path()
    p.arcTo(skia.Rect(cx - r1, cy - r1, cx + r1, cy + r1), a0, a1 - a0, True)
    p.arcTo(skia.Rect(cx - r0, cy - r0, cx + r0, cy + r0), a1, a0 - a1, False)
    p.close()
    return p


def soft_arc(canvas, cx, cy, r, at, span, col, alpha, width, blur):
    """An arc of light centred at angle `at`, `span` degrees long, dying away toward its ends."""
    if alpha <= 0:
        return
    half = min(span / 720.0, 0.49)
    bell = [(0.5 - half * (1 - i / 6.0), math.sin(math.pi / 2 * i / 6.0) ** 2) for i in range(7)]
    stops = [(0.0, 0.0)] + bell + [(1 - p, v) for p, v in reversed(bell[:-1])] + [(1.0, 0.0)]
    canvas.save()
    canvas.rotate(at + 180, cx, cy)        # the sweep's seam away from the light
    sweep = skia.GradientShader.MakeSweep(cx, cy, [color(col, alpha * v).toColor() for _, v in stops], [p for p, _ in stops])
    canvas.drawCircle(cx, cy, r, paint(shader=sweep, stroke=width, blur=blur))
    canvas.restore()


# A lens's barrel, front to back: each step's radius (of the glass), how deep it lies, its black.
BARREL = ((0.905, 1.0, '#06080d'), (0.745, 2.1, '#04060a'), (0.575, 3.3, '#030407'), (0.415, 4.6, '#020305'), (0.265, 6.0, '#000000'))


def lens(canvas, g, amount, phi, tilt=(0.0, 0.0), power=1.0):
    """A camera's lens seen from the front, in the opening: black glass over a barrel of stepped
    rings (each lies further in, so they slide against one another as the view tilts), and the
    light at angle phi (degrees, clockwise from 3 o'clock) reflected in its coated elements: a
    window's panes toward the light, and the same window turned over, small and violet, across the
    centre, as a real lens shows it. The amber and the teal ghosts are the icon's own glints."""
    if amount <= 0:
        return
    Rg = R_FLESH
    lx, ly = math.cos(math.radians(phi)), math.sin(math.radians(phi))
    canvas.save()
    canvas.clipPath(opening(g), doAntiAlias=True)
    canvas.saveLayerAlpha(skia.Rect(C - Rg - 4, C - Rg - 4, C + Rg + 4, C + Rg + 4), int(255 * amount))
    # The front element: black, lifting to a cold blue at its edge.
    canvas.drawCircle(C, C, Rg + 4, paint(shader=radial(C, C, Rg, [
        (0, color('#010204')), (0.7, color('#03060c')), (0.93, color('#0a1322')), (1, color('#13233a'))])))
    # The barrel behind it.
    for frac, depth, col in BARREL:
        r = Rg * frac
        cx, cy = C - tilt[0] * depth, C - tilt[1] * depth
        # Each step shadows the one behind it, on the side the light comes from...
        canvas.drawCircle(cx - lx * r * 0.035, cy - ly * r * 0.035, r * 1.012, paint(color('#000000', 0.85), blur=r * 0.035))
        canvas.drawCircle(cx, cy, r, paint(shader=radial(cx + lx * r * 0.5, cy + ly * r * 0.5, r * 1.6, [
            (0, color(col)), (1, mix(color(col), color('#1b2f4f'), 0.8))])))
        # ...and its wall catches the light on the far side.
        canvas.drawCircle(cx, cy, r, paint(color('#93a8cc', 0.15), stroke=1.5))
        soft_arc(canvas, cx, cy, r, phi + 180, 170, '#eef3ff', 0.95 * power, max(2.2, r * 0.013), 0.8)
        soft_arc(canvas, cx, cy, r - r * 0.022, phi + 180, 150, '#8fb0ff', 0.42 * power, r * 0.06, r * 0.024)
    # The rear element, deep in: a breath of the coating's amber.
    r = Rg * BARREL[-1][0]
    cx, cy = C - tilt[0] * 6.4, C - tilt[1] * 6.4
    canvas.drawCircle(cx, cy, r * 0.92, paint(shader=radial(cx - lx * r * 0.25, cy - ly * r * 0.25, r * 0.9, [
        (0, color('#ffb36b', 0.20 * power)), (0.6, color('#6a3fff', 0.07 * power)), (1, color('#000000', 0))])))
    # The coating's sheen on the front element: a crescent on the side away from the light.
    crescent = skia.Op(disc(Rg), disc(Rg * 1.03, C + lx * Rg * 0.36, C + ly * Rg * 0.36), skia.PathOp.kDifference_PathOp)
    canvas.drawPath(crescent, paint(shader=linear((C - ly * Rg, C + lx * Rg), (C + ly * Rg, C - lx * Rg), [
        (0, color('#7a5cff', 0.0)), (0.3, color('#7a5cff', 0.46 * power)), (0.6, color('#3fd0c0', 0.32 * power)), (1, color('#3fd0c0', 0.0))]),
        blur=Rg * 0.06))
    # The light itself in the front element: a window's two panes, bent by the glass.
    corner = skia.CornerPathEffect.Make(Rg * 0.03)
    for a0, a1 in ((phi - 30, phi - 2.2), (phi + 2.2, phi + 30)):
        pane = paint(shader=radial(C, C, Rg, [(0.58, color('#ffffff', 0.03 * power)), (0.86, color('#f4f8ff', 0.62 * power))]), blur=2.2)
        pane.setPathEffect(corner)
        canvas.drawPath(ring_segment(Rg * 0.60, Rg * 0.855, a0, a1), pane)
    # The same window turned over and small, in the element behind: violet from its coating.
    back = paint(shader=radial(C, C, Rg, [(0.30, color('#d2c2ff', 0.62 * power)), (0.48, color('#7a5cff', 0.16 * power))]), blur=4.0)
    back.setPathEffect(corner)
    canvas.drawPath(ring_segment(Rg * 0.305, Rg * 0.47, phi + 180 - 24, phi + 180 + 24), back)
    # And once more, faint and green, further out.
    canvas.drawPath(ring_segment(Rg * 0.66, Rg * 0.715, phi + 180 - 15, phi + 180 + 15), paint(color('#7dffc0', 0.22 * power), blur=7))
    # Ghosts along the axis.
    canvas.drawCircle(C - lx * Rg * 0.148, C - ly * Rg * 0.148, Rg * 0.030, paint(color('#ffb347', 0.8 * power), blur=0.8))
    canvas.drawCircle(C - lx * Rg * 0.205, C - ly * Rg * 0.205, Rg * 0.015, paint(color('#7fe0d2', 0.75 * power), blur=0.5))
    # The rind's edge shadows the glass under it.
    canvas.drawCircle(C, C, Rg + 2, paint(color('#000000', 0.75), stroke=Rg * 0.06, blur=Rg * 0.03))
    canvas.restore()
    canvas.restore()


def shade(canvas, phi, dark, lit=70.0, r=R_RIND + 6):
    """The lemon in the dark, lit from one side: darkness over all of it but an arc toward the
    light at angle phi (dark 0..1; the arc is `lit` degrees to each side)."""
    if dark <= 0:
        return
    k = color('#000000', dark)
    o = color('#000000', 0)
    w = lit / 360.0
    canvas.save()
    canvas.rotate(phi + 180, C, C)        # the sweep's seam away from the light
    sweep = skia.GradientShader.MakeSweep(C, C, [c.toColor() for c in (k, k, o, k, k)], [0, 0.5 - w, 0.5, 0.5 + w, 1])
    canvas.drawCircle(C, C, r, paint(shader=sweep))
    canvas.restore()


def sheen(canvas, at, strength):
    """Light on the rind: a bright arc centred at angle `at` (degrees, clockwise from 3 o'clock)."""
    if strength <= 0:
        return
    soft_arc(canvas, C, C, 374, at, 64, '#ffffff', 0.85 * strength, 20, 7)
    soft_arc(canvas, C, C, 372, at, 96, '#fff6d0', 0.5 * strength, 56, 28)


def gloss(canvas, across, strength):
    """A band of light crossing the lemon's face (across 0..1, left to right, leaning)."""
    if strength <= 0:
        return
    x = C - 620 + 1240 * across
    canvas.save()
    canvas.clipPath(disc(R_RIND), doAntiAlias=True)
    band = skia.Path()
    band.moveTo(x - 70, C - 420)
    band.lineTo(x + 70, C - 420)
    band.lineTo(x - 110, C + 420)
    band.lineTo(x - 250, C + 420)
    band.close()
    canvas.drawPath(band, paint(color('#ffffff', 0.32 * strength), blur=38, blend=skia.BlendMode.kPlus))
    canvas.restore()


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
