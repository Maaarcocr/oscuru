"""HALD colour lookup images: an identity image to send through Lightroom, and turning what comes
back into a .cube file. A level-8 HALD is 512 × 512 pixels and holds a 64 × 64 × 64 table.

    python3 -I hald.py make <identity.tif> [level]
    python3 -I hald.py cube <rendered.tif> <out.cube> [title]

Only point operations survive this (curves, HSL, grading, calibration, saturation, profiles and
their looks); anything that looks at neighbouring pixels (clarity, highlights, shadows, texture,
dehaze, sharpening) gives nonsense on a HALD and has to be measured on photos."""
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import tiff16  # noqa: E402


def make(path, level=8):
    cube = level * level
    side = level * cube
    values = []
    for index in range(side * side):
        r = index % cube
        g = (index // cube) % cube
        b = index // (cube * cube)
        values += [round(r * 65535 / (cube - 1)), round(g * 65535 / (cube - 1)), round(b * 65535 / (cube - 1))]
    tiff16.write(path, side, side, values)


def to_cube(path, out, title="Lightroom"):
    width, height, values = tiff16.read(path)
    if width != height:
        raise ValueError("a HALD image is square, this is %d × %d" % (width, height))
    level = round((width) ** (1 / 3))
    cube = level * level
    if level * cube != width:
        raise ValueError("%d pixels a side is not a HALD size" % width)
    lines = ['TITLE "%s"' % title, "LUT_3D_SIZE %d" % cube, "DOMAIN_MIN 0 0 0", "DOMAIN_MAX 1 1 1"]
    for index in range(width * width):
        r, g, b = values[index * 3:index * 3 + 3]
        lines.append("%.6f %.6f %.6f" % (r / 65535, g / 65535, b / 65535))
    with open(out, "w") as f:
        f.write("\n".join(lines) + "\n")


if __name__ == "__main__":
    if len(sys.argv) >= 3 and sys.argv[1] == "make":
        make(sys.argv[2], int(sys.argv[3]) if len(sys.argv) > 3 else 8)
    elif len(sys.argv) >= 4 and sys.argv[1] == "cube":
        to_cube(sys.argv[2], sys.argv[3], sys.argv[4] if len(sys.argv) > 4 else "Lightroom")
    else:
        sys.exit(__doc__)
