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


# --- The aperture (shots 1-4 and the end) -------------------------------------------------------

def frame_in_logo(cx, cy, s):
    """The whole frame, in the icon's units, with room to spare."""
    return skia.Rect(L.C - (cx + 50) / s, L.C - (cy + 50) / s, L.C + (RW - cx + 50) / s, L.C + (RH - cy + 50) / s)


def logo_matrix(canvas, cx, cy, s):
    canvas.translate(cx, cy)
    canvas.scale(s, s)
    canvas.translate(-L.C, -L.C)


def clicks_rho(t):
    """The opening, stop by stop: each detent opens it quickly and settles."""
    stops = [3.0, 10.0, 22.0, 38.0, 60.0, 96.0]
    rho = stops[0]
    for i, c in enumerate(T.CLICKS):
        if t >= c:
            x = (t - c) / 5.0
            settle = 1 - math.exp(-6 * x) * math.cos(9 * x) if x < 2 else 1
            rho = stops[i] + (stops[i + 1] - stops[i]) * clamp(settle, 0, 1.08)
    return rho


def iris_state(t):
    """The aperture's opening, turn, scale and look at time t (frames)."""
    s = {}
    s['rho'] = clicks_rho(t)
    # The blades turn as it opens (a third of a radian over the clicks), then hold.
    s['rot'] = -0.35 * (s['rho'] - 3) / 93
    s['light'] = 1 - smooth(progress(t, T.LIGHT_FADE))
    s['reveal'] = smooth(progress(t, (T.IRIS_OPEN - 2, T.IRIS_OPEN + 26)))   # the metal out of the dark
    s['morph'] = progress(t, T.MORPH)
    s['leaf'] = ease_out(progress(t, T.LEAF), 2)
    # A slow push in, all the way through the lemon's hold.
    s['scale'] = 2.05 + 0.32 * smoother(progress(t, (T.IRIS_OPEN, T.OPEN[0]))) + 0.06 * progress(t, (150, 188))
    if t >= T.OPEN[0]:
        o = smoother(progress(t, T.OPEN))
        s['rho'] = 96 + (392 - 96) * o
        s['rot'] = -0.35 - 0.55 * o
        thr = ease_in(progress(t, T.THROUGH), 2.6)
        s['scale'] = s['scale'] * (1 + 7.5 * thr)
    return s


def draw_iris(canvas, t, scene=None):
    """Shots 1-4: the aperture; through its opening, scene (a function drawing what lies behind)."""
    st = iris_state(t)
    g = L.geometry(st['rho'], st['rot'])
    cx, cy, s = RW / 2, RH / 2, st['scale']
    hole = scene is not None and t >= T.OPEN[0]
    if hole:
        scene(canvas)

    def metal_layer(c):
        c.save()
        logo_matrix(c, cx, cy, s)
        L.metal(c, g, light=st['light'], hole=hole)
        if not hole:
            L.pupil(c, g, light=st['light'], mat=0)
        c.restore()

    def lemon_layer(c):
        c.save()
        logo_matrix(c, cx, cy, s)
        if hole:
            c.clipPath(L.opening(g), skia.ClipOp.kDifference, True)
        L.sea(c, frame_in_logo(cx, cy, s))
        L.leaf(c, st['leaf'])
        c.restore()
        c.save()
        logo_matrix(c, cx, cy, s)
        L.lemon(c, g, hole=hole)
        o = progress(t, T.OPEN)
        L.pupil(c, g, light=0, mat=1, hole=hole, glass=1 - smooth(o * 1.6), glints=1 - smooth(o * 2.5))
        L.outline(c, g)
        c.restore()

    m = st['morph']
    if m <= 0:
        metal_layer(canvas)
        # The metal comes out of the dark.
        canvas.drawRect(skia.Rect(0, 0, RW, RH), paint(rgba('#000000', 1 - st['reveal'])))
    elif m >= 1:
        lemon_layer(canvas)
    else:
        a = layer(metal_layer)
        b = layer(lemon_layer)
        mask, edge = sweep_mask(m, cx, cy, s)
        out = a * (1 - mask[..., None]) + b * mask[..., None]
        out += edge[..., None] * np.array([1.0, 0.86, 0.62], np.float32)[None, None, :]
        put(canvas, out)


def layer(draw):
    surf = skia.Surface.MakeRaster(skia.ImageInfo.Make(RW, RH, skia.ColorType.kRGBA_F16_ColorType, skia.AlphaType.kPremul_AlphaType))
    c = surf.getCanvas()
    c.clear(skia.Color4f(0, 0, 0, 1))
    draw(c)
    return surf.makeImageSnapshot().toarray(colorType=skia.ColorType.kRGBA_F32_ColorType)[..., :3]


def put(canvas, arr):
    rgba_ = np.dstack([np.clip(arr, 0, None), np.ones(arr.shape[:2], np.float32)]).astype(np.float16)
    img = skia.Image.fromarray(rgba_, colorType=skia.ColorType.kRGBA_F16_ColorType)
    canvas.drawImage(img, 0, 0)


@functools.lru_cache(maxsize=1)
def _angles():
    yy, xx = np.mgrid[0:RH, 0:RW].astype(np.float32)
    return xx, yy


def sweep_mask(m, cx, cy, s):
    """Metal to lemon, swept clockwise from the top like a dial's hand: the mask, and the warm light on the hand."""
    xx, yy = _angles()
    theta = (np.arctan2(yy - cy, xx - cx) + math.pi / 2) % (2 * math.pi)      # 0 at the top, clockwise
    hand = smoother(m) * (2 * math.pi + 0.5) - 0.25
    soft = 0.12
    mask = np.clip((hand - theta) / soft + 0.5, 0, 1)
    r = np.hypot(xx - cx, yy - cy) / s
    edge = np.exp(-((theta - hand) / 0.03) ** 2) * np.exp(-((r - 230) / 150) ** 2) * (r < 392) * 0.32 * math.sin(math.pi * clamp(m))
    return mask.astype(np.float32), edge.astype(np.float32)


def draw_glint(canvas, t):
    """Shot 1: a point of light crosses the dark and settles where the aperture will open."""
    if t > T.IRIS_OPEN + 30:
        return
    p = ease_out(progress(t, T.GLINT), 4)
    x = -300 + (RW / 2 + 300) * p
    y = RH / 2 + 40 * (1 - p) ** 2
    arrive = progress(t, (T.GLINT[1] - 4, T.GLINT[1] + 6))
    pulse = math.sin(math.pi * arrive) if 0 < arrive < 1 else 0
    fade = 1 - smooth(progress(t, (T.IRIS_OPEN + 6, T.IRIS_OPEN + 30)))
    a = (0.9 + 0.5 * pulse) * fade * smooth(progress(t, (T.GLINT[0] - 2, T.GLINT[0] + 6)))
    warm = rgba('#fff4e2')
    glow(canvas, x, y, 46, warm, a)
    glow(canvas, x, y, 260, rgba('#ffd9a0'), a * 0.22)
    streak(canvas, x, y, 900 + 500 * pulse, 7, rgba('#cfe3ff'), a * 0.55)
    streak(canvas, x, y, 300, 3, rgba('#ffffff'), a * 0.8)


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
CAMERA_WIDE = Pose(u=0, v=-20, k=2.55, roll=-90, yaw=-9, pitch=5, dx=0, dy=60)
CAMERA_HOLD = Pose(u=0, v=-10, k=2.66, roll=-90, yaw=-5, pitch=3.5, dx=0, dy=60)
UPRIGHT = Pose(u=0, v=0, k=1.98, roll=0, yaw=7, pitch=2.5, dx=330, dy=0)
COMPOSER = Pose(u=0, v=330, k=4.1, roll=0, yaw=10, pitch=2, dx=520, dy=120)
COMPOSER_IN = Pose(u=0, v=360, k=4.6, roll=0, yaw=8, pitch=1.5, dx=540, dy=150)
WORK = Pose(u=0, v=130, k=3.25, roll=0, yaw=9, pitch=2, dx=520, dy=0)
WORK_IN = Pose(u=0, v=150, k=3.6, roll=0, yaw=6, pitch=1.5, dx=500, dy=0)
DONE_CARD = Pose(u=0, v=197.33, k=4.2, roll=0, yaw=4, pitch=1, dx=480, dy=0)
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
    canvas.save()
    canvas.concat(pose.plane())
    canvas.clipPath(continuous(*local, 18), doAntiAlias=True)
    canvas.resetMatrix()
    canvas.concat(pose.matrix((0, 0, ph.width(), ph.height()), local))
    canvas.drawImage(ph, 0, 0, SAMPLING)
    canvas.restore()


def draw_phone(canvas, pose, f, warm=0.0, shadow=0.0, card=None):
    x0, y0, x1, y1 = SCREEN
    slab = (x0 - BEZEL, y0 - BEZEL, x1 + BEZEL, y1 + BEZEL)
    R = DISPLAY_RADIUS + BEZEL
    # Its shadow on what is behind (only where there is something close behind it).
    if shadow > 0:
        canvas.save()
        canvas.concat(pose.plane(DEPTH + 140))
        canvas.translate(30, 60)
        canvas.drawPath(continuous(*slab, R), paint(rgba('#000000', 0.55 * shadow), blur=60))
        canvas.restore()
    # The band round it: the back face, seen past the front where the phone is turned.
    rim = L.mix(rgba('#8d949c'), rgba('#d9a36a'), warm)
    for w, col in ((DEPTH, rgba('#1a1c1f')), (DEPTH * 0.5, rgba('#2b2e32'))):
        canvas.save()
        canvas.concat(pose.plane(w))
        canvas.drawPath(continuous(*slab, R), paint(col))
        canvas.restore()
    canvas.save()
    canvas.concat(pose.plane(DEPTH * 0.15))
    path = continuous(*slab, R)
    canvas.drawPath(path, paint(shader=L.linear((slab[0], slab[1]), (slab[2], slab[3]), [
        (0, L.mix(rgba('#3a3e43'), rim, 0.7)), (0.35, rgba('#16181b')), (0.7, rgba('#2a2d31')), (1, L.mix(rgba('#202326'), rim, 0.35))])))
    canvas.restore()
    # The front: black glass, the display in it.
    canvas.save()
    canvas.concat(pose.plane())
    canvas.drawPath(path, paint(rgba('#030304')))
    canvas.save()
    canvas.clipPath(continuous(*SCREEN, DISPLAY_RADIUS), doAntiAlias=True)
    canvas.resetMatrix()
    draw_screen_content(canvas, pose, f)
    canvas.restore()
    if card:
        canvas.save()
        canvas.resetMatrix()
        draw_card_photo(canvas, pose, f, card)
        canvas.restore()
    # The glass: a faint sheen that moves as the phone turns, and the light on its edge.
    canvas.save()
    canvas.clipPath(path, doAntiAlias=True)
    shift = (pose.yaw * 14 + pose.roll * 2.5)
    canvas.drawPath(path, paint(shader=L.linear((-500 + shift, -700), (520 + shift, 760), [
        (0, rgba('#ffffff', 0)), (0.38, rgba('#ffffff', 0.0)), (0.47, rgba('#ffffff', 0.045)), (0.6, rgba('#ffffff', 0.0)),
        (1, rgba('#ffffff', 0))]), blend=skia.BlendMode.kPlus))
    canvas.restore()
    canvas.drawPath(path, paint(shader=L.linear((slab[0], slab[1]), (slab[2], slab[3]), [
        (0, L.mix(rgba('#ffffff', 0.55), rgba('#ffc98a', 0.6), warm)), (0.3, rgba('#ffffff', 0.08)), (0.7, rgba('#ffffff', 0.04)),
        (1, L.mix(rgba('#ffffff', 0.25), rgba('#ff9f5a', 0.35), warm))]), stroke=1.6))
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


# Bokeh in the dark behind the phone: octagons, the aperture's shape.
_rng = np.random.default_rng(7)
BOKEH = [(float(_rng.uniform(-0.2, 1.2)), float(_rng.uniform(-0.1, 1.1)), float(_rng.uniform(60, 260)),
          ['#e3a857', '#7fe0d2', '#5aa0ff', '#ffd27a'][int(_rng.integers(0, 4))], float(_rng.uniform(0.025, 0.09)),
          float(_rng.uniform(-1, 1))) for _ in range(22)]


def draw_studio(canvas, t, pose, amount=1.0):
    if amount <= 0:
        return
    canvas.save()
    canvas.scale(RW / 1024, RH / 1024 * 1.0)
    stops = [(0, rgba('#132644', amount)), (0.55, rgba('#080f1e', amount)), (1, rgba('#020409', amount))]
    canvas.drawRect(skia.Rect(0, 0, 1024, 1024), paint(shader=L.radial(0.62 * 1024, 0.42 * 1024, 0.85 * 1024, stops)))
    canvas.restore()
    drift = t * 0.6
    for x, y, r, col, a, depth in BOKEH:
        px = x * RW + drift * (1 + depth) - (pose.dx * 0.15 + pose.yaw * 6) * (1 + depth)
        py = y * RH - pose.dy * 0.1 * (1 + depth)
        p = skia.Path()
        for i in range(8):
            ang = math.radians(22.5 + 45 * i)
            (p.moveTo if i == 0 else p.lineTo)(px + r * math.cos(ang), py + r * math.sin(ang))
        p.close()
        canvas.drawPath(p, paint(rgba(col, a * amount), blur=r * 0.08, blend=skia.BlendMode.kPlus))


# --- The film -------------------------------------------------------------------------------------

def draw_super(canvas, s, t, span, x, y, size=118):
    a, b = span
    if not (a <= t <= b + 1):
        return
    fade_in = ease_out(progress(t, (a, a + 12)), 3)
    fade_out = 1 - smooth(progress(t, (b - 10, b)))
    alpha = fade_in * fade_out
    rise = 26 * (1 - fade_in)
    text(canvas, s, x, y + rise, 'InterDisplay-Bold', size, alpha, tracking=-0.018 + 0.03 * (1 - fade_in))


def draw_legal(canvas, t):
    a, b = T.LEGAL_SPAN
    alpha = smooth(progress(t, (a + 6, a + 18))) * (1 - smooth(progress(t, (b - 12, b))))
    if alpha > 0:
        text(canvas, T.LEGAL, 240, RH - 128, 'Inter-Medium', 52, 0.75 * alpha)


def draw_reveal(canvas, t):
    """Shot 9, the photo filling the frame: the edit, and a line that shows what it was."""
    after_img, before_img = photo('cinematic'), photo('original')
    s = RW / after_img.width()
    drift = 1 + 0.04 * progress(t, (T.REVEAL[1], T.END[0] + 10))
    canvas.save()
    canvas.translate(RW / 2, RH / 2 + pose_card_offset())
    canvas.scale(s * drift, s * drift)
    canvas.translate(-after_img.width() / 2, -after_img.height() / 2)
    canvas.drawImage(after_img, 0, 0, SAMPLING)
    w = progress(t, T.WIPE)
    if 0 < w < 1:
        # Across and back: before on the left of the line, after on its right.
        x = after_img.width() * (0.5 * math.sin(math.pi * smoother(w)) ** 0.8)
        canvas.save()
        canvas.clipRect(skia.Rect(0, 0, x, after_img.height()))
        canvas.drawImage(before_img, 0, 0, SAMPLING)
        canvas.restore()
        line = paint(rgba('#ffffff', 0.9), stroke=2.4 / (s * drift))
        canvas.drawLine(x, 0, x, after_img.height(), line)
        canvas.drawLine(x, 0, x, after_img.height(), paint(rgba('#ffe7b8', 0.35), stroke=18 / (s * drift), blur=8 / (s * drift)))
        canvas.restore()
        # The words, on either side of the line.
        lx = RW / 2 + (x - after_img.width() / 2) * s * drift
        a = smooth(progress(w, (0.1, 0.24))) * (1 - smooth(progress(w, (0.72, 0.86))))
        text(canvas, 'BEFORE', lx - 44, RH - 150, 'Inter-SemiBold', 50, 0.9 * a, align='right', tracking=0.14)
        text(canvas, 'AFTER', lx + 44, RH - 150, 'Inter-SemiBold', 50, 0.9 * a, tracking=0.14)
        return
    canvas.restore()


def pose_card_offset():
    return 0.0


def draw_end(canvas, t):
    """Shot 10: the iris closes over the photo into the lemon; the name and the line."""
    c = smoother(progress(t, T.CLOSE))
    rho = 392 - (392 - 96) * c
    g = L.geometry(rho, -0.9 + 0.9 * c)
    settle = smoother(progress(t, (T.CLOSE[1] - 4, T.CLOSE[1] + 22)))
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
    # Oscuru, and the line.
    wm = ease_out(progress(t, (T.WORDMARK, T.WORDMARK + 16)), 3)
    if wm > 0:
        text(canvas, 'Oscuru', RW / 2, 1428 + 30 * (1 - wm), 'InterDisplay-Bold', 212, wm, align='center', tracking=-0.022)
    tl = ease_out(progress(t, (T.TAGLINE, T.TAGLINE + 16)), 3)
    if tl > 0:
        text(canvas, 'Shoot RAW. Say the rest.', RW / 2, 1590 + 20 * (1 - tl), 'InterDisplay-Medium', 84, 0.88 * tl,
             align='center', tracking=-0.005)
    # (The App Store badge goes under the line, at the bottom of the frame: see README.)


def draw(canvas, t, f):
    """Frame f, at time t (frames; t differs from f for the shutter's samples)."""
    canvas.clear(skia.Color4f(0, 0, 0, 1))
    if t < T.OPEN[0]:
        draw_iris(canvas, t)
        draw_glint(canvas, t)
        return
    if t < T.PULLBACK[0]:
        pose = phone_pose(t)

        def scene(c):
            draw_world(c, pose)
            draw_phone(c, pose, f, warm=0.6)

        draw_iris(canvas, t, scene=scene)
        return
    if t < T.REVEAL[1]:
        pose = phone_pose(t)
        studio = smooth(progress(t, (T.TURN[0], T.TURN[1] + 4)))
        draw_world(canvas, pose, 1 - studio)
        draw_studio(canvas, t, pose, studio)
        card = 'cinematic' if t >= T.DONE + 6 and pose.k > 3.9 else None
        draw_phone(canvas, pose, f, warm=0.6 * (1 - studio), shadow=0.0, card=card)
        if t >= T.REVEAL[1] - 3:
            a = smooth(progress(t, (T.REVEAL[1] - 3, T.REVEAL[1])))
            canvas.saveLayerAlpha(None, int(255 * a))
            draw_reveal(canvas, t)
            canvas.restore()
        draw_super(canvas, 'Shoot RAW.', t, T.SUPER_SHOOT, 240, 330)
        draw_super(canvas, 'Say the rest.', t, T.SUPER_SAY, 240, 330)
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
    # Halation: the film's red glow round bright edges.
    hal = cv2.GaussianBlur(bright[..., 0], (0, 0), 5)
    out[..., 0] += 0.05 * hal
    out[..., 1] += 0.012 * hal
    # Vignette.
    yy, xx = _vignette()
    out *= (1 - 0.2 * (xx * xx + yy * yy) ** 1.3)[..., None]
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
    """How many times frame f is drawn across its shutter (180 degrees): more where things move fast."""
    fast = [(T.GLINT[0], T.GLINT[1] + 4, 6), (T.CLICKS[0], T.CLICKS[-1] + 8, 4), (T.MORPH[0], T.MORPH[1], 3),
            (T.OPEN[0], T.PULLBACK[0] + 18, 8), (T.PRESS - 1, T.PRESS + 6, 3), (T.TURN[0], T.TURN[1] + 8, 8),
            (T.REVEAL[0], T.REVEAL[1], 10), (T.CLOSE[0], T.CLOSE[1] + 6, 8)]
    for a, b, n in fast:
        if a <= f <= b:
            return n
    return 1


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
