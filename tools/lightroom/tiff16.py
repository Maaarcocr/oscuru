"""Reading and writing 16-bit RGB TIFF files with the standard library alone (macOS's python3 has
no numpy). Reads what Lightroom exports: strips or tiles, uncompressed or Deflate (ZIP), with or
without the horizontal predictor, either byte order. Writes uncompressed, one strip."""
import array
import struct
import sys
import zlib


def write(path, width, height, rgb):
    """rgb: a flat sequence of width * height * 3 values, 0 to 65535."""
    data = array.array("H", rgb)
    if sys.byteorder != "little":
        data.byteswap()
    pixels = data.tobytes()
    entries = [
        (256, 4, 1, width), (257, 4, 1, height), (258, 3, 3, None), (259, 3, 1, 1), (262, 3, 1, 2),
        (273, 4, 1, None), (277, 3, 1, 3), (278, 4, 1, height), (279, 4, 1, len(pixels)), (284, 3, 1, 1),
    ]
    ifd_at = 8
    values_at = ifd_at + 2 + len(entries) * 12 + 4
    bits_at = values_at
    pixels_at = bits_at + 6
    out = bytearray(b"II*\x00" + struct.pack("<I", ifd_at) + struct.pack("<H", len(entries)))
    for tag, typ, count, value in entries:
        if tag == 258:
            value = bits_at
        if tag == 273:
            value = pixels_at
        if typ == 3 and count == 1:
            out += struct.pack("<HHIHH", tag, typ, count, value, 0)
        else:
            out += struct.pack("<HHII", tag, typ, count, value)
    out += struct.pack("<I", 0)
    out += struct.pack("<3H", 16, 16, 16)
    out += pixels
    with open(path, "wb") as f:
        f.write(out)


def read(path):
    """Returns (width, height, values): values a flat array of width * height * 3, 0 to 65535."""
    with open(path, "rb") as f:
        b = f.read()
    end = "<" if b[:2] == b"II" else ">"

    def u16(at):
        return struct.unpack_from(end + "H", b, at)[0]

    def u32(at):
        return struct.unpack_from(end + "I", b, at)[0]

    ifd = u32(4)
    tags = {}
    sizes = {1: 1, 2: 1, 3: 2, 4: 4, 5: 8, 7: 1, 16: 8}
    for i in range(u16(ifd)):
        e = ifd + 2 + i * 12
        tag, typ, count = u16(e), u16(e + 2), u32(e + 4)
        size = sizes.get(typ, 1) * count
        at = e + 8 if size <= 4 else u32(e + 8)
        if typ == 3:
            tags[tag] = [u16(at + 2 * k) for k in range(count)]
        elif typ == 4:
            tags[tag] = [u32(at + 4 * k) for k in range(count)]
        else:
            tags[tag] = at
    width, height = tags[256][0], tags[257][0]
    bits = tags.get(258, [16])
    samples_per_pixel = tags.get(277, [3])[0]
    if any(x != 16 for x in bits):
        raise ValueError("%s: not 16-bit (%s)" % (path, bits))
    if tags.get(284, [1])[0] != 1:
        raise ValueError("%s: planar TIFF is not supported" % path)
    compression = tags.get(259, [1])[0]
    predictor = tags.get(317, [1])[0]
    spp = samples_per_pixel

    def decode(chunk, w, h):
        if compression in (8, 32946):
            chunk = zlib.decompress(chunk)
        elif compression != 1:
            raise ValueError("%s: compression %d is not supported (export ZIP or none)" % (path, compression))
        values = array.array("H")
        values.frombytes(chunk[: w * h * spp * 2])
        if (end == "<") != (sys.byteorder == "little"):
            values.byteswap()
        if predictor == 2:
            for y in range(h):
                row = y * w * spp
                for x in range(spp, w * spp):
                    values[row + x] = (values[row + x] + values[row + x - spp]) & 0xFFFF
        elif predictor != 1:
            raise ValueError("%s: predictor %d is not supported" % (path, predictor))
        return values

    out = array.array("H", bytes(width * height * 3 * 2))

    def put(values, x0, y0, w, h, stride_w):
        for y in range(h):
            if y0 + y >= height:
                break
            for x in range(w):
                if x0 + x >= width:
                    break
                src = (y * stride_w + x) * spp
                dst = ((y0 + y) * width + x0 + x) * 3
                out[dst] = values[src]
                out[dst + 1] = values[src + 1]
                out[dst + 2] = values[src + 2]

    if 322 in tags:
        tw, th = tags[322][0], tags[323][0]
        across = (width + tw - 1) // tw
        for i, (offset, count) in enumerate(zip(tags[324], tags[325])):
            put(decode(b[offset:offset + count], tw, th), (i % across) * tw, (i // across) * th, tw, th, tw)
    else:
        rows = tags.get(278, [height])[0]
        for i, (offset, count) in enumerate(zip(tags[273], tags[279])):
            h = min(rows, height - i * rows)
            put(decode(b[offset:offset + count], width, h), 0, i * rows, width, h, width)
    return width, height, out
