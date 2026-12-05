"""The photo of the film, as the app's engine developed and edited it.

    python3 tools/photos.py

photos/ holds the engine's renders of IMG_2148 (ios/Tests/Showcase/library), at its full size:
original.jpg as opened, step1.jpg and step2.jpg after each of the assistant's scripts in edit/.
They are made on macOS by engine/ (promo-render, the app's own Engine and ScriptRuntime), which the
Promo film edit workflow runs; tools/fetch-edit.sh brings its latest renders here.

Writes build/photos/{original,step1,cinematic}.png and the viewfinder's crop.
"""
import os

from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
PHOTOS = os.path.join(HERE, '..', 'photos')
OUT = os.path.join(HERE, '..', 'build', 'photos')


def main():
    os.makedirs(OUT, exist_ok=True)
    for src, name in (('original', 'original'), ('step1', 'step1'), ('step2', 'cinematic')):
        im = Image.open(os.path.join(PHOTOS, src + '.jpg')).convert('RGB')
        im.save(os.path.join(OUT, name + '.png'))
        print('%s.png: %d x %d' % (name, *im.size))
    # What the camera sees: the photo, framed as the camera frames it held sideways (4:3).
    original = Image.open(os.path.join(PHOTOS, 'original.jpg')).convert('RGB')
    w, h = original.size
    vw = round(h * 4 / 3)
    x0 = (w - vw) // 2
    original.crop((x0, 0, x0 + vw, h)).save(os.path.join(OUT, 'viewfinder.png'))
    print('viewfinder crop: x %d..%d of %d' % (x0, x0 + vw, w))


main()
