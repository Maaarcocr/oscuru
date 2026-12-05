"""Compares the mock-up's renders with the app's own screenshots, pixel by pixel.

    python3 tools/compare.py RENDERS_DIR CAPTURES_DIR [DIFFS_DIR]

RENDERS_DIR is what tools/capture.cjs wrote (at --scale 3); CAPTURES_DIR is the `en/` folder of
the `app-store-captures` artifact of the App Store screenshots workflow. For each screen: the mean
difference (0-255, over every channel of every pixel) and the share of pixels off by more than 8,
32 and 64. With DIFFS_DIR, writes each difference as a picture, four times brighter.
"""
import os
import sys

import numpy as np
from PIL import Image

# The mock-up's screens, and the screenshot each copies.
SCREENS = {
    'home': '01-home', 'edit': '02-edit', 'steps': '03-steps', 'viewer': '04-version',
    'new-style': '05-new-style', 'style': '06-style', 'apply-style': '07-apply-style',
    'styled': '08-styled', 'camera': '09-camera', 'camera-dial': '10-camera-dial', 'credits': '11-credits',
}


def main():
    renders, captures = sys.argv[1], sys.argv[2]
    diffs = sys.argv[3] if len(sys.argv) > 3 else None
    if diffs:
        os.makedirs(diffs, exist_ok=True)
    print('%-12s %8s %8s %8s %8s' % ('screen', 'mean', '>8', '>32', '>64'))
    for screen, capture in SCREENS.items():
        mine_file, theirs_file = os.path.join(renders, screen + '.png'), os.path.join(captures, capture + '.png')
        if not (os.path.exists(mine_file) and os.path.exists(theirs_file)):
            print('%-12s (missing)' % screen)
            continue
        mine = np.asarray(Image.open(mine_file).convert('RGB')).astype(int)
        theirs = np.asarray(Image.open(theirs_file).convert('RGB')).astype(int)
        if mine.shape != theirs.shape:
            print('%-12s sizes differ: %s and %s' % (screen, mine.shape, theirs.shape))
            continue
        d = np.abs(mine - theirs)
        worst = d.max(axis=2)
        print('%-12s %8.3f %7.3f%% %7.3f%% %7.3f%%' % (screen, d.mean(), (worst > 8).mean() * 100,
                                                       (worst > 32).mean() * 100, (worst > 64).mean() * 100))
        if diffs:
            Image.fromarray(np.clip(worst * 4, 0, 255).astype(np.uint8)).save(os.path.join(diffs, screen + '.png'))


main()
