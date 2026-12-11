#!/usr/bin/env python3
"""Writes the PNM fixtures and expected.ks: what each image should decode to.

Fixtures come from Pillow, ImageMagick and hand-written bytes (for the
variants neither writes: odd maximum values, comments, concatenated images,
big-endian PFM). Expected values come from the source samples: each image's
output layout and the CRC-32 of its pixels in that layout (samples scaled to
255 or 65535, 16-bit little-endian, floats little-endian float32, top row
first). Files starting with "x" are corrupt and must fail.

Usage: python3 lang/images-pnm/tests/make_fixtures.py   (needs Pillow, numpy, ImageMagick's convert)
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
W, H = 37, 23

# name -> (width, height, [(layout, bytes)]); no images means corrupt.
EXPECTED = {}


def pattern(channels, maximum=255, seed=0):
    y, x, c = np.meshgrid(np.arange(H), np.arange(W), np.arange(channels), indexing="ij")
    return ((x * 37 + y * 101 + c * 59 + x * y * 3 + seed * 17) % (maximum + 1)).astype(np.int64)


def path(name):
    return os.path.join(FIXTURES, name)


def scaled(samples, maximum, wide):
    """The decoder's output bytes for `samples` with maxval `maximum`."""
    target = 65535 if wide else 255
    values = (samples * target + maximum // 2) // maximum
    return values.astype("<u2").tobytes() if wide else values.astype(np.uint8).tobytes()


def layout_name(channels, wide):
    base = {1: "gray", 2: "grayAlpha", 3: "rgb", 4: "rgba"}[channels]
    return base + ("16" if wide else "8")


def expect(name, *images, width=W, height=H):
    EXPECTED[name] = (width, height, list(images))


def expect_samples(name, samples, maximum):
    wide = maximum > 255
    expect(name, (layout_name(samples.shape[2], wide), scaled(samples, maximum, wide)))


def write(name, data):
    with open(path(name), "wb") as f:
        f.write(data)


def raw_header(magic, maximum):
    return f"{magic}\n{W} {H}\n{maximum}\n".encode()


def raw_body(samples, maximum):
    return samples.astype(">u2" if maximum > 255 else np.uint8).tobytes()


def plain_body(samples):
    flat = samples.reshape(-1)
    lines = [" ".join(str(v) for v in flat[i:i + 17]) for i in range(0, len(flat), 17)]
    return ("\n".join(lines) + "\n").encode()


def pam(samples, maximum, tuple_type):
    header = f"P7\nWIDTH {W}\nHEIGHT {H}\nDEPTH {samples.shape[2]}\nMAXVAL {maximum}\nTUPLTYPE {tuple_type}\nENDHDR\n"
    return header.encode() + raw_body(samples, maximum)


def magick(name, source, *arguments):
    with tempfile.TemporaryDirectory() as scratch:
        png = os.path.join(scratch, "source.png")
        source.save(png)
        subprocess.run(["convert", png, *arguments, path(name)], check=True)


def bits():
    """A bitmap: True is black."""
    y, x = np.meshgrid(np.arange(H), np.arange(W), indexing="ij")
    return ((x * 3 + y * 5 + x * y) % 7) < 3


def bitmap_expected(black):
    return np.where(black, 0, 255).astype(np.uint8).tobytes()


def floats(channels):
    return (pattern(channels, 96) / 8.0 - 2.0).astype(np.float32)


def float_expected(values):
    return values.astype("<f4").tobytes()


def pfm(values, little):
    magic = "PF" if values.shape[2] == 3 else "Pf"
    scale = "-1.0" if little else "1.0"
    rows = values[::-1].astype("<f4" if little else ">f4")
    return f"{magic}\n{W} {H}\n{scale}\n".encode() + rows.tobytes()


def write_bitmaps():
    black = bits()
    want = ("gray8", bitmap_expected(black))
    Image.fromarray(~black).convert("1").save(path("p4_pillow.pbm"))
    expect("p4_pillow.pbm", want)
    magick("p1_magick.pbm", Image.fromarray(~black).convert("1"), "-compress", "none")
    expect("p1_magick.pbm", want)
    # Plain bits may run together; rows here aren't split at the width.
    digits = "".join("1" if b else "0" for b in black.reshape(-1))
    write("p1_packed.pbm", f"P1\n# comment\n{W} {H}\n".encode() + "\n".join(digits[i:i + 50] for i in range(0, len(digits), 50)).encode())
    expect("p1_packed.pbm", want)


def write_samples():
    gray = pattern(1)
    rgb = pattern(3)
    Image.fromarray(gray[:, :, 0].astype(np.uint8), "L").save(path("p5_pillow.pgm"))
    expect_samples("p5_pillow.pgm", gray, 255)
    Image.fromarray(rgb.astype(np.uint8), "RGB").save(path("p6_pillow.ppm"))
    expect_samples("p6_pillow.ppm", rgb, 255)
    magick("p2_magick.pgm", Image.fromarray(gray[:, :, 0].astype(np.uint8), "L"), "-compress", "none")
    expect_samples("p2_magick.pgm", gray, 255)
    magick("p3_magick.ppm", Image.fromarray(rgb.astype(np.uint8), "RGB"), "-compress", "none")
    expect_samples("p3_magick.ppm", rgb, 255)

    gray16 = pattern(1, 65535, 1) * 13 % 65536
    rgb16 = pattern(3, 65535, 2) * 29 % 65536
    Image.fromarray(gray16[:, :, 0].astype(np.int32), "I").save(path("p5_16_pillow.pgm"))
    expect_samples("p5_16_pillow.pgm", gray16, 65535)
    write("p6_16.ppm", raw_header("P6", 65535) + raw_body(rgb16, 65535))
    expect_samples("p6_16.ppm", rgb16, 65535)
    magick("p6_16_magick.ppm", Image.fromarray(rgb.astype(np.uint8), "RGB"), "-depth", "16")
    expect_samples("p6_16_magick.ppm", rgb * 257, 65535)

    # Maximum values other than 255 and 65535 are scaled.
    for maximum in (1, 15, 100, 1000, 4095):
        samples = pattern(3, maximum, maximum)
        write(f"p6_max{maximum}.ppm", raw_header("P6", maximum) + raw_body(samples, maximum))
        expect_samples(f"p6_max{maximum}.ppm", samples, maximum)
    samples = pattern(1, 1000, 5)
    write("p2_max1000.pgm", raw_header("P2", 1000) + plain_body(samples))
    expect_samples("p2_max1000.pgm", samples, 1000)

    # Comments in the header, a CRLF, tabs.
    write("comments.pgm", f"P5 # magic\r\n# whole line\n{W}\t{H} # size\n255\n".encode() + raw_body(gray, 255))
    expect_samples("comments.pgm", gray, 255)


def write_pam():
    names = {1: "GRAYSCALE", 2: "GRAYSCALE_ALPHA", 3: "RGB", 4: "RGB_ALPHA"}
    for depth, tuple_type in names.items():
        samples = pattern(depth, 255, depth)
        write(f"pam_{depth}.pam", pam(samples, 255, tuple_type))
        expect_samples(f"pam_{depth}.pam", samples, 255)
        wide = pattern(depth, 65535, depth) * 31 % 65536
        write(f"pam_{depth}_16.pam", pam(wide, 65535, tuple_type))
        expect_samples(f"pam_{depth}_16.pam", wide, 65535)
    black_white = pattern(1, 1, 3)
    write("pam_blackandwhite.pam", pam(black_white, 1, "BLACKANDWHITE"))
    expect_samples("pam_blackandwhite.pam", black_white, 1)
    rgba = pattern(4)
    magick("pam_magick.pam", Image.fromarray(rgba.astype(np.uint8), "RGBA"))
    expect_samples("pam_magick.pam", rgba, 255)


def write_floats():
    gray = floats(1)
    rgb = floats(3)
    Image.fromarray(gray[:, :, 0], "F").save(path("pf_gray_pillow.pfm"))
    expect("pf_gray_pillow.pfm", ("grayF32", float_expected(gray)))
    write("pf_rgb_little.pfm", pfm(rgb, True))
    expect("pf_rgb_little.pfm", ("rgbF32", float_expected(rgb)))
    write("pf_rgb_big.pfm", pfm(rgb, False))
    expect("pf_rgb_big.pfm", ("rgbF32", float_expected(rgb)))


def write_multiple():
    first = pattern(1, 255, 7)
    second = pattern(1, 255, 8)
    write("two.pgm", raw_header("P5", 255) + raw_body(first, 255) + raw_header("P5", 255) + raw_body(second, 255) + b"\n")
    expect("two.pgm", ("gray8", scaled(first, 255, False)), ("gray8", scaled(second, 255, False)))


def write_corrupt():
    rgb = pattern(3)
    whole = raw_header("P6", 255) + raw_body(rgb, 255)
    write("x_truncated.ppm", whole[:-5])
    write("x_max0.pgm", raw_header("P5", 0) + raw_body(pattern(1), 255))
    write("x_max70000.pgm", raw_header("P5", 70000) + raw_body(pattern(1), 255))
    write("x_plain_above_max.pgm", raw_header("P2", 15) + b"3 16 2\n")
    write("x_bad_bit.pbm", f"P1\n{W} {H}\n0 1 2\n".encode())
    write("x_pam_depth5.pam", b"P7\nWIDTH 2\nHEIGHT 2\nDEPTH 5\nMAXVAL 255\nENDHDR\n" + bytes(20))
    write("x_pam_no_end.pam", b"P7\nWIDTH 2\nHEIGHT 2\nDEPTH 1\nMAXVAL 255\n")
    write("x_pfm_short.pfm", pfm(floats(3), True)[:-1])
    for name in ("x_truncated.ppm", "x_max0.pgm", "x_max70000.pgm", "x_plain_above_max.pgm", "x_bad_bit.pbm", "x_pam_depth5.pam", "x_pam_no_end.pam", "x_pfm_short.pfm"):
        expect(name)


def write_expected():
    lines = [
        "// Generated by make_fixtures.py; do not edit.",
        "",
        "module images_pnm_tests",
        "",
        "struct ExpectedImage {",
        "    /// The output layout's description.",
        "    let layout: String;",
        "    /// CRC-32 of the image's pixels in that layout.",
        "    let crc: Int64;",
        "}",
        "",
        "struct Expected {",
        "    let name: String;",
        "    let width: Int64;",
        "    let height: Int64;",
        "    /// Empty when the file must fail to decode.",
        "    let images: Array[ExpectedImage];",
        "}",
        "",
        "func fixtures() -> Array[Expected] {",
        "    [",
    ]
    entries = []
    for name in sorted(EXPECTED):
        width, height, images = EXPECTED[name]
        inner = ", ".join(f'ExpectedImage(layout: "{layout}", crc: {zlib.crc32(data)})' for layout, data in images)
        entries.append(f'        Expected(name: "{name}", width: {width}, height: {height}, images: [{inner}])')
    lines.append(",\n".join(entries))
    lines += ["    ]", "}", ""]
    with open(os.path.join(HERE, "expected.ks"), "w") as f:
        f.write("\n".join(lines))


def main():
    shutil.rmtree(FIXTURES, ignore_errors=True)
    os.makedirs(FIXTURES)
    write_bitmaps()
    write_samples()
    write_pam()
    write_floats()
    write_multiple()
    write_corrupt()
    write_expected()
    print(f"wrote {len(EXPECTED)} fixtures")


if __name__ == "__main__":
    main()
