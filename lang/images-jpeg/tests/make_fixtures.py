#!/usr/bin/env python3
"""Writes the JPEG fixtures and expected.ks: what each should decode to.

Fixtures are written with Pillow and, for sampling ratios Pillow can't
write, ImageMagick's `convert`. Each valid file's pixels, as Pillow decodes
them (mode L, RGB or CMYK, which is what the decoder's gray8, rgb8 and
cmyk8 hold), are summarized by size and CRC-32. Files starting with "x"
are corrupt and must fail to decode.

Usage: python3 lang/images-jpeg/tests/make_fixtures.py
(needs Pillow, numpy and ImageMagick)
"""
import io
import os
import shutil
import subprocess
import zlib

import numpy as np
from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
FIXTURES = os.path.join(HERE, "fixtures")


def scene(width, height, seed=1):
    """A deterministic picture with gradients, edges and noise."""
    rng = np.random.default_rng(seed)
    y, x = np.mgrid[0:height, 0:width].astype(np.float64)
    r = 128 + 100 * np.sin(x / 7.0) * np.cos(y / 11.0)
    g = 255 * x / max(width - 1, 1)
    b = 255 * y / max(height - 1, 1)
    disc = (x - width / 2) ** 2 + (y - height / 2) ** 2 < (min(width, height) / 3) ** 2
    r[disc] = 240
    g[disc] = 30
    rgb = np.dstack([r, g, b]) + rng.normal(0, 12, (height, width, 3))
    return Image.fromarray(np.clip(rgb, 0, 255).astype(np.uint8), "RGB")


def save(name, image, **options):
    image.save(os.path.join(FIXTURES, name), "JPEG", **options)


def magick(name, image, *arguments):
    """Writes `image` through ImageMagick's libjpeg with extra options."""
    source = os.path.join(FIXTURES, "_source.png")
    image.save(source)
    subprocess.run(["convert", source, *arguments, os.path.join(FIXTURES, name)], check=True)
    os.remove(source)


def write_fixtures():
    if os.path.isdir(FIXTURES):
        shutil.rmtree(FIXTURES)
    os.makedirs(FIXTURES)
    sizes = [(1, 1), (7, 5), (17, 13), (33, 31), (64, 48), (101, 75)]
    for (w, h) in sizes:
        image = scene(w, h, seed=w)
        for subsampling, label in [(0, "444"), (1, "422"), (2, "420")]:
            save(f"base_{label}_{w}x{h}.jpg", image, quality=85, subsampling=subsampling)
            save(f"prog_{label}_{w}x{h}.jpg", image, quality=85, subsampling=subsampling, progressive=True)
        save(f"gray_{w}x{h}.jpg", image.convert("L"), quality=90)
        save(f"gray_prog_{w}x{h}.jpg", image.convert("L"), quality=90, progressive=True)
    big = scene(203, 157, seed=7)
    for q in [10, 50, 100]:
        save(f"quality{q}.jpg", big, quality=q, subsampling=2)
        save(f"quality{q}_prog.jpg", big, quality=q, subsampling=2, progressive=True)
    save("optimized.jpg", big, quality=80, optimize=True)
    save("restart_blocks.jpg", big, quality=80, restart_marker_blocks=3)
    save("restart_rows_prog.jpg", big, quality=80, restart_marker_rows=1, progressive=True)
    save("cmyk.jpg", big.convert("CMYK"), quality=90)
    save("cmyk_prog.jpg", big.convert("CMYK"), quality=90, progressive=True)
    # Ratios Pillow can't write: 4:4:0, 4:1:1, 4:1:0, 1×3, and odd splits.
    for factors in ["1x2", "4x1", "4x2", "1x4", "2x4", "3x1"]:
        magick(f"sampling_{factors}.jpg", big, "-quality", "85", "-sampling-factor", factors)
        magick(f"sampling_{factors}_prog.jpg", big, "-quality", "85", "-sampling-factor", factors, "-interlace", "Plane")
    # Stored RGB (no color transform), flagged both ways libjpeg knows.
    plain = io.BytesIO()
    big.save(plain, "JPEG", quality=90, subsampling=0)
    write_raw("rgb_ids.jpg", relabel(plain.getvalue(), [82, 71, 66], None))
    write_raw("rgb_adobe.jpg", relabel(plain.getvalue(), [1, 2, 3], 0))
    magick("ycck.jpg", big, "-quality", "90", "-colorspace", "CMYK", "-define", "jpeg:colorspace=5")
    # Metadata: EXIF orientation 6, a multi-segment ICC profile, a comment
    # and a density.
    exif = Image.Exif()
    exif[0x0112] = 6
    profile = bytes(range(256)) * 300
    save("metadata.jpg", scene(40, 24), quality=90, exif=exif.tobytes(), icc_profile=profile, comment=b"made by make_fixtures", dpi=(300, 300))
    # Corrupt: truncated scans and headers, and a missing SOI.
    good = open(os.path.join(FIXTURES, "base_420_101x75.jpg"), "rb").read()
    write_raw("x_truncated_scan.jpg", good[: len(good) * 2 // 3])
    write_raw("x_truncated_header.jpg", good[:100])
    progressive = open(os.path.join(FIXTURES, "prog_420_101x75.jpg"), "rb").read()
    write_raw("x_truncated_prog.jpg", progressive[: len(progressive) // 2])
    write_raw("x_no_soi.jpg", b"\xff\xd9" + good[2:])


def relabel(jpeg, ids, adobe_transform):
    """Drops the JFIF segment, renames the components to `ids` and, when
    `adobe_transform` is set, adds an Adobe APP14 segment carrying it."""
    out = bytearray(b"\xff\xd8")
    if adobe_transform is not None:
        body = b"Adobe" + bytes([0, 100, 0, 0, 0, 0, adobe_transform])
        out += b"\xff\xee" + (len(body) + 2).to_bytes(2, "big") + body
    at = 2
    while True:
        marker = jpeg[at + 1]
        length = int.from_bytes(jpeg[at + 2 : at + 4], "big")
        segment = bytearray(jpeg[at : at + 2 + length])
        if marker in (0xC0, 0xC2):
            for i in range(segment[9]):
                segment[10 + i * 3] = ids[i]
        if marker == 0xDA:
            for i in range(segment[4]):
                segment[5 + i * 2] = ids[i]
            out += segment + jpeg[at + 2 + length :]
            return bytes(out)
        if marker != 0xE0:
            out += segment
        at += 2 + length


def write_raw(name, data):
    with open(os.path.join(FIXTURES, name), "wb") as f:
        f.write(data)


LAYOUTS = {"L": "gray8", "RGB": "rgb8", "CMYK": "cmyk8"}


def write_expected():
    lines = [
        "// Generated by make_fixtures.py from the fixture JPEGs; do not edit.",
        "",
        "module images_jpeg_tests",
        "",
        "struct Expected {",
        "    let name: String;",
        "    let width: Int64;",
        "    let height: Int64;",
        "    /// gray8, rgb8 or cmyk8.",
        "    let layout: String;",
        "    /// CRC-32 of the samples as Pillow decodes them; ignored when `valid` is false.",
        "    let crc: Int64;",
        "    let valid: Bool;",
        "}",
        "",
        "func fixtures() -> Array[Expected] {",
        "    [",
    ]
    entries = []
    for name in sorted(os.listdir(FIXTURES)):
        if name.startswith("x"):
            entries.append(f'        Expected(name: "{name}", width: 0, height: 0, layout: "", crc: 0, valid: false)')
            continue
        image = Image.open(os.path.join(FIXTURES, name))
        image.load()
        crc = zlib.crc32(image.tobytes())
        layout = LAYOUTS[image.mode]
        entries.append(f'        Expected(name: "{name}", width: {image.width}, height: {image.height}, layout: "{layout}", crc: {crc}, valid: true)')
    lines.append(",\n".join(entries))
    lines += ["    ]", "}", ""]
    with open(os.path.join(HERE, "expected.ks"), "w") as f:
        f.write("\n".join(lines))


if __name__ == "__main__":
    write_fixtures()
    write_expected()
