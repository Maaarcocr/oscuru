"""A synthetic test chart as a linear raw DNG, carrying one real DNG's camera identity and colour
matrices. Lightroom then uses its own profiles for that camera, and Lightroom and Oscuru see exactly
the same input.

    python3 -I make_chart.py <camera.dng> <chart.dng> <chart.json>

The chart is flat patches in the camera's own linear RGB on a mid-grey surround:
- a grey ramp of 48 steps from 2^-14 to 1 (the sensor's white), each a multiple of the camera's
  neutral, so it is grey under the as-shot white balance;
- 24 hues × 4 saturations × 4 levels of colour, also built on the neutral.
chart.json lists every patch, its rectangle in pixels and its camera RGB, so renders of the chart
can be read patch by patch.
"""
import array
import json
import math
import os
import struct
import sys

# What the chart takes from the camera's file: who the camera is and how its colour works.
COPIED = {
    271: "Make", 272: "Model", 50708: "UniqueCameraModel",
    50721: "ColorMatrix1", 50722: "ColorMatrix2", 50723: "CameraCalibration1", 50724: "CameraCalibration2",
    50727: "AnalogBalance", 50728: "AsShotNeutral", 50730: "BaselineExposure",
    50778: "CalibrationIlluminant1", 50779: "CalibrationIlluminant2", 50964: "ForwardMatrix1", 50965: "ForwardMatrix2",
}
TYPE_FORMATS = {1: "B", 2: "s", 3: "H", 4: "I", 5: "II", 6: "b", 7: "B", 8: "h", 9: "i", 10: "ii", 11: "f", 12: "d"}
TYPE_SIZES = {1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 6: 1, 7: 1, 8: 2, 9: 4, 10: 8, 11: 4, 12: 8}


def read_tags(data):
    """The first directory's tags: {tag: (type, count, values)}; strings as bytes."""
    end = "<" if data[:2] == b"II" else ">"
    ifd = struct.unpack_from(end + "I", data, 4)[0]
    tags = {}
    for i in range(struct.unpack_from(end + "H", data, ifd)[0]):
        e = ifd + 2 + i * 12
        tag, typ, count = struct.unpack_from(end + "HHI", data, e)
        if typ not in TYPE_SIZES:
            continue
        size = TYPE_SIZES[typ] * count
        at = e + 8 if size <= 4 else struct.unpack_from(end + "I", data, e + 8)[0]
        if typ in (1, 2, 7):
            values = data[at:at + count]
        else:
            fmt = TYPE_FORMATS[typ]
            values = list(struct.unpack_from(end + fmt * count, data, at))
        tags[tag] = (typ, count, values)
    return tags


def neutral_of(tags):
    if 50728 not in tags:
        return [1.0, 1.0, 1.0]
    v = tags[50728][2]
    if tags[50728][0] == 5:
        n = [v[i * 2] / max(1, v[i * 2 + 1]) for i in range(3)]
    else:
        n = [float(x) for x in v[:3]]
    top = max(n)
    return [x / top for x in n]


def hue_colour(degrees):
    h = (degrees / 60) % 6
    x = 1 - abs(h % 2 - 1)
    return [(1, x, 0), (x, 1, 0), (0, 1, x), (0, x, 1), (x, 0, 1), (1, 0, x)][int(h)]


def chart(neutral):
    patch, gap, columns, margin = 64, 8, 24, 64
    pitch = patch + gap
    ramp_steps, hues = 48, 24
    saturations, levels = [0.25, 0.5, 0.75, 1.0], [0.03, 0.1, 0.3, 0.7]
    rows = ramp_steps // columns + len(saturations) * len(levels)
    width = margin * 2 + columns * pitch - gap
    height = margin * 2 + rows * pitch - gap
    surround = 0.18
    pixels = [surround * neutral[c] for _ in range(width * height) for c in range(3)]
    patches = []

    def place(name, row, column, rgb):
        x, y = margin + column * pitch, margin + row * pitch
        line = list(rgb) * patch
        for py in range(y, y + patch):
            start = (py * width + x) * 3
            pixels[start:start + patch * 3] = line
        patches.append({"name": name, "x": x, "y": y, "width": patch, "height": patch, "rgb": list(rgb)})

    for step in range(ramp_steps):
        stops = -14 + 14 * step / (ramp_steps - 1)
        value = 2 ** stops
        place("grey %+.2f EV" % stops, step // columns, step % columns, [n * value for n in neutral])
    row = ramp_steps // columns
    for level in levels:
        for saturation in saturations:
            for hue in range(hues):
                degrees = hue * 360 / hues
                colour = hue_colour(degrees)
                rgb = [level * ((1 - saturation) + saturation * colour[c]) * neutral[c] for c in range(3)]
                place("hue %.0f sat %.2f level %.2f" % (degrees, saturation, level), row, hue, rgb)
            row += 1
    return width, height, pixels, patches, surround


def write_dng(path, width, height, pixels, tags):
    samples = array.array("H", (max(0, min(65535, int(round(v * 65535)))) for v in pixels))
    if sys.byteorder != "little":
        samples.byteswap()
    image = samples.tobytes()
    entries = []  # (tag, type, count, payload bytes)

    def add(tag, typ, values):
        if typ in (1, 2, 7):
            payload = bytes(values)
            count = len(payload)
        else:
            payload = struct.pack("<" + TYPE_FORMATS[typ] * (len(values) // len(TYPE_FORMATS[typ])), *values)
            count = len(values) // len(TYPE_FORMATS[typ])
        entries.append((tag, typ, count, payload))

    add(254, 4, [0])
    add(256, 4, [width])
    add(257, 4, [height])
    add(258, 3, [16, 16, 16])
    add(259, 3, [1])
    add(262, 3, [34892])  # LinearRaw
    add(273, 4, [0])  # filled in below
    add(274, 3, [1])
    add(277, 3, [3])
    add(278, 4, [height])
    add(279, 4, [len(image)])
    add(284, 3, [1])
    add(50706, 1, [1, 4, 0, 0])
    add(50707, 1, [1, 1, 0, 0])
    add(50714, 3, [0])
    add(50717, 3, [65535])
    for tag in sorted(COPIED):
        if tag in tags:
            typ, _, values = tags[tag]
            add(tag, typ, values if typ in (1, 2, 7) else list(values))
    entries.sort(key=lambda e: e[0])
    ifd_at = 8
    values_at = ifd_at + 2 + len(entries) * 12 + 4
    blob = bytearray()
    offsets = {}
    for tag, typ, count, payload in entries:
        if len(payload) > 4:
            offsets[tag] = values_at + len(blob)
            blob += payload
            if len(blob) % 2:
                blob += b"\0"
    image_at = values_at + len(blob)
    out = bytearray(b"II*\x00" + struct.pack("<I", ifd_at) + struct.pack("<H", len(entries)))
    for tag, typ, count, payload in entries:
        if tag == 273:
            payload = struct.pack("<I", image_at)
        field = struct.pack("<I", offsets[tag]) if tag in offsets else payload.ljust(4, b"\0")
        out += struct.pack("<HHI", tag, typ, count) + field
    out += struct.pack("<I", 0) + blob
    assert len(out) == image_at
    out += image
    with open(path, "wb") as f:
        f.write(out)


def main():
    if len(sys.argv) != 4:
        sys.exit(__doc__)
    with open(sys.argv[1], "rb") as f:
        tags = read_tags(f.read())
    if 50708 not in tags and 272 not in tags:
        sys.exit("make_chart: %s does not say which camera it is" % sys.argv[1])
    neutral = neutral_of(tags)
    width, height, pixels, patches, surround = chart(neutral)
    write_dng(sys.argv[2], width, height, pixels, tags)
    with open(sys.argv[3], "w") as f:
        json.dump({"source": os.path.basename(sys.argv[1]), "width": width, "height": height, "neutral": neutral,
                   "surround": surround, "patches": patches}, f, indent=1)
    camera = tags.get(50708, tags.get(272))[2]
    camera = camera.rstrip(b"\0").decode("latin-1") if isinstance(camera, bytes) else camera
    print("chart: %d×%d, %d patches, %s, neutral %s" % (width, height, len(patches), camera, " ".join("%.3f" % n for n in neutral)))


if __name__ == "__main__":
    main()
