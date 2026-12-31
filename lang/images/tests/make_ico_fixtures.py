#!/usr/bin/env python3
"""Writes the ICO fixtures in ico/ and ico_expected.ks.

Pillow writes PNG-entry and 32-bit BMP-entry icons; the rest are built by
hand: 1, 4, 8 and 24-bit bitmaps with AND masks, odd widths, a cursor
and a mix of PNG and BMP entries. Each entry's pixels, as Pillow decodes
them in RGBA, are summarized by CRC-32, in the decoder's order: largest
first, then deepest. Files starting with "x" are corrupt.

Usage: python3 lang/images/tests/make_ico_fixtures.py   (needs Pillow and numpy)
"""
import io
import os
import shutil
import struct
import zlib

import numpy as np
from PIL import Image, IcoImagePlugin

HERE = os.path.dirname(os.path.abspath(__file__))
FIXTURES = os.path.join(HERE, "ico")


def picture(size, seed):
    rng = np.random.default_rng(seed)
    w, h = size
    y, x = np.mgrid[0:h, 0:w]
    rgba = np.zeros((h, w, 4), np.uint8)
    rgba[..., 0] = (x * 255 // max(w - 1, 1))
    rgba[..., 1] = (y * 255 // max(h - 1, 1))
    rgba[..., 2] = rng.integers(0, 256, (h, w))
    rgba[..., 3] = np.where((x + y) % 5 == 0, 0, 255)
    return rgba


def dib(rgba, bpp):
    """A headerless BMP with an AND mask, as ICO stores it."""
    h, w, _ = rgba.shape
    image = Image.fromarray(rgba[..., :3], "RGB")
    palette = []
    if bpp <= 8:
        quantized = image.quantize(1 << bpp)
        palette = quantized.getpalette()[: 3 * (1 << bpp)]
        palette += [0] * (3 * (1 << bpp) - len(palette))
        indices = np.array(quantized)
    stride = (w * bpp + 31) // 32 * 4
    rows = []
    for y in range(h - 1, -1, -1):
        row = bytearray()
        if bpp == 32:
            for x in range(w):
                r, g, b, a = rgba[y, x]
                row += bytes([b, g, r, a])
        elif bpp == 24:
            for x in range(w):
                r, g, b, _ = rgba[y, x]
                row += bytes([b, g, r])
        else:
            bits = 0
            count = 0
            for x in range(w):
                bits = (bits << bpp) | int(indices[y, x])
                count += bpp
                if count == 8:
                    row.append(bits)
                    bits = count = 0
            if count:
                row.append(bits << (8 - count))
        rows.append(bytes(row) + b"\0" * (stride - len(row)))
    mask_stride = (w + 31) // 32 * 4
    mask = []
    for y in range(h - 1, -1, -1):
        row = bytearray(mask_stride)
        for x in range(w):
            if rgba[y, x, 3] == 0:
                row[x // 8] |= 0x80 >> (x % 8)
        mask.append(bytes(row))
    colors = (1 << bpp) if bpp <= 8 else 0
    header = struct.pack("<IiiHHIIiiII", 40, w, h * 2, 1, bpp, 0, 0, 0, 0, colors, 0)
    table = b"".join(bytes([palette[i * 3 + 2], palette[i * 3 + 1], palette[i * 3], 0]) for i in range(colors))
    return header + table + b"".join(rows) + b"".join(mask)


def png(rgba):
    out = io.BytesIO()
    Image.fromarray(rgba, "RGBA").save(out, "PNG")
    return out.getvalue()


def icon(entries, kind=1):
    """entries: (width, height, bpp, data)."""
    out = struct.pack("<HHH", 0, kind, len(entries))
    offset = 6 + 16 * len(entries)
    body = b""
    for (w, h, bpp, data) in entries:
        out += struct.pack("<BBBBHHII", w % 256, h % 256, 0, 0, 1, bpp, len(data), offset + len(body))
        body += data
    return out + body


def write(name, data):
    with open(os.path.join(FIXTURES, name), "wb") as f:
        f.write(data)


def write_fixtures():
    if os.path.isdir(FIXTURES):
        shutil.rmtree(FIXTURES)
    os.makedirs(FIXTURES)
    source = Image.fromarray(picture((64, 64), 1), "RGBA")
    source.save(os.path.join(FIXTURES, "pillow_png.ico"), sizes=[(16, 16), (32, 32), (64, 64)])
    source.save(os.path.join(FIXTURES, "pillow_bmp.ico"), sizes=[(16, 16), (48, 48)], bitmap_format="bmp")
    for bpp in [1, 4, 8, 24, 32]:
        rgba = picture((13, 7), bpp)
        write(f"bmp{bpp}_13x7.ico", icon([(13, 7, bpp, dib(rgba, bpp))]))
    big = picture((256, 256), 9)
    small = picture((16, 16), 10)
    write("mixed.ico", icon([(16, 16, 8, dib(small, 8)), (256, 256, 32, png(big)), (16, 16, 32, dib(small, 32))]))
    write("cursor.cur", icon([(32, 32, 32, dib(picture((32, 32), 11), 32))], kind=2))
    good = open(os.path.join(FIXTURES, "mixed.ico"), "rb").read()
    write("x_truncated.ico", good[: len(good) // 2])
    write("x_bad_entry.ico", good[:6] + b"\0" * 48)


def entries(path):
    """Pillow's decode of every entry, in the decoder's order."""
    data = bytearray(open(path, "rb").read())
    data[2] = 1  # Pillow's IcoFile reads cursors once they claim to be icons.
    with io.BytesIO(bytes(data)) as f:
        ico = IcoImagePlugin.IcoFile(f)
        headers = sorted(ico.entry, key=lambda e: (e.width * e.height, e.bpp), reverse=True)
        out = []
        for e in headers:
            image = ico.frame(ico.entry.index(e)).convert("RGBA")
            out.append((image.width, image.height, zlib.crc32(image.tobytes())))
        return out


def write_expected():
    lines = [
        "// Generated by make_ico_fixtures.py from the ICO fixtures; do not edit.",
        "",
        "module images_tests",
        "",
        "struct IcoExpected {",
        "    let name: String;",
        "    /// Each entry, largest first: width, height, CRC-32 of RGBA pixels.",
        "    let entries: Array[(Int64, Int64, Int64)];",
        "    let valid: Bool;",
        "}",
        "",
        "func icoFixtures() -> Array[IcoExpected] {",
        "    [",
    ]
    items = []
    for name in sorted(os.listdir(FIXTURES)):
        if name.startswith("x"):
            items.append(f'        IcoExpected(name: "{name}", entries: [], valid: false)')
            continue
        listed = ", ".join(f"({w}, {h}, {c})" for (w, h, c) in entries(os.path.join(FIXTURES, name)))
        items.append(f'        IcoExpected(name: "{name}", entries: [{listed}], valid: true)')
    lines.append(",\n".join(items))
    lines += ["    ]", "}", ""]
    with open(os.path.join(HERE, "ico_expected.ks"), "w") as f:
        f.write("\n".join(lines))


if __name__ == "__main__":
    write_fixtures()
    write_expected()
