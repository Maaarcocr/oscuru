"""The film: every frame composed with Skia, finished in numpy, sent to ffmpeg.

    python3 tools/film.py stills 0 60 120 ...     # PNGs of those frames, into build/stills
    python3 tools/film.py render [part parts]     # build/frames/NNN.png (16-bit), for tools/master.sh

Frames are drawn at twice the film's size (3840 x 2160) and brought down to 1920 x 1080; fast moves
are drawn several times across a half-frame shutter and averaged (motion blur). Then the look, in
linear light: bloom, a little halation, a gentle vignette, grain.

Everything that happens, and when, is in timeline.py; the phone's screens are recorded by ui.cjs
(from ui.html, the mock-up's screens); the photo, as the app edited it, by photos.py.
"""
import functools
import math
import os
import sys

import cv2
import numpy as np
import skia

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import lemon as L  # noqa: E402
import timeline as T  # noqa: E402
from timeline import clamp, ease_in, ease_out, progress, smooth, smoother  # noqa: E402

W, H = 1920, 1080
SS = 2
RW, RH = W * SS, H * SS
FOCAL = 4600.0                      # in render pixels: about 45 degrees across
UI_SCALE = 4                        # the screens' pixels to a point
BUILD = T.BUILD


# --- Assets ---------------------------------------------------------------------------------------

def image(path):
    data = skia.Data.MakeFromFileName(path)
    img = skia.Image.MakeFromEncoded(data)
    if img is None:
        raise FileNotFoundError(path)
    return img.makeRasterImage()


@functools.lru_cache(maxsize=None)
def photo(name):
    return image(os.path.join(BUILD, 'photos', name + '.png'))


@functools.lru_cache(maxsize=6)
def screen(name):
    return image(os.path.join(BUILD, 'ui', name + '.png'))


@functools.lru_cache(maxsize=None)
def world():
    """The mountains as the eye sees them past the phone: out of focus, a little dimmer than the screen."""
    src = cv2.imread(os.path.join(BUILD, 'photos', 'original.png'), cv2.IMREAD_COLOR)
    src = cv2.resize(src, (1024, 683), interpolation=cv2.INTER_AREA).astype(np.float32) / 255
    lin = src ** 2.2
    blur = cv2.GaussianBlur(lin, (0, 0), 22)
    out = (np.clip(blur * 0.62, 0, 1) ** (1 / 2.2) * 255).astype(np.uint8)
    rgba = np.dstack([out[..., ::-1], np.full(out.shape[:2], 255, np.uint8)])
    return skia.Image.fromarray(rgba, colorType=skia.ColorType.kRGBA_8888_ColorType)


@functools.lru_cache(maxsize=None)
def ui_frames():
    return T.ui_frames()


@functools.lru_cache(maxsize=None)
def font(name, size):
    f = skia.Font(L.typeface(name), size)
    f.setSubpixel(True)
    f.setEdging(skia.Font.Edging.kSubpixelAntiAlias if False else skia.Font.Edging.kAntiAlias)
    f.setHinting(skia.FontHinting.kNone)
    return f


SAMPLING = skia.SamplingOptions(skia.FilterMode.kLinear, skia.MipmapMode.kLinear)


# --- iOS's continuous corners (the mock-up's cornerPath, for the phone's display and the cards) ---

_IN = [(1.52866471, 0), ('C', (1.08849323, 0), (0.86840689, 0), (0.66993427, 0.065496)), ('L', (0.63149399, 0.074911)),
       ('C', (0.50215896, 0.12198557), (0.38655049, 0.1964638), (0.29150724, 0.29150724))]
_OUT = [('C', (0.1964638, 0.38655049), (0.12198557, 0.50215896), (0.07491176, 0.63149399)), ('L', (0.06549569, 0.66993427)),
        ('C', (0, 0.86840689), (0, 1.08849323), (0, 1.52866483))]


def continuous(x0, y0, x1, y1, r):
    w, h = x1 - x0, y1 - y0
    r = min(r, min(w, h) / 2 / 1.52866483)
    maps = [lambda a, b: (w - a * r, b * r), lambda a, b: (w - b * r, h - a * r),
            lambda a, b: (a * r, h - b * r), lambda a, b: (b * r, a * r)]
    p = skia.Path()
    for i, m in enumerate(maps):
        halves = _IN + _OUT
        sx, sy = m(*halves[0])
        if i == 0:
            p.moveTo(x0 + w / 2, y0)
        p.lineTo(x0 + sx, y0 + sy)
        for kind, *pts in halves[1:]:
            q = [m(*pt) for pt in pts]
            if kind == 'C':
                p.cubicTo(x0 + q[0][0], y0 + q[0][1], x0 + q[1][0], y0 + q[1][1], x0 + q[2][0], y0 + q[2][1])
            else:
                p.lineTo(x0 + q[0][0], y0 + q[0][1])
    p.close()
    return p


# --- Drawing helpers ------------------------------------------------------------------------------

def paint(c=None, **kw):
    return L.paint(c, **kw)


def rgba(hex_, a=1.0):
    return L.color(hex_, a)


def glow(canvas, x, y, r, col, alpha):
    """A soft additive light."""
    if alpha <= 0:
        return
    canvas.drawCircle(x, y, r, paint(shader=L.radial(x, y, r, [
        (0, skia.Color4f(col.fR, col.fG, col.fB, alpha)), (0.25, skia.Color4f(col.fR, col.fG, col.fB, alpha * 0.35)),
        (1, skia.Color4f(col.fR, col.fG, col.fB, 0))]), blend=skia.BlendMode.kPlus))


def streak(canvas, x, y, length, thickness, col, alpha):
    """An anamorphic streak: a lens's horizontal flare through a bright point."""
    if alpha <= 0:
        return
    canvas.save()
    canvas.translate(x, y)
    canvas.scale(length, thickness)
    canvas.drawCircle(0, 0, 1, paint(shader=L.radial(0, 0, 1, [
        (0, skia.Color4f(col.fR, col.fG, col.fB, alpha)), (0.3, skia.Color4f(col.fR, col.fG, col.fB, alpha * 0.25)),
        (1, skia.Color4f(col.fR, col.fG, col.fB, 0))]), blend=skia.BlendMode.kPlus))
    canvas.restore()


def text(canvas, s, x, y, name, size, alpha=1.0, col='#ffffff', align='left', tracking=0.0):
    f = font(name, size)
    glyphs = f.textToGlyphs(s)
    widths = f.getWidths(glyphs)
    total = sum(widths) + tracking * size * (len(widths) - 1)
    if align == 'center':
        x -= total / 2
    elif align == 'right':
        x -= total
    p = paint(rgba(col, alpha))
    if tracking == 0:
        canvas.drawString(s, x, y, f, p)
    else:
        for ch, w in zip(s, widths):
            canvas.drawString(ch, x, y, f, p)
            x += w + tracking * size
    return total


# --- The logo (shots 1-4 and the end) -------------------------------------------------------

def frame_in_logo(cx, cy, s):
    """The whole frame, in the icon's units, with room to spare."""
    return skia.Rect(L.C - (cx + 50) / s, L.C - (cy + 50) / s, L.C + (RW - cx + 50) / s, L.C + (RH - cy + 50) / s)


def logo_matrix(canvas, cx, cy, s):
    canvas.translate(cx, cy)
    canvas.scale(s, s)
    canvas.translate(-L.C, -L.C)


def logo_state(t):
    """The logo's opening, turn and size at time t (frames): a lens closing down to the lemon, and
    later opening all the way."""
    st = {}
    close = smoother(progress(t, T.IRIS))
    # The blades stop at the lemon's opening with a small mechanical settle.
    if t > T.IRIS[1] - 5:
        x = (t - (T.IRIS[1] - 5)) / 6.0
        close += 0.022 * math.sin(math.pi * x) * math.exp(-x)
    st['rho'] = 392 - (392 - L.RHO_ICON) * close
    st['rot'] = -0.9 * (1 - close)
    st['lens'] = smooth(progress(t, T.LENS_IN))
    st['sea'] = smooth(progress(t, T.SEA))
    st['leaf'] = ease_out(progress(t, T.LEAF), 2)
    # Toward us out of the dark, then a slow push through the hold.
    st['scale'] = (1.42 + 0.36 * ease_out(progress(t, (T.LENS_IN[0], T.IRIS[1])), 2)
                   + 0.22 * smoother(progress(t, (T.IRIS[1] - 10, T.OPEN[0] + 12))))
    if t >= T.OPEN[0]:
        o = smoother(progress(t, T.OPEN))
        st['rho'] = L.RHO_ICON + (392 - L.RHO_ICON) * o
        st['rot'] = -0.9 * o
        st['scale'] *= 1 + 7.5 * ease_in(progress(t, T.THROUGH), 2.6)
    return st


def logo_light(t):
    """The light on the lens: where it is (degrees, clockwise from 3 o'clock) and how far it has
    come. It rises from below on the left to the upper left, where the icon's own glints have it."""
    run = smoother(progress(t, T.SHEEN))
    return 96 + 129 * run, run


# Dust in the light, out of focus: (x, y: of the frame; size; depth; brightness).
_dust = np.random.default_rng(11)
DUST = [(float(_dust.uniform(-0.1, 1.1)), float(_dust.uniform(-0.1, 1.1)), float(_dust.uniform(3, 15)),
         float(_dust.uniform(0.3, 1.6)), float(_dust.uniform(0.25, 1.0))) for _ in range(46)]


def draw_dust(canvas, t, amount, drift=(0.9, -0.35)):
    """Motes floating in the dark between us and the subject, the nearer the larger and softer."""
    if amount <= 0:
        return
    for x, y, r, depth, b in DUST:
        px = (x * RW + t * drift[0] * depth * 2.2) % (RW * 1.2) - RW * 0.1
        py = (y * RH + t * drift[1] * depth * 2.2 + 30 * math.sin(t * 0.03 + x * 40)) % (RH * 1.2) - RH * 0.1
        size = r * (0.6 + depth)
        a = amount * b * 0.16 / (0.6 + depth)
        canvas.drawCircle(px, py, size, paint(rgba('#ffe9c4', a), blur=size * 0.45, blend=skia.BlendMode.kPlus))


def draw_logo(canvas, t, scene=None):
    """Shots 1-4: the logo. A lens out of the dark, a light coming round it; it closes down to the
    lemon; the blue comes up, the leaf unfurls; then its aperture opens onto scene (a function
    drawing what lies behind)."""
    st = logo_state(t)
    g = L.geometry(st['rho'], st['rot'])
    cx, cy, s = RW / 2, RH / 2, st['scale']
    hole = scene is not None and t >= T.OPEN[0]
    phi, run = logo_light(t)
    if hole:
        scene(canvas)
    canvas.save()
    logo_matrix(canvas, cx, cy, s)
    # The icon's blue behind it, coming up out of the dark.
    if st['sea'] > 0:
        canvas.save()
        if hole:
            canvas.clipPath(L.opening(g), skia.ClipOp.kDifference, True)
        canvas.saveLayerAlpha(None, int(255 * st['sea']))
        L.sea(canvas, frame_in_logo(cx, cy, s))
        canvas.restore()
        canvas.restore()
    L.leaf(canvas, st['leaf'])
    canvas.saveLayerAlpha(None, int(255 * st['lens']))
    L.lemon(canvas, g, hole=hole)
    o = progress(t, T.OPEN)
    L.pupil(canvas, g, mat=1, hole=hole, glass=1 - smooth(o * 1.6), glints=1 - smooth(o * 2.5))
    # Wide open it is a lens: glass, a barrel behind it, the light in its elements. The view of it
    # straightens as it comes toward us, and its rings slide against one another.
    real = clamp((st['rho'] - 112) / 110) * (1 - smooth(o * 3))
    turn = 1 - ease_out(progress(t, (T.LENS_IN[0], T.SHEEN[1])), 2.2)
    power = 0.2 + 0.8 * smooth(run * 1.7) - 0.28 * smooth((run - 0.62) / 0.38)
    L.lens(canvas, g, real, phi, tilt=(-8.5 * turn, -5.0 * turn), power=power)
    # The white round the pupil comes with the blades (a lens has none).
    L.outline(canvas, g, clamp((360 - st['rho']) / 60))
    # In the dark the lemon is lit from where the light is; it comes up to itself as the blades close.
    up = smooth(progress(t, (T.IRIS[0] + 10, T.TING - 2)))
    if not hole:
        L.shade(canvas, phi, 0.86 * (1 - up), lit=62 + 80 * up)
    L.sheen(canvas, phi, math.sin(math.pi * min(run, 0.999)) ** 0.8 * (1 - 0.6 * up) + 0.0)
    # The lemon whole: a band of light crosses its face.
    across = progress(t, (T.TING - 6, T.TING + 20))
    L.gloss(canvas, ease_out(across, 1.6), math.sin(math.pi * across))
    canvas.restore()
    canvas.restore()
    # The light on the rind flares in our own lens, and there is dust in it.
    flare = math.sin(math.pi * min(run, 0.999)) ** 1.5 * st['lens'] * (1 - up)
    if flare > 0:
        fx = cx + s * 374 * math.cos(math.radians(phi))
        fy = cy + s * 374 * math.sin(math.radians(phi))
        glow(canvas, fx, fy, 520, rgba('#ffe9b0'), 0.30 * flare)
        streak(canvas, fx, fy, 1700, 30, rgba('#ffdf9a'), 0.30 * flare)
        streak(canvas, fx, fy, 620, 8, rgba('#ffffff'), 0.34 * flare)
    draw_dust(canvas, t, (0.25 + 0.75 * math.sin(math.pi * min(run, 0.999))) * st['lens'] * (1 - st['sea']))


# --- The phone ------------------------------------------------------------------------------------

SCREEN = (-220.0, -478.0, 220.0, 478.0)       # the display, in points, from its centre
DISPLAY_RADIUS = 62.33
BEZEL = 5.5
DEPTH = 46.0


def rotation(roll, yaw, pitch):
    r, y, p = (math.radians(v) for v in (roll, yaw, pitch))
    Rz = np.array([[math.cos(r), -math.sin(r), 0], [math.sin(r), math.cos(r), 0], [0, 0, 1]])
    Ry = np.array([[math.cos(y), 0, math.sin(y)], [0, 1, 0], [-math.sin(y), 0, math.cos(y)]])
    Rx = np.array([[1, 0, 0], [0, math.cos(p), -math.sin(p)], [0, math.sin(p), math.cos(p)]])
    return Ry @ Rx @ Rz


class Pose:
    """Where the phone is: what point of it (u, v: points from the display's centre) is framed
    where (dx, dy: render pixels from the frame's centre), how large (k: pixels to a point there),
    and how it is turned (roll: degrees clockwise, as it is held; yaw, pitch)."""

    def __init__(self, u=0.0, v=0.0, k=2.0, roll=0.0, yaw=0.0, pitch=0.0, dx=0.0, dy=0.0):
        self.u, self.v, self.k, self.roll, self.yaw, self.pitch, self.dx, self.dy = u, v, k, roll, yaw, pitch, dx, dy
        self.R = rotation(roll, yaw, pitch)
        z = FOCAL / k
        focus = self.R @ np.array([u, v, 0.0])
        self.P = np.array([0.0, 0.0, z]) - focus

    def project(self, pts):
        pts = np.asarray(pts, np.float64)
        if pts.shape[1] == 2:
            pts = np.hstack([pts, np.zeros((len(pts), 1))])
        X = pts @ self.R.T + self.P
        return np.stack([RW / 2 + self.dx + FOCAL * X[:, 0] / X[:, 2], RH / 2 + self.dy + FOCAL * X[:, 1] / X[:, 2]], 1)

    def matrix(self, src, local, w=0.0):
        """The perspective map from a rectangle `src` (x0, y0, x1, y1, in some image's pixels) to the
        phone's plane at depth w where it covers `local` (in points)."""
        x0, y0, x1, y1 = local
        dst = self.project([(x0, y0, w), (x1, y0, w), (x1, y1, w), (x0, y1, w)])
        sx0, sy0, sx1, sy1 = src
        m = skia.Matrix()
        m.setPolyToPoly([skia.Point(sx0, sy0), skia.Point(sx1, sy0), skia.Point(sx1, sy1), skia.Point(sx0, sy1)],
                        [skia.Point(*p) for p in dst])
        return m

    def plane(self, w=0.0):
        """Points on the phone (u, v) to the frame."""
        return self.matrix((-100, -100, 100, 100), (-100, -100, 100, 100), w)


def lerp(a, b, t):
    return a + (b - a) * t


def blend_pose(a, b, t):
    keys = ('u', 'v', 'k', 'roll', 'yaw', 'pitch', 'dx', 'dy')
    vals = {}
    for key in keys:
        if key == 'k':
            vals[key] = math.exp(lerp(math.log(getattr(a, key)), math.log(getattr(b, key)), t))
        else:
            vals[key] = lerp(getattr(a, key), getattr(b, key), t)
    return Pose(**vals)


# Framings. The viewfinder, in points from the display's centre, is at (0, -62.67); held sideways
# (roll -90), it is 586.67 points across and fills the frame at k 6.6.
VIEWFINDER = Pose(u=0, v=-62.67, k=7.2, roll=-90, yaw=0, pitch=0)
# The phone is tilted back from us more than it is turned, so what is in focus is a band across
# it, a line of words sharp from end to end, and it softens above and below.
CAMERA_WIDE = Pose(u=0, v=-20, k=2.55, roll=-90, yaw=-5, pitch=-8, dx=0, dy=60)
CAMERA_HOLD = Pose(u=0, v=-10, k=2.68, roll=-90, yaw=-2.5, pitch=-5.5, dx=0, dy=60)
UPRIGHT = Pose(u=0, v=0, k=1.98, roll=0, yaw=5, pitch=-9, dx=330, dy=0)
COMPOSER = Pose(u=0, v=424, k=4.1, roll=0, yaw=5, pitch=-15, dx=520, dy=400)
COMPOSER_IN = Pose(u=0, v=424, k=4.6, roll=0, yaw=4, pitch=-13, dx=540, dy=430)
WORK = Pose(u=0, v=110, k=4.25, roll=0, yaw=3.5, pitch=-11, dx=170, dy=0)
WORK_IN = Pose(u=0, v=150, k=4.6, roll=0, yaw=2.5, pitch=-9, dx=150, dy=0)
DONE_CARD = Pose(u=0, v=197.33, k=5.0, roll=0, yaw=1.5, pitch=-5, dx=60, dy=0)
CARD_FULL = Pose(u=0, v=197.33, k=RW / 408 * 1.0, roll=0, yaw=0, pitch=0, dx=0, dy=0)


def phone_pose(t):
    if t < T.PULLBACK[0]:
        # Through the aperture: coming up to the viewfinder.
        p = smooth(progress(t, (T.OPEN[0], T.PULLBACK[0])))
        far = Pose(u=0, v=-62.67, k=6.75, roll=-90)
        return blend_pose(far, VIEWFINDER, p)
    if t < T.PULLBACK[1]:
        p = 1 - (1 - progress(t, T.PULLBACK)) ** 3.2
        return blend_pose(VIEWFINDER, CAMERA_WIDE, p)
    if t < T.TURN[0]:
        p = smooth(progress(t, (T.PULLBACK[1], T.TURN[0])))
        pose = blend_pose(CAMERA_WIDE, CAMERA_HOLD, p)
        # The press felt: the frame nudges in for an instant.
        if t >= T.PRESS:
            kick = math.exp(-(t - T.PRESS) / 2.5) * min(1, (t - T.PRESS) / 1.0)
            pose = Pose(pose.u, pose.v, pose.k * (1 + 0.025 * kick), pose.roll, pose.yaw, pose.pitch, pose.dx, pose.dy + 6 * kick)
        return pose
    if t < T.FOCUS:
        p = smoother(progress(t, (T.TURN[0], T.TURN[1] + 6)))
        pose = blend_pose(CAMERA_HOLD, UPRIGHT, p)
        q = smooth(progress(t, (T.TURN[1] + 6, T.FOCUS)))
        return blend_pose(pose, UPRIGHT, q)
    if t < T.SEND:
        p = smoother(progress(t, (T.FOCUS - 8, T.TYPING[0])))
        pose = blend_pose(UPRIGHT, COMPOSER, p)
        q = smooth(progress(t, (T.TYPING[0], T.SEND)))
        return blend_pose(pose, COMPOSER_IN, q)
    if t < T.DONE:
        p = smoother(progress(t, (T.SEND, T.TURN_STARTS + 14)))
        pose = blend_pose(COMPOSER_IN, WORK, p)
        q = smooth(progress(t, (T.TURN_STARTS + 14, T.DONE)))
        return blend_pose(pose, WORK_IN, q)
    if t < T.REVEAL[0]:
        p = smoother(progress(t, (T.DONE, T.REVEAL[0])))
        return blend_pose(WORK_IN, DONE_CARD, p)
    p = ease_in(progress(t, T.REVEAL), 1.8)
    p = smoother(progress(t, T.REVEAL)) * 0.35 + p * 0.65
    return blend_pose(DONE_CARD, CARD_FULL, p)


def phone_sheen(t):
    """How much the phone is turning: the light on its glass shows while it does."""
    p0, p1 = phone_pose(t - 1), phone_pose(t + 1)
    turn = abs(p1.yaw - p0.yaw) + abs(p1.pitch - p0.pitch) + 0.25 * abs(p1.roll - p0.roll)
    return clamp(turn / 3.0)


def phone_travel(t):
    """How far the phone moves across the frame while the shutter is open (render pixels)."""
    x0, y0, x1, y1 = SCREEN
    pts = [(x, y) for x in (x0, 0, x1) for y in (y0, 0, y1)]
    p0, p1 = phone_pose(t - 0.25), phone_pose(t + 0.25)
    a, b = p0.project(pts), p1.project(pts)
    inside = (np.abs(a - np.array([RW / 2, RH / 2])) < np.array([RW * 0.75, RH * 0.75])).all(1)
    move = np.hypot(*(b - a).T)
    return float(move[inside].max()) if inside.any() else 0.0


def phone_dof(t):
    """How shallow the focus is (render pixels of blur to a point of depth): a little on the camera,
    more close up on the conversation, none once the photo fills the frame, and none while the
    phone moves fast (its motion blurs it then)."""
    cam = 0.07 * smooth(progress(t, (T.PULLBACK[0] + 6, T.PULLBACK[1])))
    close = (0.15 - 0.06 * smooth(progress(t, (T.SEND, T.TURN_STARTS + 14)))) * smooth(progress(t, (T.TURN[0], T.TURN[1])))
    still = 1 - smooth(progress(phone_travel(round(t)), (18, 70)))
    return max(cam, close) * (1 - smooth(progress(t, (T.REVEAL[0], T.REVEAL[1] - 8)))) * still


def screen_names(f):
    return ui_frames()[int(round(min(max(f, 0), T.FRAMES - 1)))]


def draw_screen_content(canvas, pose, f):
    """The display's picture, in the phone's plane (the canvas is in render pixels)."""
    names = screen_names(f)
    tex_rect = (0, 0, 440 * UI_SCALE, 956 * UI_SCALE)
    if not names:
        return
    if len(names) == 1:
        name, scale = names[0], UI_SCALE
        # Close up, the last screen comes from its recording at 8 pixels a point.
        if pose.k > 4.2 and os.path.exists(os.path.join(BUILD, 'ui', name + '@8.png')):
            name, scale = name + '@8', 8
        canvas.save()
        canvas.concat(pose.matrix((0, 0, 440 * scale, 956 * scale), SCREEN))
        canvas.drawImage(screen(name), 0, 0, SAMPLING)
        canvas.restore()
        return
    # The shot opening into its conversation: the conversation grows from the shot beside the shutter.
    cam, thread = names
    p = clamp(T.spring(T.seconds(f - T.ZOOM[0]), 0.5, 0.92), 0, 1)
    canvas.save()
    canvas.concat(pose.matrix(tex_rect, SCREEN))
    canvas.drawImage(screen(cam), 0, 0, SAMPLING)
    canvas.drawRect(skia.Rect(0, 0, 440 * UI_SCALE, 956 * UI_SCALE), paint(rgba('#000000', 0.7 * smooth(p * 1.4))))
    s = UI_SCALE
    x0, y0, x1, y1 = lerp(32, 0, p), lerp(809.33, 0, p), lerp(88, 440, p), lerp(865.33, 956, p)
    clip = continuous(x0 * s, y0 * s, x1 * s, y1 * s, lerp(12, DISPLAY_RADIUS, p) * s)
    canvas.clipPath(clip, doAntiAlias=True)
    # The shot itself, filling the frame as it grows, gives way to the screen of its conversation.
    ph = photo('original')
    fill = max((x1 - x0) / ph.width(), (y1 - y0) / ph.height()) * s
    canvas.save()
    canvas.translate((x0 + x1) / 2 * s, (y0 + y1) / 2 * s)
    canvas.scale(fill, fill)
    canvas.drawImage(ph, -ph.width() / 2, -ph.height() / 2, SAMPLING)
    canvas.restore()
    canvas.save()
    sx, sy = (x1 - x0) / 440, (y1 - y0) / 956
    canvas.translate(x0 * s, y0 * s)
    canvas.scale(sx, sy)
    canvas.drawImage(screen(thread), 0, 0, SAMPLING, paint(rgba('#ffffff', smooth(p * 1.8))))
    canvas.restore()
    canvas.restore()


def draw_card_photo(canvas, pose, f, which='cinematic'):
    """Up close, the card's picture from the photo itself (the screen is recorded at 4 pixels a point)."""
    ph = photo(which)
    local = (16 - 220, 539 - 478, 424 - 220, 539 + 272.67 - 478)
    canvas.save()
    canvas.concat(pose.plane())
    canvas.clipPath(continuous(*local, 18), doAntiAlias=True)
    canvas.restore()
    base = canvas.getTotalMatrix()
    canvas.save()
    canvas.concat(pose.plane())
    canvas.clipPath(continuous(*local, 18), doAntiAlias=True)
    canvas.setMatrix(base)
    canvas.concat(pose.matrix((0, 0, ph.width(), ph.height()), local))
    canvas.drawImage(ph, 0, 0, SAMPLING)
    canvas.restore()


# Where the screen is touched: (frame, (u, v) on the display, frames held).
TOUCHES = ((T.PRESS, (0.0, 359.33), 4), (T.FOCUS, (-30.0, 415.0), 2), (T.SEND, (187.9, 415.1), 2))


def draw_touches(canvas, pose, t):
    """A fingertip on the glass: a soft disc that lands, presses, and leaves a ring behind it."""
    for at, (u, v), hold in TOUCHES:
        d = t - at
        if not (-6 <= d <= hold + 14):
            continue
        land = smooth(progress(d, (-6, -1)))
        lift = smooth(progress(d, (hold, hold + 8)))
        alpha = land * (1 - lift)
        r = 22 * (1.35 - 0.35 * smooth(progress(d, (-4, 0)))) * (1 + 0.12 * lift)
        canvas.save()
        canvas.concat(pose.plane())
        if alpha > 0:
            canvas.drawCircle(u, v, r, paint(rgba('#ffffff', 0.26 * alpha), blur=1.2))
            canvas.drawCircle(u, v, r, paint(rgba('#ffffff', 0.5 * alpha), stroke=1.1))
        if d >= 0:
            out = progress(d, (0, hold + 14))
            canvas.drawCircle(u, v, r + 30 * ease_out(out, 2.2), paint(rgba('#ffffff', 0.32 * (1 - out) ** 1.5), stroke=1.3))
        canvas.restore()


BAND_STEPS = 14


def draw_phone_body(canvas, pose, f, warm=0.0, card=None, sheen=0.0, t=None):
    """The phone itself: a metal band, black glass, the display in it, and the light on them."""
    x0, y0, x1, y1 = SCREEN
    slab = (x0 - BEZEL, y0 - BEZEL, x1 + BEZEL, y1 + BEZEL)
    R = DISPLAY_RADIUS + BEZEL
    path = continuous(*slab, R)
    ctm = canvas.getTotalMatrix()
    # The band round it, from the back forward: dark metal with a line of light along its middle,
    # warm from the side the sun is on, cold from the other.
    key = L.mix(rgba('#cfd6df'), rgba('#ffc078'), warm)
    fill = L.mix(rgba('#7f8fa8'), rgba('#c98a52'), warm * 0.6)
    for i in range(BAND_STEPS + 1):
        w = DEPTH * (1 - i / BAND_STEPS)
        x = i / BAND_STEPS
        spec = math.exp(-((x - 0.42) / 0.16) ** 2)              # the highlight along the band
        edge = 0.55 + 0.45 * math.sin(math.pi * x) ** 0.5         # darker toward its two edges
        base = L.mix(rgba('#0c0d10'), rgba('#2a2d33'), edge)
        canvas.save()
        canvas.concat(pose.plane(w))
        canvas.drawPath(path, paint(shader=L.linear((slab[0], slab[1] * 0.3), (slab[2], -slab[1] * 0.3), [
            (0, L.mix(base, key, 0.8 * spec + 0.14)), (0.22, L.mix(base, key, 0.12 * spec)),
            (0.78, L.mix(base, fill, 0.14 * spec)), (1, L.mix(base, fill, 0.7 * spec + 0.12))])))
        canvas.restore()
    # The front: black glass, the display in it.
    canvas.save()
    canvas.concat(pose.plane())
    canvas.drawPath(path, paint(rgba('#020203')))
    canvas.save()
    canvas.clipPath(continuous(*SCREEN, DISPLAY_RADIUS), doAntiAlias=True)
    canvas.setMatrix(ctm)
    draw_screen_content(canvas, pose, f)
    canvas.restore()
    if card:
        canvas.save()
        canvas.setMatrix(ctm)
        draw_card_photo(canvas, pose, f, card)
        canvas.restore()
    if t is not None:
        canvas.save()
        canvas.setMatrix(ctm)
        draw_touches(canvas, pose, t)
        canvas.restore()
    # The glass: a window's soft light lying across it, sliding as the phone turns; stronger while
    # it moves, almost gone when it is being read.
    canvas.save()
    canvas.clipPath(path, doAntiAlias=True)
    shift = pose.yaw * 16 + pose.roll * 2.5 + pose.pitch * 6
    a = 0.035 + 0.11 * sheen
    for off, width, level in ((0.0, 1.0, 1.0), (0.36, 0.45, 0.55)):
        c = 0.47 + off
        canvas.drawPath(path, paint(shader=L.linear((-560 + shift, -760), (560 + shift, 800), [
            (0, rgba('#ffffff', 0)), (max(c - 0.10 * width, 0), rgba('#ffffff', 0)), (min(c, 1), rgba('#eaf2ff', a * level)),
            (min(c + 0.13 * width, 1), rgba('#ffffff', 0)), (1, rgba('#ffffff', 0))]), blend=skia.BlendMode.kPlus))
    canvas.restore()
    # The polished edge of the glass, where the light catches it: the key along one side, a cold
    # kicker along the other.
    canvas.drawPath(path, paint(shader=L.linear((slab[0], slab[1] * 0.3), (slab[2], -slab[1] * 0.3), [
        (0, L.mix(rgba('#ffffff', 0.85), rgba('#ffd09a', 0.9), warm)), (0.10, rgba('#ffffff', 0.16)), (0.5, rgba('#ffffff', 0.05)),
        (0.9, rgba('#9fb6ff', 0.14)), (1, L.mix(rgba('#b9ccff', 0.7), rgba('#ffa868', 0.6), warm))]), stroke=1.5))
    canvas.restore()


def phone_bounds(pose, pad):
    x0, y0, x1, y1 = SCREEN
    pts = [(x, y, w) for x in (x0 - BEZEL, x1 + BEZEL) for y in (y0 - BEZEL, y1 + BEZEL) for w in (0.0, DEPTH)]
    q = pose.project(pts)
    return skia.Rect(max(float(q[:, 0].min()) - pad, 0), max(float(q[:, 1].min()) - pad, 0),
                     min(float(q[:, 0].max()) + pad, RW), min(float(q[:, 1].max()) + pad, RH))


FAR_BLUR = 10.0        # the most a part of the phone is out of focus: sigma, in render pixels
SMOOTH = skia.SamplingOptions(skia.FilterMode.kLinear)


@functools.lru_cache(maxsize=None)
def small_surface(div):
    info = skia.ImageInfo.Make(RW // div, RH // div, skia.ColorType.kRGBA_F16_ColorType, skia.AlphaType.kPremul_AlphaType,
                               skia.ColorSpace.MakeSRGB())
    return skia.Surface.MakeRaster(info)


def draw_phone(canvas, pose, f, warm=0.0, card=None, sheen=0.0, dof=0.0, t=None):
    """The phone, seen through a lens with a shallow depth of field: sharp where the pose frames
    it (u, v), softer the nearer or further a part of it lies (dof: render pixels of blur to a
    point of depth). Three drawings of it, sharp, soft and softer (the soft ones made small, which
    is most of their blur), each kept where its distance from the line of focus calls for it."""
    a, b = float(pose.R[2, 0]), float(pose.R[2, 1])       # depth, per point across and down the phone
    slope = math.hypot(a, b)
    s2 = FAR_BLUR / (dof * slope) if dof * slope > 1e-6 else 1e9   # points from the line of focus to the far blur
    s1 = s2 / 2.6
    if s1 > 1400:                                          # all of it in focus
        draw_phone_body(canvas, pose, f, warm, card, sheen, t)
        return
    n = (a / slope, b / slope)
    p0 = (pose.u - n[0] * s2, pose.v - n[1] * s2)
    p1 = (pose.u + n[0] * s2, pose.v + n[1] * s2)
    k = s1 / (2 * s2)
    stops = (0, 0.5 - k, 0.5, 0.5 + k, 1)

    def keep(c, alphas):
        c.save()
        c.concat(pose.plane())
        c.drawPaint(paint(shader=L.linear(p0, p1, [(p, rgba('#000000', v)) for p, v in zip(stops, alphas)]), blend=skia.BlendMode.kDstIn))
        c.restore()

    bounds = phone_bounds(pose, FAR_BLUR * 3)
    if bounds.isEmpty():
        return
    soft = []
    for div, sigma, alphas in ((4, FAR_BLUR / 2.6, (0, 1, 0, 1, 0)), (8, FAR_BLUR, (1, 0, 0, 0, 1))):
        c = small_surface(div).getCanvas()
        c.clear(skia.Color4f(0, 0, 0, 0))
        c.save()
        c.scale(1 / div, 1 / div)
        c.saveLayer(None, skia.Paint(ImageFilter=skia.ImageFilters.Blur(sigma, sigma)))
        draw_phone_body(c, pose, f, warm, card, sheen, t)
        keep(c, alphas)
        c.restore()
        c.restore()
        soft.append((div, small_surface(div).makeImageSnapshot()))
    canvas.saveLayer(bounds, None)
    draw_phone_body(canvas, pose, f, warm, card, sheen, t)
    keep(canvas, (0, 0, 1, 0, 0))
    for div, img in soft:
        canvas.save()
        canvas.scale(div, div)
        canvas.drawImage(img, 0, 0, SMOOTH, skia.Paint(BlendMode=skia.BlendMode.kPlus))
        canvas.restore()
    canvas.restore()


# --- Behind the phone -----------------------------------------------------------------------------

def draw_world(canvas, pose, amount=1.0):
    """The mountains behind the phone, far and soft: they move with it only a little."""
    if amount <= 0:
        return
    img = world()
    k0 = CAMERA_WIDE.k
    s = 4.9 * (pose.k / k0) ** 0.22
    cx = RW / 2 + (pose.dx * 0.25) + pose.yaw * 9
    cy = RH / 2 - 120 + pose.dy * 0.25 + pose.pitch * 9
    canvas.save()
    canvas.translate(cx, cy)
    canvas.scale(s, s)
    canvas.drawImage(img, -img.width() / 2, -img.height() / 2, SAMPLING, paint(rgba('#ffffff', amount)))
    canvas.restore()


# Bokeh in the dark behind the phone: octagons, the aperture's shape. A few large and faint, more
# small and bright, each at its own distance.
_rng = np.random.default_rng(7)
BOKEH = [(float(_rng.uniform(-0.2, 1.2)), float(_rng.uniform(-0.1, 1.1)), float(_rng.uniform(60, 260)),
          ['#e3a857', '#7fe0d2', '#5aa0ff', '#ffd27a'][int(_rng.integers(0, 4))], float(_rng.uniform(0.025, 0.09)),
          float(_rng.uniform(-1, 1))) for _ in range(22)]
BOKEH += [(float(_rng.uniform(-0.2, 1.2)), float(_rng.uniform(-0.1, 1.1)), float(_rng.uniform(14, 46)),
           ['#ffcf8a', '#9fd6ff', '#ffe2b0', '#7fe0d2'][int(_rng.integers(0, 4))], float(_rng.uniform(0.10, 0.30)),
           float(_rng.uniform(-0.6, 1.8))) for _ in range(26)]


def octagon_path(px, py, r):
    p = skia.Path()
    for i in range(8):
        ang = math.radians(22.5 + 45 * i)
        (p.moveTo if i == 0 else p.lineTo)(px + r * math.cos(ang), py + r * math.sin(ang))
    p.close()
    return p


def draw_studio(canvas, t, pose, amount=1.0):
    """The dark the phone is in: a deep blue, a warm light low on the left and a cold one behind
    the phone that lifts its edges out of it, and points of light far out of focus."""
    if amount <= 0:
        return
    canvas.save()
    canvas.scale(RW / 1024, RH / 1024 * 1.0)
    stops = [(0, rgba('#14294a', amount)), (0.55, rgba('#080f1e', amount)), (1, rgba('#020409', amount))]
    canvas.drawRect(skia.Rect(0, 0, 1024, 1024), paint(shader=L.radial(0.62 * 1024, 0.42 * 1024, 0.85 * 1024, stops)))
    canvas.restore()
    glow(canvas, RW * 0.04, RH * 1.02, RW * 0.42, rgba('#e39a4d'), 0.16 * amount)
    drift = t * 0.6
    for x, y, r, col, a, depth in BOKEH:
        px = x * RW + drift * (1 + depth) - (pose.dx * 0.15 + pose.yaw * 6) * (1 + depth)
        py = y * RH - (pose.dy * 0.1 + pose.pitch * 4) * (1 + depth)
        tw = 0.75 + 0.25 * math.sin(t * 0.11 + x * 50 + y * 31)
        shape = octagon_path(px, py, r)
        canvas.drawPath(shape, paint(rgba(col, a * amount * tw * (0.6 if r < 50 else 1.0)), blur=max(r * 0.08, 4.0), blend=skia.BlendMode.kPlus))
    # The light behind the phone.
    x0, y0, x1, y1 = SCREEN
    canvas.save()
    canvas.concat(pose.plane(DEPTH + 60))
    halo = continuous(x0 - 26, y0 - 26, x1 + 26, y1 + 26, DISPLAY_RADIUS + 26)
    canvas.drawPath(halo, paint(shader=L.linear((x0, 0), (x1, 0), [
        (0, rgba('#ffb877', 0.30 * amount)), (0.45, rgba('#7f9fe0', 0.22 * amount)), (1, rgba('#86b4ff', 0.36 * amount))]),
        blur=34, blend=skia.BlendMode.kPlus))
    canvas.restore()


# --- The film -------------------------------------------------------------------------------------

def rise_text(canvas, s, x, y, name, size, t, start, by='word', stagger=3.0, dur=15.0, alpha=1.0, align='left', tracking=0.0,
              col='#ffffff'):
    """Words (or letters) rising into place from behind their own line, one after another."""
    f = font(name, size)
    units = s.split(' ') if by == 'word' else list(s)
    space = f.measureText(' ') + tracking * size
    widths = []
    for u in units:
        ws = f.getWidths(f.textToGlyphs(u))
        widths.append(sum(ws) + tracking * size * max(len(ws) - 1, 0))
    gap = space if by == 'word' else tracking * size
    total = sum(widths) + gap * (len(units) - 1)
    if align == 'center':
        x -= total / 2
    elif align == 'right':
        x -= total
    canvas.save()
    canvas.clipRect(skia.Rect(x - size, y - size * 1.05, x + total + size, y + size * 0.30))
    for i, (u, w) in enumerate(zip(units, widths)):
        p = ease_out(progress(t, (start + i * stagger, start + i * stagger + dur)), 4)
        if p > 0:
            text(canvas, u, x, y + size * 1.2 * (1 - p), name, size, alpha * min(1.0, p * 3), col=col, tracking=tracking)
        x += w + gap
    canvas.restore()
    return total


def draw_super(canvas, s, t, span, x, y, size=132):
    a, b = span
    if not (a <= t <= b + 1):
        return
    out = smooth(progress(t, (b - 10, b)))
    canvas.save()
    canvas.translate(0, -18 * out)
    rise_text(canvas, s, x, y, 'InterDisplay-Bold', size, t, a, alpha=1 - out, tracking=-0.02)
    canvas.restore()


def draw_legal(canvas, t):
    a, b = T.LEGAL_SPAN
    alpha = smooth(progress(t, (a + 16, a + 30))) * (1 - smooth(progress(t, (b - 12, b))))
    if alpha > 0:
        for i, line in enumerate(T.LEGAL_LINES):
            text(canvas, line, 240, RH - 192 + 64 * i, 'Inter-Medium', 50, 0.72 * alpha)


def draw_reveal(canvas, t):
    """Shot 9, the photo filling the frame as it is now. A line crosses it from the right and leaves
    it as it was; a moment on that; then the line crosses back, slowly, and leaves it as it is now.
    As it is now is always on the left, as it was on the right, and each is named in its corner."""
    after_img, before_img = photo('cinematic'), photo('original')
    pw, ph = after_img.width(), after_img.height()
    s = RW / pw
    drift = 1 + 0.04 * progress(t, (T.REVEAL[1], T.END[0] + 10))
    b = smoother(progress(t, T.TO_BEFORE))      # as it was, spreading from the right
    a = smoother(progress(t, T.TO_AFTER))       # then as it is now, spreading from the left
    x = pw * a if a > 0 else pw * (1 - b)       # where the line is: after on its left, before on its right
    canvas.save()
    canvas.translate(RW / 2, RH / 2 + pose_card_offset())
    canvas.scale(s * drift, s * drift)
    canvas.translate(-pw / 2, -ph / 2)
    canvas.drawImage(before_img, 0, 0, SAMPLING)
    if x > 0:
        canvas.save()
        canvas.clipRect(skia.Rect(0, 0, x, ph))
        canvas.drawImage(after_img, 0, 0, SAMPLING)
        canvas.restore()
    if 0 < x < pw:
        canvas.drawLine(x, 0, x, ph, paint(rgba('#ffffff', 0.9), stroke=2.4 / (s * drift)))
        canvas.drawLine(x, 0, x, ph, paint(rgba('#ffe7b8', 0.35), stroke=18 / (s * drift), blur=8 / (s * drift)))
    canvas.restore()
    # The names stay put in their corners, each shown while its side holds the corner.
    frac = x / pw
    y = RH - 150
    shown = smooth(progress(t, (T.TO_BEFORE[0] + 4, T.TO_BEFORE[1] + 4)))
    before = shown * (1 - smooth(progress(frac, (0.72, 0.84))))
    after = smooth(progress(t, (T.TO_AFTER[0] + 2, T.TO_AFTER[1]))) * smooth(progress(frac, (0.16, 0.28)))
    gone = 1 - smooth(progress(t, (T.CLOSE[0], T.CLOSE[0] + 8)))
    text(canvas, 'AFTER', 240, y, 'Inter-SemiBold', 50, 0.9 * after * gone, tracking=0.14)
    text(canvas, 'BEFORE', RW - 240, y, 'Inter-SemiBold', 50, 0.9 * before * gone, align='right', tracking=0.14)


def pose_card_offset():
    return 0.0


def draw_end(canvas, t):
    """Shot 10: the iris closes over the photo into the lemon; the name and the line."""
    c = smoother(progress(t, T.CLOSE))
    rho = 392 - (392 - 96) * c
    g = L.geometry(rho, -0.9 + 0.9 * c)
    settle = smoother(progress(t, (T.CLOSE[1] - 6, T.CLOSE[1] + 14)))
    s = lerp(2.4 * 9, 2.32, ease_out(progress(t, T.CLOSE), 2.4))
    s = lerp(s, 1.15, settle)
    cy = lerp(RH / 2, 720, settle)
    cx = RW / 2

    def behind(cv):
        draw_reveal(cv, t)

    behind(canvas)
    # Everything but the opening is the icon's world.
    canvas.save()
    logo_matrix(canvas, cx, cy, s)
    hole = L.opening(g)
    canvas.save()
    canvas.clipPath(hole, skia.ClipOp.kDifference, True)
    L.sea(canvas, frame_in_logo(cx, cy, s))
    canvas.restore()
    L.leaf(canvas, ease_out(progress(t, (T.CLOSE[1] - 6, T.CLOSE[1] + 18)), 2))
    L.lemon(canvas, g, hole=True)
    glass = smooth(progress(t, (T.CLOSE[1] - 10, T.CLOSE[1] + 4)))
    L.pupil(canvas, g, mat=1, glass=glass, glints=glass)
    L.outline(canvas, g)
    canvas.restore()
    # Light crosses the lemon as it lands.
    across = progress(t, (T.CLOSE[1] - 2, T.CLOSE[1] + 26))
    if 0 < across < 1:
        canvas.save()
        logo_matrix(canvas, cx, cy, s)
        L.gloss(canvas, ease_out(across, 1.6), math.sin(math.pi * across))
        canvas.restore()
    # Oscuru, and the line.
    rise_text(canvas, 'Oscuru', RW / 2, 1428, 'InterDisplay-Bold', 212, t, T.WORDMARK, by='letter', stagger=1.4, dur=16,
              align='center', tracking=-0.022)
    rise_text(canvas, 'Shoot RAW. Say the rest.', RW / 2, 1590, 'InterDisplay-Medium', 84, t, T.TAGLINE, stagger=1.6, dur=13,
              alpha=0.9, align='center', tracking=-0.005)
    # (The App Store badge goes under the line, at the bottom of the frame: see README.)


def draw(canvas, t, f):
    """Frame f, at time t (frames; t differs from f for the shutter's samples)."""
    canvas.clear(skia.Color4f(0, 0, 0, 1))
    if t < T.OPEN[0]:
        draw_logo(canvas, t)
        return
    if t < T.PULLBACK[0]:
        pose = phone_pose(t)

        def scene(c):
            draw_world(c, pose)
            draw_phone(c, pose, f, warm=0.6, dof=phone_dof(t))

        draw_logo(canvas, t, scene=scene)
        return
    if t < T.REVEAL[1]:
        pose = phone_pose(t)
        studio = smooth(progress(t, (T.TURN[0], T.TURN[1] + 4)))
        draw_world(canvas, pose, 1 - studio)
        draw_studio(canvas, t, pose, studio)
        card = 'cinematic' if t >= T.DONE + 6 and pose.k > 3.9 else None
        draw_phone(canvas, pose, f, warm=0.6 * (1 - studio), card=card, sheen=phone_sheen(t), dof=phone_dof(t), t=t)
        if t >= T.REVEAL[1] - 3:
            a = smooth(progress(t, (T.REVEAL[1] - 3, T.REVEAL[1])))
            canvas.saveLayerAlpha(None, int(255 * a))
            draw_reveal(canvas, t)
            canvas.restore()
        draw_super(canvas, 'Shoot RAW.', t, T.SUPER_SHOOT, 240, 340)
        draw_super(canvas, 'Say the rest.', t, T.SUPER_SAY, 240, 340)
        draw_legal(canvas, t)
        return
    if t < T.END[0]:
        draw_reveal(canvas, t)
        draw_legal(canvas, t)
        return
    draw_end(canvas, t)


# --- The look -------------------------------------------------------------------------------------

def to_linear(x):
    return np.where(x <= 0.04045, x / 12.92, ((x + 0.055) / 1.055) ** 2.4)


def to_srgb(x):
    x = np.clip(x, 0, None)
    return np.where(x <= 0.0031308, 12.92 * x, 1.055 * np.power(x, 1 / 2.4) - 0.055)


def finish(lin, f):
    """Bloom, halation, vignette and grain, on a linear frame at the film's size."""
    lum = lin @ np.array([0.2126, 0.7152, 0.0722], np.float32)
    bright = lin * (np.clip((lum - 0.72) / 0.6, 0, 1) ** 2)[..., None]
    bloom = np.zeros_like(lin)
    small = bright
    for i, wgt in enumerate((0.5, 0.3, 0.2)):
        small = cv2.resize(small, (small.shape[1] // 2, small.shape[0] // 2), interpolation=cv2.INTER_AREA)
        blurred = cv2.GaussianBlur(small, (0, 0), 3 + 3 * i)
        bloom += wgt * cv2.resize(blurred, (W, H), interpolation=cv2.INTER_LINEAR)
    out = lin + 0.22 * bloom
    # The lens is anamorphic: its brightest points draw out sideways, a little blue.
    tiny = cv2.resize(bright, (W // 4, H // 4), interpolation=cv2.INTER_AREA)
    streak = cv2.resize(cv2.GaussianBlur(tiny, (0, 0), sigmaX=42, sigmaY=1.2), (W, H), interpolation=cv2.INTER_LINEAR)
    out += streak * np.array([0.045, 0.065, 0.11], np.float32)
    # Halation: the film's red glow round bright edges.
    hal = cv2.GaussianBlur(bright[..., 0], (0, 0), 5)
    out[..., 0] += 0.05 * hal
    out[..., 1] += 0.012 * hal
    # Vignette.
    yy, xx = _vignette()
    out *= (1 - 0.2 * (xx * xx + yy * yy) ** 1.3)[..., None]
    # And it fringes colour toward its edges, by half a pixel at the corners.
    for ch, k in ((0, 1.0006), (2, 0.9994)):
        m = np.array([[k, 0, (1 - k) * W / 2], [0, k, (1 - k) * H / 2]], np.float32)
        out[..., ch] = cv2.warpAffine(out[..., ch], m, (W, H), flags=cv2.INTER_LINEAR, borderMode=cv2.BORDER_REPLICATE)
    srgb = to_srgb(out)
    # Grain: finer in the light, a little stronger in the shadows.
    rng = np.random.default_rng(1000 + f)
    g = rng.standard_normal((H, W)).astype(np.float32)
    g = cv2.GaussianBlur(g, (0, 0), 0.6)
    amount = 0.010 + 0.012 * (1 - np.clip(srgb.mean(-1), 0, 1))
    srgb = srgb + (g * amount)[..., None]
    return np.clip(srgb, 0, 1)


@functools.lru_cache(maxsize=1)
def _vignette():
    yy, xx = np.mgrid[0:H, 0:W].astype(np.float32)
    return (yy - H / 2) / (H / 2), (xx - W / 2) / (W / 2) * 0.9


def samples(f):
    """How many times frame f is drawn across its shutter (180 degrees): enough that what moves
    fastest moves only a few pixels from one drawing to the next."""
    fast = [(T.IRIS[0], T.IRIS[1] + 4, 4), (T.OPEN[0], T.PULLBACK[0], 12), (T.TO_BEFORE[0], T.TO_BEFORE[1], 24),
            (T.TO_AFTER[0], T.TO_AFTER[1], 14), (T.CLOSE[0], T.CLOSE[1] + 6, 10)]
    n = 1
    for a, b, k in fast:
        if a <= f <= b:
            n = k
    if T.PULLBACK[0] <= f <= T.REVEAL[1]:
        n = max(n, int(min(math.ceil(phone_travel(f) / 3.5), 48)))
        if T.PRESS - 1 <= f <= T.PRESS + 6:
            n = max(n, 3)
    return max(n, 1)


def render(f, n=None):
    n = n or samples(f)
    acc = np.zeros((H, W, 3), np.float32)
    info = skia.ImageInfo.Make(RW, RH, skia.ColorType.kRGBA_F16_ColorType, skia.AlphaType.kPremul_AlphaType,
                               skia.ColorSpace.MakeSRGB())
    surface = skia.Surface.MakeRaster(info)
    for j in range(n):
        t = f + ((j + 0.5) / n - 0.5) * 0.5 if n > 1 else float(f)
        draw(surface.getCanvas(), t, f)
        arr = surface.makeImageSnapshot().toarray(colorType=skia.ColorType.kRGBA_F32_ColorType)[..., :3]
        lin = to_linear(np.clip(arr, 0, 1).astype(np.float32))
        acc += cv2.resize(lin, (W, H), interpolation=cv2.INTER_AREA)
    return finish(acc / n, f)


def main():
    mode = sys.argv[1]
    if mode == 'stills':
        out = os.path.join(BUILD, 'stills')
        os.makedirs(out, exist_ok=True)
        for a in sys.argv[2:]:
            f = int(a)
            img = render(f)
            cv2.imwrite(os.path.join(out, '%03d.png' % f), (img[..., ::-1] * 65535).astype(np.uint16))
            print('frame', f)
    elif mode == 'render':
        # render [part parts]: the frames f with f % parts == part (to share the work between processes).
        part, parts = (int(sys.argv[2]), int(sys.argv[3])) if len(sys.argv) > 3 else (0, 1)
        path = os.path.join(BUILD, 'frames')
        os.makedirs(path, exist_ok=True)
        for f in range(part, T.FRAMES, parts):
            dst = os.path.join(path, '%03d.png' % f)
            if os.path.exists(dst):
                continue
            img = render(f)
            tmp = dst + '.tmp.png'
            cv2.imwrite(tmp, (img[..., ::-1] * 65535 + 0.5).astype(np.uint16))
            os.replace(tmp, dst)
            print('frame', f, flush=True)

if __name__ == '__main__':
    main()
