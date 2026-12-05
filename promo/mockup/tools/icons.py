"""Writes icons.js: the SF Symbols the app shows, as SVG paths taken from Apple's SF Pro (the
symbols are glyphs of the font), each at the weight it is drawn at.

    python3 tools/icons.py      (needs fonts/SF-Pro.ttf: ./fetch-fonts.sh)

Each icon's box is its glyph's bounds; the page places that box where the app draws it.
"""
import json
import os

from fontTools.pens.boundsPen import BoundsPen
from fontTools.pens.recordingPen import DecomposingRecordingPen
from fontTools.pens.svgPathPen import SVGPathPen
from fontTools.pens.transformPen import TransformPen
from fontTools.ttLib import TTFont

HERE = os.path.dirname(os.path.abspath(__file__))
FONT = os.path.join(HERE, '..', 'fonts', 'SF-Pro.ttf')

# name: (symbol, codepoint, weight[, layers]). The weights are what matches the screenshots as a
# browser draws them (iOS blends edges in linear light, so its symbols look a touch heavier).
# Layers, for symbols drawn hierarchically: lists of the glyph's contours, back to front; the page
# gives each layer its opacity.
ICONS = {
    'gear': ('gearshape', 0x1008CB, 407),
    'plus': ('plus', 0x10017C, 440),
    'chevron-left': ('chevron.left', 0x100189, 535),
    'save': ('square.and.arrow.down', 0x100204, 556),
    'share': ('square.and.arrow.up', 0x100202, 568),
    'send': ('arrow.up.circle.fill', 0x100077, 470),
    'chevron-right-small': ('chevron.right', 0x10018A, 590),
    'photo-badge-plus': ('photo.badge.plus', 0x1010CF, 525),
    'xmark': ('xmark', 0x10017E, 470),
    'check-selected': ('checkmark.circle.fill', 0x100063, 400, [[0], [1]]),
    'xmark-semibold': ('xmark', 0x10017E, 478),
    'grid': ('grid', 0x1004D7, 572),
    'square-and-pencil': ('square.and.pencil', 0x10020E, 400),
    'styles': ('camera.filters', 0x1007D7, 508, [[0, 1], [4, 5], [2, 3]]),
}


def svg_pen(glyphs):
    return SVGPathPen(glyphs, ntos=lambda v: ('%.1f' % v).rstrip('0').rstrip('.'))


def main():
    font = TTFont(FONT)
    cmap = font.getBestCmap()
    out = {}
    for name, (symbol, cp, wght, *layers) in ICONS.items():
        glyphs = font.getGlyphSet(location={'wght': wght, 'opsz': 17})
        glyph = glyphs[cmap[cp]]
        bounds = BoundsPen(glyphs)
        glyph.draw(bounds)
        x0, y0, x1, y1 = bounds.bounds
        out[name] = {'symbol': symbol, 'viewBox': '%g %g %g %g' % (x0, -y1, x1 - x0, y1 - y0)}
        if layers:
            recording = DecomposingRecordingPen(glyphs)
            glyph.draw(recording)
            contours, current = [], []
            for op, args in recording.value:
                current.append((op, args))
                if op in ('closePath', 'endPath'):
                    contours.append(current)
                    current = []
            out[name]['layers'] = []
            for layer in layers[0]:
                pen = svg_pen(glyphs)
                flipped = TransformPen(pen, (1, 0, 0, -1, 0, 0))
                for index in layer:
                    for op, args in contours[index]:
                        getattr(flipped, op)(*args)
                out[name]['layers'].append(pen.getCommands())
        else:
            pen = svg_pen(glyphs)
            glyph.draw(TransformPen(pen, (1, 0, 0, -1, 0, 0)))
            out[name]['d'] = pen.getCommands()
    with open(os.path.join(HERE, '..', 'icons.js'), 'w') as f:
        f.write('// SF Symbols (Apple), from SF Pro, for this mock-up of Oscuru. Made by tools/icons.py.\n')
        f.write('const ICONS = ' + json.dumps(out, indent=1) + ';\n')


main()
