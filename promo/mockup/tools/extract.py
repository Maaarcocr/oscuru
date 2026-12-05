"""Cuts the mockup's pictures out of the app's own screenshots, so that what Core Image and
Liquid Glass drew is used as it was drawn.

    python3 tools/extract.py CAPTURES_DIR

CAPTURES_DIR is the `en/` folder of the `app-store-captures` artifact of the App Store
screenshots workflow (1320 x 2868, the 6.9-inch iPhone at 3x). Every box below is in points.
Writes assets/*.png. Text and symbols are not taken from the screenshots: the page draws them.
"""
import os
import sys

import cv2
import numpy as np
from PIL import Image

K = 3  # pixels per point
SRC = sys.argv[1]
OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), '..', 'assets')
os.makedirs(OUT, exist_ok=True)
_cache = {}


def shot(name):
    if name not in _cache:
        _cache[name] = np.asarray(Image.open(os.path.join(SRC, name + '.png')).convert('RGB'))
    return _cache[name]


def box(name, x, y, w, h):
    return shot(name)[round(y * K):round((y + h) * K), round(x * K):round((x + w) * K)].copy()


def save(arr, file):
    Image.fromarray(arr).save(os.path.join(OUT, file), optimize=True)


def white_alpha(arr):
    """White drawn over black: the brightness is how much white there is."""
    alpha = arr.max(axis=2)
    out = np.zeros(arr.shape[:2] + (4,), np.uint8)
    out[..., :3] = 255
    out[..., 3] = alpha
    return out


def clean(arr, boxes, threshold=12, grow=2, origin=(0, 0)):
    """Takes out what is drawn on a plain-ish background (a label or a symbol on glass) inside
    `boxes` (points, in the screenshot's coordinates): pixels that stand out from the box's
    median are filled in from around them."""
    mask = np.zeros(arr.shape[:2], np.uint8)
    for bx, by, bw, bh in boxes:
        x0, y0 = round((bx - origin[0]) * K), round((by - origin[1]) * K)
        x1, y1 = round((bx + bw - origin[0]) * K), round((by + bh - origin[1]) * K)
        part = arr[y0:y1, x0:x1].astype(int)
        median = np.median(part.reshape(-1, 3), axis=0)
        mask[y0:y1, x0:x1] = (np.abs(part - median).max(axis=2) > threshold).astype(np.uint8)
    if grow:
        mask = cv2.dilate(mask, np.ones((2 * grow + 1, 2 * grow + 1), np.uint8))
    return cv2.inpaint(arr, mask, 4, cv2.INPAINT_TELEA)


def clean_local(arr, boxes, threshold=12, grow=2, origin=(0, 0), ksize=31, whole=()):
    """Like `clean`, for what is drawn on a background that changes (a sheet's blurred glass):
    pixels that stand out from the median around them are filled in from around them, and the
    `whole` boxes (solid symbols) altogether."""
    background = cv2.medianBlur(arr, ksize)
    far = np.abs(arr.astype(int) - background.astype(int)).max(axis=2) > threshold
    mask = np.zeros(arr.shape[:2], np.uint8)
    for bx, by, bw, bh in boxes:
        x0, y0 = round((bx - origin[0]) * K), round((by - origin[1]) * K)
        x1, y1 = round((bx + bw - origin[0]) * K), round((by + bh - origin[1]) * K)
        mask[y0:y1, x0:x1] = far[y0:y1, x0:x1]
    for bx, by, bw, bh in whole:
        mask[round((by - origin[1]) * K):round((by + bh - origin[1]) * K),
             round((bx - origin[0]) * K):round((bx + bw - origin[0]) * K)] = 1
    if grow:
        mask = cv2.dilate(mask, np.ones((2 * grow + 1, 2 * grow + 1), np.uint8))
    return cv2.inpaint(arr, mask, 4, cv2.INPAINT_TELEA)


def plate(name, x, y, w, h, boxes, file, **kw):
    save(clean(box(name, x, y, w, h), boxes, origin=(x, y), **kw), file)


def continuous_corner(radius):
    """The curve of one of iOS's continuous corners (as mockup.js's roundedPath draws it), densely:
    points (along one edge, along the other) from the corner, in the units of radius."""
    c = [(1.52866471, 0), [(1.08849323, 0), (0.86840689, 0), (0.66993427, 0.065496)],
         [(0.63149399, 0.074911)],
         [(0.37282392, 0.16906013), (0.16906013, 0.37282392), (0.07491176, 0.63149399)],
         [(0.06549569, 0.66993427)], [(0, 0.86840689), (0, 1.08849323), (0, 1.52866483)]]
    points, current = [], np.array(c[0])
    for segment in c[1:]:
        ends = [np.array(p) for p in segment]
        t = np.linspace(0, 1, 200)[:, None]
        if len(ends) == 1:
            points.append(current + (ends[0] - current) * t)
        else:
            p1, p2, p3 = ends
            points.append((1 - t) ** 3 * current + 3 * (1 - t) ** 2 * t * p1 + 3 * (1 - t) * t * t * p2 + t ** 3 * p3)
        current = ends[-1]
    return np.concatenate(points) * radius


def outside_corner(arr, radius_px, band_px=2.0):
    """The part of a bottom-left square of the screen that a sheet's continuous corner leaves
    uncovered, with the corner's rim (band_px either side of the curve): opaque there,
    transparent over the sheet."""
    h, w = arr.shape[:2]
    curve = continuous_corner(radius_px)
    cx, cy = curve[:, 0], h - curve[:, 1]          # x from the left, y from the top of the square
    yy, xx = np.mgrid[0:h, 0:w] + 0.5
    # Outside: left of the curve on its row. Near it: within band_px of any point of it.
    order = np.argsort(cy)
    boundary = np.interp(yy[:, 0], cy[order], cx[order], left=-1, right=w + 1)
    outside = xx < boundary[:, None]
    near = np.zeros((h, w), bool)
    for i in range(0, len(curve), 50):
        near |= np.hypot(xx[..., None] - cx[None, None, i:i + 50], yy[..., None] - cy[None, None, i:i + 50]).min(axis=2) < band_px
    return np.dstack([arr, np.where(outside | near, 255, 0).astype(np.uint8)])


def round_mask(arr, radius_pt, feather_pt=1.0):
    """Keeps a disc in the middle (with a soft edge), so what is around comes from the page."""
    h, w = arr.shape[:2]
    yy, xx = np.mgrid[0:h, 0:w]
    d = np.hypot(xx + 0.5 - w / 2, yy + 0.5 - h / 2) / K
    alpha = np.clip((radius_pt + feather_pt - d) / feather_pt, 0, 1)
    return np.dstack([arr, (alpha * 255).astype(np.uint8)])


# --- Everywhere ---------------------------------------------------------------------------
save(white_alpha(box('01-home', 0, 0, 440, 55)), 'status-bar.png')

# --- Home ---------------------------------------------------------------------------------
# The photos, newest first, three a row: 145.33 pt squares, 2 pt apart, from y 332.67.
photos = ['IMG_2148', 'IMG_2147', 'IMG_2146', 'IMG_2145', 'IMG_2144', 'IMG_2143',
          'IMG_2142', 'IMG_2141', 'IMG_2140', 'IMG_2139', 'IMG_2138', 'IMG_2137']
side = 436 / K
for i, photo in enumerate(photos):
    col, row = i % 3, i // 3
    # The beach is under the camera button on Home; while choosing it is clear.
    source = '07-apply-style' if photo == 'IMG_2138' else '01-home'
    save(box(source, col * (side + 2), 332 + 2 / 3 + row * (side + 2), side, side), f'thumb-{photo}.png')

plate('01-home', 20, 62, 44, 44, [(28, 71, 28, 28)], 'glass-circle.png')
plate('01-home', 296.67, 62, 123.33, 44, [(306, 72, 108, 25)], 'glass-select-add.png')
save(box('01-home', 16, 172, 84, 84), 'tile-new.png')
save(round_mask(box('01-home', 192, 876, 56, 56), 24.6), 'camera-button.png')
print('assets in', os.path.normpath(OUT))

# --- A photo's conversation ------------------------------------------------------------------
# The original of IMG_2148 as the thread shows it (whole in the new style's thread; the same in
# the photo's own, scrolled under the title bar), and the version the assistant made.
save(box('05-new-style', 16, 529 / K, 408, 819 / K), 'card-IMG_2148-original.png')
save(box('02-edit', 16, 1617 / K, 408, 819 / K), 'card-IMG_2148-cinematic.png')
plate('02-edit', 20, 62, 44, 44, [(30, 72, 24, 24)], 'glass-circle-thread.png')
plate('02-edit', 308, 62, 112, 44, [(318, 66, 92, 36)], 'glass-save-share.png')
# Behind a sheet, the glass is drawn again over the dimmed screen (it ends darker than the rest,
# about a third of itself rather than half): taken from that screenshot.
plate('03-steps', 20, 62, 44, 44, [(30, 72, 24, 24)], 'glass-circle-thread-dimmed.png')
plate('03-steps', 308, 62, 112, 44, [(318, 66, 92, 36)], 'glass-save-share-dimmed.png')

# --- A version, full screen ------------------------------------------------------------------
save(box('04-version', 0, 994 / K, 440, 880 / K), 'viewer-IMG_2148-cinematic.png')
plate('04-version', 16, 62, 44, 44, [(26, 72, 24, 24)], 'glass-circle-viewer.png')
plate('04-version', 16, 872, 83.3333333, 42, [(30, 882, 56, 22)], 'glass-before.png')

# --- The steps, on a sheet over the conversation -----------------------------------------------
# Behind a sheet the screen is dimmed: 52% of itself (sRGB), the status bar left alone. The sheet
# is what differs from that (with its shadow), row by row from its first to its last such pixel.
# The steps' checkmarks stay: on the glass their green mixes with what is behind in a way CSS
# cannot say.
top = 440
sheet = box('03-steps', 0, top, 440, 956 - top)
behind = np.round(box('02-edit', 0, top, 440, 956 - top).astype(float) * 0.52)
differs = np.abs(sheet.astype(float) - behind).max(axis=2) > 1
alpha = np.zeros(differs.shape, np.uint8)
for row in range(differs.shape[0]):
    cols = np.nonzero(differs[row])[0]
    if len(cols):
        alpha[row, cols.min():cols.max() + 1] = 255
sheet = clean_local(sheet, [
    (186, 481, 68, 23),                          # 2 steps
    (352, 482, 52, 20),                          # Done
    (48, 540, 48, 22), (48, 672, 48, 22),        # the steps' titles
    (24, 565, 386, 95), (24, 697, 386, 78),      # their words, settings and Show script
], origin=(0, top), threshold=10)
save(np.dstack([sheet, alpha]), 'sheet-steps.png')

# --- Making a style --------------------------------------------------------------------------
# A sheet at its full height: its top edge shows faintly over black, so the bar is taken whole.
plate('05-new-style', 0, 55, 440, 90, [(176, 95, 90, 22), (356, 95, 54, 19)], 'bar-sheet-done.png')
# The pictures the person attached, each with the system's remove button on it.
for i in range(3):
    save(box('05-new-style', 12 + 72 * i, 798, 64, 64), f'attachment-{i + 1}.png')

# A sheet at its full height has the display's continuous corners at the bottom (62.33 pt), and
# shows what it was opened over beyond them, with a faint rim: both taken as they are.
corner = 96  # the corner's curve takes 1.5287 radii of each edge
save(outside_corner(box('05-new-style', 0, 956 - corner, corner, corner), 187), 'sheet-corner-left.png')
save(outside_corner(box('05-new-style', 440 - corner, 956 - corner, corner, corner)[:, ::-1], 187)[:, ::-1], 'sheet-corner-right.png')

# The style made: the conversation scrolled on, under a bar whose Done shows what passes beneath.
plate('06-style', 0, 55, 440, 82, [(170, 95, 100, 22), (356, 95, 54, 19)], 'bar-sheet-done-scrolled.png')
for i in range(3):
    save(box('06-style', 196 + 78 * i, 350 + 2 / K, 72, 72), f'thread-attachment-{i + 1}.png')
save(box('06-style', 16, 1618 / K, 408, 819 / K), 'card-IMG_2148-golden-hour.png')

# --- Putting a style on photos, and Home after -------------------------------------------------
# IMG_2148 as the conversation left it (cinematic); the four photos the style was put on.
save(box('07-apply-style', 0, 332 + 2 / K, side, side), 'thumb-IMG_2148-cinematic.png')
for i, photo in enumerate(['IMG_2147', 'IMG_2146', 'IMG_2145', 'IMG_2144'], start=1):
    col, row = i % 3, i // 3
    save(box('08-styled', col * (side + 2), 332 + 2 / K + row * (side + 2), side, side), f'thumb-{photo}-golden-hour.png')
save(box('08-styled', 112, 172, 84, 84), 'tile-golden-hour.png')
# While choosing, New Style cannot be used: drawn faded.
save(box('07-apply-style', 16, 172, 84, 84), 'tile-new-disabled.png')
plate('07-apply-style', 20, 62, 103, 44, [(30, 72, 84, 24)], 'glass-select-all.png')
plate('07-apply-style', 335.33, 62, 84.67, 44, [(345, 72, 66, 24)], 'glass-cancel.png')
# The bar at the bottom: the style and how many photos, and Apply, on glass over the photos.
save(clean_local(box('07-apply-style', 20, 868, 130, 66), [(33.5, 887, 103, 32)], origin=(20, 868), threshold=16, ksize=21),
     'bar-chosen-style.png')
save(clean_local(box('07-apply-style', 330, 872, 88, 62), [(350, 894, 50, 22)], origin=(330, 872), threshold=16, ksize=21),
     'bar-apply.png')

# --- The camera --------------------------------------------------------------------------------
# What the viewfinder shows (the simulator's stand-in for the sensor), with the lenses on glass
# over it; with a value's dial open, the dial over it as the app drew it, its marks included.
save(clean_local(box('09-camera', 0, 122, 440, 1760 / K), [(162, 663, 116, 18)], origin=(0, 122), threshold=40, ksize=21),
     'viewfinder-lenses.png')
save(box('10-camera-dial', 0, 122, 440, 1760 / K), 'viewfinder-dial-time.png')
plate('09-camera', 16, 66, 44, 44, [(26, 76, 24, 24)], 'glass-circle-camera.png')
# Zero processing or ProRAW: glass, and the accent behind the one in use.
save(clean_local(box('09-camera', 118, 70, 196, 37), [(128, 79, 104, 18), (246, 79, 58, 18)], origin=(118, 70), threshold=40, ksize=21),
     'glass-mode-zero.png')
save(box('09-camera', 372, 75, 52, 26), 'histogram.png')
save(white_alpha(box('09-camera', 179, 796.3333, 82, 82)), 'shutter.png')

# --- Credits -----------------------------------------------------------------------------------
# A sheet over Settings, at its full height: flat colours, cards and the accent prices kept.
cards = [20, 156.67, 293.33]
plate('11-credits', 0, 55, 440, 901, [
    (28, 86, 22, 30),                                    # the back chevron, on glass
    (180, 95, 80, 20), (188, 164, 64, 18), (110, 193, 220, 38),
    *[(x + 25, 288, 77, 25) for x in cards],             # 250, 500, 1,000
    *[(x + 30, 314, 67, 15) for x in cards],             # credits
    *[(x + 18, 352, 91, 20) for x in cards],             # the prices, on the accent
    (40, 422, 360, 37),
], 'sheet-credits.png')
