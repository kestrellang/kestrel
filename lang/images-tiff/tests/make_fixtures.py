#!/usr/bin/env python3
"""Writes the TIFF fixtures and expected.ks: what each page should decode to.

Fixtures are written with Pillow (libtiff) and ImageMagick from synthetic
pixels, covering every compression, bit depth, color space, strips and
tiles, chunky and planar layouts, both byte orders, BigTIFF, predictors,
multiple pages and metadata. Expected values come from the source pixels:
each page's output layout and the CRC-32 of its pixels in that layout
(16-bit samples little-endian, floats as little-endian float32). Files
starting with "x" are corrupt and must fail.

Usage: python3 lang/images-tiff/tests/make_fixtures.py   (needs Pillow, numpy, ImageMagick's convert)
"""
import os
import shutil
import subprocess
import tempfile
import zlib

import numpy as np
from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
FIXTURES = os.path.join(HERE, "fixtures")
W, H = 67, 45

# name -> list of (layout, bytes) per page, filled in as fixtures are written.
EXPECTED = {}


def pattern(channels, maximum=255, seed=0):
    y, x, c = np.meshgrid(np.arange(H), np.arange(W), np.arange(channels), indexing="ij")
    return ((x * 37 + y * 101 + c * 59 + x * y * 3 + seed * 17) % (maximum + 1)).astype(np.int64)


def path(name):
    return os.path.join(FIXTURES, name)


def expect(name, *pages):
    EXPECTED[name] = list(pages)


def le16(array):
    return array.astype("<u2").tobytes()


def pillow(name, image, **options):
    image.save(path(name), **options)


def magick(name, source, *arguments):
    """Converts `source` (a PIL image saved as PNG) with ImageMagick."""
    with tempfile.TemporaryDirectory() as scratch:
        png = os.path.join(scratch, "source.png")
        source.save(png)
        out = path(name)
        target = out
        if arguments and arguments[0].startswith("TIFF64:"):
            target = "TIFF64:" + out
            arguments = arguments[1:]
        subprocess.run(["convert", png, *arguments, target], check=True)


def write_fixtures():
    if os.path.isdir(FIXTURES):
        shutil.rmtree(FIXTURES)
    os.makedirs(FIXTURES)
    rgb = pattern(3).astype(np.uint8)
    rgba = pattern(4).astype(np.uint8)
    rgba[..., 3] = np.where(pattern(1)[..., 0] % 3 == 0, 0, rgba[..., 3])
    gray = pattern(1)[..., 0].astype(np.uint8)
    cmyk = pattern(4, seed=2).astype(np.uint8)
    rgb_image = Image.fromarray(rgb, "RGB")
    rgba_image = Image.fromarray(rgba, "RGBA")
    gray_image = Image.fromarray(gray, "L")

    for compression in ["raw", "tiff_lzw", "tiff_deflate", "tiff_adobe_deflate", "packbits"]:
        pillow(f"rgb_{compression}.tif", rgb_image, compression=compression)
        expect(f"rgb_{compression}.tif", ("rgb8", rgb.tobytes()))
        pillow(f"gray_{compression}.tif", gray_image, compression=compression)
        expect(f"gray_{compression}.tif", ("gray8", gray.tobytes()))
    pillow("rgba.tif", rgba_image, compression="tiff_lzw")
    expect("rgba.tif", ("rgba8", rgba.tobytes()))
    pillow("cmyk.tif", Image.frombytes("CMYK", (W, H), cmyk.tobytes()), compression="tiff_deflate")
    expect("cmyk.tif", ("cmyk8", cmyk.tobytes()))
    # Gray with alpha.
    la = np.dstack([gray, rgba[..., 3]])
    pillow("gray_alpha.tif", Image.fromarray(la, "LA"), compression="tiff_deflate")
    expect("gray_alpha.tif", ("grayAlpha8", la.tobytes()))
    # 16-bit gray.
    gray16 = (pattern(1, 65535, seed=5)[..., 0] * 7 % 65536).astype(np.uint16)
    pillow("gray16.tif", Image.fromarray(gray16), compression="tiff_lzw")
    expect("gray16.tif", ("gray16", le16(gray16)))
    # 32-bit float gray.
    floats = (pattern(1, 1000)[..., 0].astype(np.float32) / 7.0 - 20.0).astype(np.float32)
    pillow("gray_float.tif", Image.fromarray(floats, "F"), compression="tiff_deflate")
    expect("gray_float.tif", ("grayF32", floats.astype("<f4").tobytes()))
    # Bilevel, every way libtiff compresses it.
    bilevel = (gray > 128)
    bilevel_bytes = np.where(bilevel, 255, 0).astype(np.uint8).tobytes()
    for compression in ["raw", "packbits", "tiff_lzw"]:
        pillow(f"bilevel_{compression}.tif", Image.fromarray(bilevel), compression=compression)
        expect(f"bilevel_{compression}.tif", ("gray8", bilevel_bytes))
    # Palette.
    palette_image = rgb_image.quantize(16)
    pillow("palette.tif", palette_image, compression="tiff_lzw")
    palette_rgb = np.array(palette_image.convert("RGB"))
    expect("palette.tif", ("rgb8", palette_rgb.tobytes()))
    # Several pages.
    pages = [rgb_image, Image.fromarray(np.roll(rgb, 5, axis=1), "RGB"), Image.fromarray(np.roll(rgb, 9, axis=0), "RGB")]
    pages[0].save(path("pages.tif"), save_all=True, append_images=pages[1:], compression="tiff_deflate")
    expect("pages.tif", *[("rgb8", np.array(p).tobytes()) for p in pages])
    # Resolution and ICC.
    pillow("metadata.tif", rgb_image, compression="raw", dpi=(300, 300), icc_profile=b"fake ICC profile bytes")
    expect("metadata.tif", ("rgb8", rgb.tobytes()))

    # ImageMagick: storage layouts.
    magick("tiled.tif", rgb_image, "-define", "tiff:tile-geometry=32x16", "-compress", "zip")
    expect("tiled.tif", ("rgb8", rgb.tobytes()))
    magick("tiled_rgba.tif", rgba_image, "-define", "tiff:tile-geometry=16x16", "-compress", "lzw")
    expect("tiled_rgba.tif", ("rgba8", rgba.tobytes()))
    magick("planar.tif", rgb_image, "-interlace", "plane", "-compress", "lzw")
    expect("planar.tif", ("rgb8", rgb.tobytes()))
    magick("planar_tiled.tif", rgba_image, "-interlace", "plane", "-define", "tiff:tile-geometry=32x32", "-compress", "zip")
    expect("planar_tiled.tif", ("rgba8", rgba.tobytes()))
    magick("big_endian.tif", rgb_image, "-define", "tiff:endian=msb", "-compress", "lzw")
    expect("big_endian.tif", ("rgb8", rgb.tobytes()))
    magick("bigtiff.tif", rgb_image, "TIFF64:", "-compress", "zip")
    expect("bigtiff.tif", ("rgb8", rgb.tobytes()))
    magick("strips.tif", rgb_image, "-define", "tiff:rows-per-strip=7", "-compress", "none")
    expect("strips.tif", ("rgb8", rgb.tobytes()))
    magick("predictor_none.tif", rgb_image, "-define", "tiff:predictor=1", "-compress", "zip")
    expect("predictor_none.tif", ("rgb8", rgb.tobytes()))
    # 16-bit color, both byte orders, with differencing.
    rgb16 = pattern(3, 65535, seed=3).astype(np.uint16) * 13
    rgba16 = pattern(4, 65535, seed=4).astype(np.uint16) * 11
    with tempfile.TemporaryDirectory() as scratch:
        for name, array, mode in [("rgb16", rgb16, "RGB"), ("rgba16", rgba16, "RGBA")]:
            png = os.path.join(scratch, f"{name}.png")
            write_png16(png, array)
            for endian in ["lsb", "msb"]:
                out = path(f"{name}_{endian}.tif")
                subprocess.run(["convert", png, "-define", f"tiff:endian={endian}", "-compress", "zip", "-define", "tiff:predictor=2", out], check=True)
                expect(f"{name}_{endian}.tif", (f"{mode.lower()}16", le16(array)))
    # Low bit depths.
    for depth in [2, 4]:
        levels = (1 << depth) - 1
        low = (gray.astype(np.int64) * levels // 255).astype(np.uint8)
        image = Image.fromarray((low * (255 // levels)).astype(np.uint8), "L")
        magick(f"gray{depth}.tif", image, "-depth", str(depth), "-compress", "none")
        expect(f"gray{depth}.tif", ("gray8", (low * (255 // levels)).astype(np.uint8).tobytes()))
    # White is zero: ImageMagick stores the samples as given and marks
    # them min-is-white, so they read back inverted (as Pillow shows them).
    magick("min_is_white.tif", gray_image, "-define", "quantum:polarity=min-is-white", "-compress", "none")
    expect("min_is_white.tif", ("gray8", (255 - gray).tobytes()))
    # Orientation is recorded, not applied by the decoder.
    magick("oriented.tif", rgb_image, "-orient", "right-top", "-compress", "none")
    expect("oriented.tif", ("rgb8", rgb.tobytes()))
    # Floats with the floating-point predictor.
    magick("rgb_float.tif", rgb_image, "-define", "quantum:format=floating-point", "-depth", "32", "-compress", "zip", "-define", "tiff:predictor=3")
    expect("rgb_float.tif", ("rgbF32", (rgb.astype(np.float32) / 255.0).astype("<f4").tobytes()))
    magick("rgb_half.tif", rgb_image, "-define", "quantum:format=floating-point", "-depth", "16", "-compress", "lzw")
    expect("rgb_half.tif", ("rgbF32", np.float16(rgb.astype(np.float32) / 255.0).astype("<f4").tobytes()))

    good = open(path("rgb_tiff_lzw.tif"), "rb").read()
    write_raw("x_truncated.tif", good[:40])
    write_raw("x_bad_magic.tif", b"II*\x01" + good[4:])
    looped = bytearray(good)
    write_raw("x_no_directory.tif", bytes(looped[:4]) + (len(good) + 100).to_bytes(4, "little") + bytes(looped[8:]))


def write_png16(name, array):
    """A 16-bit PNG with numpy and zlib (Pillow can't write 16-bit RGB)."""
    height, width, channels = array.shape
    color = {3: 2, 4: 6}[channels]
    raw = b"".join(b"\x00" + array[y].astype(">u2").tobytes() for y in range(height))

    def chunk(kind, body):
        return len(body).to_bytes(4, "big") + kind + body + zlib.crc32(kind + body).to_bytes(4, "big")

    header = width.to_bytes(4, "big") + height.to_bytes(4, "big") + bytes([16, color, 0, 0, 0])
    with open(name, "wb") as f:
        f.write(b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", header) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b""))


def write_raw(name, data):
    with open(path(name), "wb") as f:
        f.write(data)


def write_expected():
    lines = [
        "// Generated by make_fixtures.py; do not edit.",
        "",
        "module images_tiff_tests",
        "",
        "struct ExpectedPage {",
        "    /// The output layout's description.",
        "    let layout: String;",
        "    /// CRC-32 of the page's pixels in that layout.",
        "    let crc: Int64;",
        "}",
        "",
        "struct Expected {",
        "    let name: String;",
        "    let width: Int64;",
        "    let height: Int64;",
        "    /// Empty when the file must fail to decode.",
        "    let pages: Array[ExpectedPage];",
        "}",
        "",
        "func fixtures() -> Array[Expected] {",
        "    [",
    ]
    entries = []
    for name in sorted(os.listdir(FIXTURES)):
        pages = EXPECTED.get(name, [])
        body = ", ".join(f'ExpectedPage(layout: "{layout}", crc: {zlib.crc32(data)})' for layout, data in pages)
        entries.append(f'        Expected(name: "{name}", width: {W}, height: {H}, pages: [{body}])')
    lines.append(",\n".join(entries))
    lines += ["    ]", "}", ""]
    with open(os.path.join(HERE, "expected.ks"), "w") as f:
        f.write("\n".join(lines))


if __name__ == "__main__":
    write_fixtures()
    write_expected()
