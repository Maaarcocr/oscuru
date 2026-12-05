"""The photo of the film, as the app showed it, at the photo's own size.

    python3 tools/photos.py

The app's renders of IMG_2148 are in the App Store screenshots (promo/mockup/assets): its original
at 1224 x 816 and its cinematic edit at 1320 x 880. The film shows the photo full frame, so each
is carried onto the 2048 x 1365 photo the app was given (ios/Tests/Showcase): a smooth, local
colour transform (an affine map per neighbourhood, a guided filter's) is fitted from the photo to
the app's render at the render's size, then applied at the photo's. Edits are colour and tone,
vignette included, so they carry; the detail is the photo's own. Each result is checked against
the app's render, at its size.

Writes build/photos/{original,step1,cinematic}.png and the viewfinder's crop.
"""
import os

import cv2
import numpy as np
from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
ROOT = os.path.join(HERE, '..', '..', '..')
ASSETS = os.path.join(ROOT, 'promo', 'mockup', 'assets')
OUT = os.path.join(HERE, '..', 'build', 'photos')
os.makedirs(OUT, exist_ok=True)


def load(path):
    return np.asarray(Image.open(path).convert('RGB')).astype(np.float64) / 255


def save(arr, name):
    Image.fromarray(np.clip(np.round(arr * 255), 0, 255).astype(np.uint8)).save(os.path.join(OUT, name))


def box(x, r):
    return cv2.boxFilter(x, -1, (2 * r + 1, 2 * r + 1), normalize=False, borderType=cv2.BORDER_REFLECT)


def fit(source, target, weight, r=24, eps=2e-4):
    """Per pixel, the affine colour map (3 x 3 and an offset) taking source to target around it."""
    h, w = weight.shape
    n = box(weight, r) + 1e-9
    mean = lambda x: box(weight * x, r) / n
    ms = [mean(source[..., i]) for i in range(3)]
    mt = [mean(target[..., c]) for c in range(3)]
    sigma = np.zeros((h, w, 3, 3))
    for i in range(3):
        for j in range(i, 3):
            sigma[..., i, j] = sigma[..., j, i] = mean(source[..., i] * source[..., j]) - ms[i] * ms[j]
    sigma += eps * np.eye(3)
    cov = np.zeros((h, w, 3, 3))  # [..., i, c]: source channel i against target channel c
    for i in range(3):
        for c in range(3):
            cov[..., i, c] = mean(source[..., i] * target[..., c]) - ms[i] * mt[c]
    a = np.linalg.solve(sigma, cov)  # [..., i, c]
    b = np.stack(mt, -1) - np.einsum('hwi,hwic->hwc', np.stack(ms, -1), a)
    # Averaged again over the neighbourhood, so the map is smooth everywhere.
    a = np.stack([np.stack([mean(a[..., i, c]) for c in range(3)], -1) for i in range(3)], -2)
    b = np.stack([mean(b[..., c]) for c in range(3)], -1)
    # Where the neighbourhood held too little of the picture (the card's rounded corners), the map
    # is carried in from around it, over ever wider neighbourhoods, until every place has one.
    known = (box(weight, r) / box(np.ones_like(weight), r) > 0.5).astype(np.float64)
    radius = r
    while known.min() < 1:
        radius *= 2
        reach = box(known, radius)
        grown = reach > 0
        fill = lambda x: np.where(known > 0, x, box(x * known, radius) / np.maximum(reach, 1e-9))
        a = np.stack([np.stack([fill(a[..., i, c]) for c in range(3)], -1) for i in range(3)], -2)
        b = np.stack([fill(b[..., c]) for c in range(3)], -1)
        known = np.maximum(known, grown.astype(np.float64))
    return a, b


def apply(source, a, b):
    h, w = source.shape[:2]
    up = lambda x: cv2.resize(x, (w, h), interpolation=cv2.INTER_LINEAR)
    a = np.stack([np.stack([up(a[..., i, c]) for c in range(3)], -1) for i in range(3)], -2)
    b = np.stack([up(b[..., c]) for c in range(3)], -1)
    return np.einsum('hwi,hwic->hwc', source, a) + b


def carry(photo, render, weight, name, top=0.0):
    """top: where the picture starts in the render, in its pixels (measured by phase correlation)."""
    h, w = render.shape[:2]
    shift = lambda x: cv2.warpAffine(x, np.float64([[1, 0, 0], [0, 1, top]]), (w, h), flags=cv2.INTER_LINEAR,
                                     borderMode=cv2.BORDER_REPLICATE)
    small = shift(cv2.resize(photo, (w, round(w * photo.shape[0] / photo.shape[1])), interpolation=cv2.INTER_AREA))
    a, b = fit(small, render, weight)
    # The map is fitted where the picture is in the render; moved back onto the photo's own frame.
    unshift = lambda x: cv2.warpAffine(x, np.float64([[1, 0, 0], [0, 1, -top]]), (w, h), flags=cv2.INTER_LINEAR,
                                       borderMode=cv2.BORDER_REPLICATE)
    a = np.stack([np.stack([unshift(a[..., i, c]) for c in range(3)], -1) for i in range(3)], -2)
    b = np.stack([unshift(b[..., c]) for c in range(3)], -1)
    big = np.clip(apply(photo, a, b), 0, 1)
    back = shift(cv2.resize(big, (w, round(w * photo.shape[0] / photo.shape[1])), interpolation=cv2.INTER_AREA))
    err = np.abs(back - render)[weight > 0] * 255
    print('%-10s against the app: mean %.2f, 99th percentile %.1f (of 255)' % (name, err.mean(), np.percentile(err, 99)))
    return big, (a, b)


def main():
    photo = load(os.path.join(ROOT, 'ios', 'Tests', 'Showcase', 'library', 'IMG_2148.jpg'))

    # The original: the card's picture starts 1.94 pixels down; its corners are rounded (18 points).
    card = load(os.path.join(ASSETS, 'card-IMG_2148-original.png'))
    ch, cw = card.shape[:2]
    yy, xx = np.mgrid[0:ch, 0:cw]
    r = 64  # past the corner's curve (54 pixels and its easing), with room to spare
    dx = np.maximum(np.maximum(r - xx, xx - (cw - 1 - r)), 0)
    dy = np.maximum(np.maximum(r - yy, yy - (ch - 1 - r)), 0)
    weight = (np.hypot(dx, dy) < r - 16).astype(np.float64)
    weight[:3] = weight[-3:] = 0
    original, _ = carry(photo, card, weight, 'original', top=1.94)
    save(original, 'original.png')

    # The edit, from the viewer (the whole picture, nothing over it but the corners of the screen).
    viewer = load(os.path.join(ASSETS, 'viewer-IMG_2148-cinematic.png'))
    cinematic, _ = carry(photo, viewer, np.ones(viewer.shape[:2]), 'cinematic')
    save(cinematic, 'cinematic.png')

    # After its first step (the grade), before its second (vignette -18, the blues calmed): the edit
    # with the second step's vignette taken out, as a radial gain measured between the two.
    h, w = photo.shape[:2]
    yy, xx = np.mgrid[0:h, 0:w]
    d = np.hypot((xx - w / 2) / (w / 2), (yy - h / 2) / (h / 2)) / np.sqrt(2)
    ratio = cinematic.mean(-1) / np.maximum(original.mean(-1), 1e-3)
    centre = np.median(ratio[d < 0.3])
    bins = np.linspace(0, 1, 21)
    gain = np.array([np.median(ratio[(d >= lo) & (d < hi)]) / centre for lo, hi in zip(bins[:-1], bins[1:])])
    vignette = np.interp(d, (bins[:-1] + bins[1:]) / 2, np.minimum(gain / gain[:6].mean(), 1))
    print('second step vignette, corners: %.3f' % vignette.min())
    step1 = np.clip(cinematic / vignette[..., None], 0, 1)
    save(step1, 'step1.png')

    # What the camera sees: the photo, framed as the camera frames it held sideways (4:3).
    vw = round(h * 4 / 3)
    x0 = (w - vw) // 2
    save(original[:, x0:x0 + vw], 'viewfinder.png')
    print('viewfinder crop: x %d..%d of %d' % (x0, x0 + vw, w))


main()
