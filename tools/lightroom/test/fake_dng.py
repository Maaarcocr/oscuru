"""A small Bayer DNG laid out like the iPhone's (preview directory, raw picture in a sub-directory),
with an AsShotNeutral: enough to try make_chart.py without an iPhone. Not a photo Lightroom can open."""
import struct
import sys


def make(path, width=64, height=48):
    samples = [((x * 37 + y * 11) % 4096) for y in range(height) for x in range(width)]
    raw = struct.pack("<%dH" % len(samples), *samples)
    model = b"Test camera\x00"
    out = bytearray(b"II*\x00" + struct.pack("<I", 8))
    first_entries = 4
    first_values = 8 + 2 + first_entries * 12 + 4
    neutral_at = first_values + len(model)
    raw_dir = neutral_at + 24
    out += struct.pack("<H", first_entries)
    out += struct.pack("<HHII", 254, 4, 1, 1)
    out += struct.pack("<HHII", 330, 4, 1, raw_dir)
    out += struct.pack("<HHII", 50708, 2, len(model), first_values)
    out += struct.pack("<HHII", 50728, 5, 3, neutral_at)
    out += struct.pack("<I", 0)
    out += model
    out += struct.pack("<6I", 500, 1000, 1000, 1000, 700, 1000)
    entries = 13
    data_at = raw_dir + 2 + entries * 12 + 4
    out += struct.pack("<H", entries)
    for tag, typ, count, value in [
        (254, 4, 1, 0), (256, 4, 1, width), (257, 4, 1, height), (258, 3, 1, 16), (259, 3, 1, 1),
        (262, 3, 1, 32803), (273, 4, 1, data_at), (277, 3, 1, 1), (278, 4, 1, height), (279, 4, 1, len(raw)),
    ]:
        if typ == 3:
            out += struct.pack("<HHIHH", tag, typ, count, value, 0)
        else:
            out += struct.pack("<HHII", tag, typ, count, value)
    out += struct.pack("<HHIHH", 33421, 3, 2, 2, 2)
    out += struct.pack("<HHIBBBB", 33422, 1, 4, 0, 1, 1, 2)
    out += struct.pack("<HHIHH", 50717, 3, 1, 4095, 0)
    out += struct.pack("<I", 0)
    assert len(out) == data_at
    out += raw
    with open(path, "wb") as f:
        f.write(out)


if __name__ == "__main__":
    make(sys.argv[1])
