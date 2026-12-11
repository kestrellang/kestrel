#!/usr/bin/env python3
"""Writes the TGA fixtures and expected.ks: what each file should decode to.

Fixtures come from Pillow, ImageMagick and a small writer here for the
variants neither produces: 15 and 16-bit color, 16-bit indices, a color map
that starts past 0, right-to-left rows, run-length packets that cross rows,
and TGA 2.0 extension areas. Expected values come from the source pixels:
the output layout and the CRC-32 of its pixels (top row first). Files
starting with "x" are corrupt and must fail.

Usage: python3 lang/images-tga/tests/make_fixtures.py   (needs Pillow, numpy, ImageMagick's convert)
"""
import os
import shutil
import struct
import subprocess
import tempfile
import zlib

import numpy as np
from PIL import Image

HERE = os.path.dirname(os.path.abspath(__file__))
FIXTURES = os.path.join(HERE, "fixtures")
W, H = 37, 23

# name -> (layout, alpha mode, bytes); layout None means corrupt.
EXPECTED = {}


def pattern(channels, maximum=255, seed=0):
    y, x, c = np.meshgrid(np.arange(H), np.arange(W), np.arange(channels), indexing="ij")
    values = (x * 37 + y * 101 + c * 59 + x * y * 3 + seed * 17) % (maximum + 1)
    # Flat stretches so run-length packets get runs as well as literals.
    values[:, 5:14] = values[:, 5:6]
    return values.astype(np.uint8)


def path(name):
    return os.path.join(FIXTURES, name)


def expect(name, layout, pixels, alpha="none"):
    EXPECTED[name] = (layout, alpha, pixels.astype(np.uint8).tobytes())


def corrupt(name, data):
    with open(path(name), "wb") as f:
        f.write(data)
    EXPECTED[name] = (None, "none", b"")


def magick(name, source, *arguments):
    """Top-down: ImageMagick 6.9 writes bottom-left files with the rows
    still top first, which every reader (itself included) shows flipped."""
    with tempfile.TemporaryDirectory() as scratch:
        png = os.path.join(scratch, "source.png")
        source.save(png)
        subprocess.run(["convert", png, "-orient", "TopLeft", *arguments, path(name)], check=True)


def rle(pixels, bytes_per_pixel, cross_rows):
    """Run-length encodes pixels (a list of bytes objects in file order)."""
    rows = [pixels] if cross_rows else [pixels[i:i + W] for i in range(0, len(pixels), W)]
    out = bytearray()
    for row in rows:
        i = 0
        while i < len(row):
            run = 1
            while i + run < len(row) and run < 128 and row[i + run] == row[i]:
                run += 1
            if run >= 2:
                out.append(0x80 | (run - 1))
                out += row[i]
                i += run
                continue
            literal = 1
            while i + literal < len(row) and literal < 128 and not (i + literal + 1 < len(row) and row[i + literal] == row[i + literal + 1]):
                literal += 1
            out.append(literal - 1)
            for p in row[i:i + literal]:
                out += p
            i += literal
    return bytes(out)


def tga(name, kind, depth, pixels, descriptor=0x20, color_map=None, compress=False, cross_rows=True,
        image_id=b"", alpha_type=None):
    """Writes a TGA. `pixels` is a list of per-pixel bytes in file order;
    `color_map` is (first, entry depth, entry bytes, count)."""
    map_type, first, length, map_depth, map_bytes = 0, 0, 0, 0, b""
    if color_map is not None:
        map_type = 1
        first, map_depth, map_bytes, length = color_map
    header = struct.pack("<BBBHHBHHHHBB", len(image_id), map_type, kind | (8 if compress else 0),
                         first, length, map_depth, 0, 0, W, H, depth, descriptor)
    body = rle(pixels, len(pixels[0]), cross_rows) if compress else b"".join(pixels)
    data = header + image_id + map_bytes + body
    if alpha_type is not None:
        extension = len(data)
        data += struct.pack("<H", 495) + bytes(492) + bytes([alpha_type])
        data += struct.pack("<II", extension, 0) + b"TRUEVISION-XFILE.\x00"
    with open(path(name), "wb") as f:
        f.write(data)


def file_order(rows, top_down=True, right_to_left=False):
    """Pixels in file order from an H x W x C array, top row first."""
    if not top_down:
        rows = rows[::-1]
    if right_to_left:
        rows = rows[:, ::-1]
    return [bytes(p) for p in rows.reshape(-1, rows.shape[2])]


def bgr(rgb):
    out = rgb.copy()
    out[..., [0, 2]] = rgb[..., [2, 0]]
    return out


def widen5(v):
    return (v.astype(np.int64) << 3) | (v.astype(np.int64) >> 2)


def write_pillow():
    gray = pattern(1)
    gray_alpha = pattern(2)
    rgb = pattern(3)
    rgba = pattern(4)
    for rle_on, suffix in ((False, "raw"), (True, "rle")):
        Image.fromarray(gray[..., 0], "L").save(path(f"pillow_gray_{suffix}.tga"), rle=rle_on)
        expect(f"pillow_gray_{suffix}.tga", "gray8", gray)
        Image.fromarray(gray_alpha, "LA").save(path(f"pillow_gray_alpha_{suffix}.tga"), rle=rle_on)
        expect(f"pillow_gray_alpha_{suffix}.tga", "grayAlpha8", gray_alpha, "straight")
        Image.fromarray(rgb, "RGB").save(path(f"pillow_rgb_{suffix}.tga"), rle=rle_on)
        expect(f"pillow_rgb_{suffix}.tga", "rgb8", rgb)
        Image.fromarray(rgba, "RGBA").save(path(f"pillow_rgba_{suffix}.tga"), rle=rle_on)
        expect(f"pillow_rgba_{suffix}.tga", "rgba8", rgba, "straight")
        palette = Image.fromarray(rgb, "RGB").quantize(64)
        palette.save(path(f"pillow_palette_{suffix}.tga"), rle=rle_on)
        expect(f"pillow_palette_{suffix}.tga", "rgb8", np.array(palette.convert("RGB")))
    # Top-down rows.
    Image.fromarray(rgb, "RGB").save(path("pillow_rgb_top_down.tga"), orientation=1)
    expect("pillow_rgb_top_down.tga", "rgb8", rgb)
    # 1-bit, rows padded to bytes.
    bits = pattern(1, 1)[..., 0].astype(bool)
    Image.fromarray(bits).save(path("pillow_bilevel.tga"))
    expect("pillow_bilevel.tga", "gray8", (bits * 255)[..., None])
    # A palette with alpha (32-bit color map entries).
    p = Image.fromarray(rgba, "RGBA").quantize(32, method=Image.Quantize.FASTOCTREE)
    p.save(path("pillow_palette_alpha.tga"))
    expect("pillow_palette_alpha.tga", "rgba8", np.array(p.convert("RGBA")), "straight")


def write_magick():
    rgb = pattern(3, 255, 1)
    rgba = pattern(4, 255, 2)
    gray = pattern(1, 255, 3)
    magick("magick_rgb.tga", Image.fromarray(rgb, "RGB"))
    expect("magick_rgb.tga", "rgb8", rgb)
    magick("magick_rgb_rle.tga", Image.fromarray(rgb, "RGB"), "-compress", "RLE")
    expect("magick_rgb_rle.tga", "rgb8", rgb)
    magick("magick_rgba_rle.tga", Image.fromarray(rgba, "RGBA"), "-compress", "RLE")
    expect("magick_rgba_rle.tga", "rgba8", rgba, "straight")
    magick("magick_gray.tga", Image.fromarray(gray[..., 0], "L"), "-type", "Grayscale")
    expect("magick_gray.tga", "gray8", gray)
    few = (rgb // 64) * 85
    magick("magick_palette.tga", Image.fromarray(few, "RGB"), "-type", "Palette")
    expect("magick_palette.tga", "rgb8", few)


def write_hand():
    rgb5 = pattern(3, 31, 4)
    word = (rgb5[..., 0].astype(np.int64) << 10) | (rgb5[..., 1].astype(np.int64) << 5) | rgb5[..., 2]
    alpha_bit = pattern(1, 1, 5)[..., 0].astype(np.int64)
    wide = np.stack([widen5(rgb5[..., 0]), widen5(rgb5[..., 1]), widen5(rgb5[..., 2])], axis=-1)

    def words(values):
        return [struct.pack("<H", int(v)) for v in values.reshape(-1)]

    # 15-bit: the top bit is junk and ignored.
    tga("rgb15.tga", 2, 15, words(word | (alpha_bit << 15)), descriptor=0x20)
    expect("rgb15.tga", "rgb8", wide)
    tga("rgb16_alpha.tga", 2, 16, words(word | (alpha_bit << 15)), descriptor=0x21)
    expect("rgb16_alpha.tga", "rgba8", np.concatenate([wide, (alpha_bit * 255)[..., None]], axis=-1), "straight")
    tga("rgb16_alpha_rle.tga", 2, 16, words(word | (alpha_bit << 15)), descriptor=0x21, compress=True)
    expect("rgb16_alpha_rle.tga", "rgba8", np.concatenate([wide, (alpha_bit * 255)[..., None]], axis=-1), "straight")
    # An alpha bit that's zero everywhere is unused.
    tga("rgb16_zero_alpha.tga", 2, 16, words(word), descriptor=0x21)
    expect("rgb16_zero_alpha.tga", "rgb8", wide)

    rgba = pattern(4, 255, 6)
    bgra = rgba.copy()
    bgra[..., [0, 2]] = rgba[..., [2, 0]]
    # Bottom-up and right-to-left.
    tga("bgra_bottom_up.tga", 2, 32, file_order(bgra, top_down=False), descriptor=0x08)
    expect("bgra_bottom_up.tga", "rgba8", rgba, "straight")
    tga("bgra_right_to_left.tga", 2, 32, file_order(bgra, right_to_left=True), descriptor=0x38)
    expect("bgra_right_to_left.tga", "rgba8", rgba, "straight")
    tga("bgra_both_flipped_rle.tga", 2, 32, file_order(bgra, top_down=False, right_to_left=True), descriptor=0x18, compress=True)
    expect("bgra_both_flipped_rle.tga", "rgba8", rgba, "straight")
    # Run-length packets that run on into the next row, and an image ID.
    tga("bgra_rle_cross_rows.tga", 2, 32, file_order(bgra), descriptor=0x28, compress=True, cross_rows=True, image_id=b"made by hand")
    expect("bgra_rle_cross_rows.tga", "rgba8", rgba, "straight")
    # Zero alpha with no attribute bits: an unused channel.
    zeroed = bgra.copy()
    zeroed[..., 3] = 0
    tga("bgrx.tga", 2, 32, file_order(zeroed), descriptor=0x20)
    expect("bgrx.tga", "rgb8", rgba[..., :3])
    # The extension area decides: 0 means no alpha, 3 keeps even zeros, 4
    # is premultiplied.
    tga("ext_no_alpha.tga", 2, 32, file_order(bgra), descriptor=0x28, alpha_type=0)
    expect("ext_no_alpha.tga", "rgb8", rgba[..., :3])
    tga("ext_zero_alpha_kept.tga", 2, 32, file_order(zeroed), descriptor=0x28, alpha_type=3)
    expect("ext_zero_alpha_kept.tga", "rgba8", np.concatenate([rgba[..., :3], zeroed[..., 3:]], axis=-1), "straight")
    tga("ext_premultiplied.tga", 2, 32, file_order(bgra), descriptor=0x28, alpha_type=4)
    expect("ext_premultiplied.tga", "rgba8", rgba, "premultiplied")

    # Color maps: 16-bit indices into a map starting at 100, 15-bit and
    # 32-bit entries.
    entries = pattern(3, 255, 7).reshape(-1, 3)[:300]
    index = np.array([[((x * 37 + y * 101 + x * y) % 300) for x in range(W)] for y in range(H)])
    map24 = bytes(bgr(entries[None])[0].reshape(-1))
    tga("map16_index.tga", 1, 16, [struct.pack("<H", int(i) + 100) for i in index.reshape(-1)], color_map=(100, 24, map24, 300))
    expect("map16_index.tga", "rgb8", entries[index])
    tga("map16_index_rle.tga", 9, 16, [struct.pack("<H", int(i) + 100) for i in index.reshape(-1)], color_map=(100, 24, map24, 300), compress=True)
    expect("map16_index_rle.tga", "rgb8", entries[index])
    small = index % 200
    entries5 = pattern(3, 31, 9).reshape(-1, 3)[:200]
    map15 = b"".join(struct.pack("<H", (int(r) << 10) | (int(g) << 5) | int(b)) for r, g, b in entries5)
    tga("map15.tga", 1, 8, [bytes([int(i)]) for i in small.reshape(-1)], color_map=(0, 15, map15, 200))
    expect("map15.tga", "rgb8", np.stack([widen5(entries5[:, k]) for k in range(3)], axis=-1)[small])
    entries4 = pattern(4, 255, 10).reshape(-1, 4)[:200]
    map32 = bytes(entries4[:, [2, 1, 0, 3]].reshape(-1))
    tga("map32_rle.tga", 9, 8, [bytes([int(i)]) for i in small.reshape(-1)], color_map=(0, 32, map32, 200), compress=True, descriptor=0x28)
    expect("map32_rle.tga", "rgba8", entries4[small], "straight")

    # Gray+alpha by hand, bottom-up, run-length encoded.
    ga = pattern(2, 255, 11)
    tga("gray_alpha_rle.tga", 3, 16, file_order(ga, top_down=False), descriptor=0x08, compress=True)
    expect("gray_alpha_rle.tga", "grayAlpha8", ga, "straight")


def write_corrupt():
    rgb = pattern(3)
    tga("x_truncated.tga", 2, 24, file_order(bgr(rgb)))
    with open(path("x_truncated.tga"), "rb") as f:
        data = f.read()
    corrupt("x_truncated.tga", data[:-7])
    tga("x_truncated_rle.tga", 10, 24, file_order(bgr(rgb)), compress=True)
    with open(path("x_truncated_rle.tga"), "rb") as f:
        data = f.read()
    corrupt("x_truncated_rle.tga", data[:-3])
    entries = pattern(3).reshape(-1, 3)[:10]
    tga("x_index_outside_map.tga", 1, 8, [bytes([i % 12]) for i in range(W * H)], color_map=(0, 24, bytes(entries.reshape(-1)), 10))
    with open(path("x_index_outside_map.tga"), "rb") as f:
        corrupt("x_index_outside_map.tga", f.read())
    corrupt("x_short_map.tga", struct.pack("<BBBHHBHHHHBB", 0, 1, 1, 0, 256, 24, 0, 0, W, H, 8, 0x20) + bytes(100))


def write_expected():
    lines = [
        "// Generated by make_fixtures.py; do not edit.",
        "",
        "module images_tga_tests",
        "",
        "struct Expected {",
        "    let name: String;",
        "    /// The output layout's description; empty when the file must fail.",
        "    let layout: String;",
        "    /// \"none\", \"straight\" or \"premultiplied\".",
        "    let alpha: String;",
        "    /// CRC-32 of the pixels in that layout, top row first.",
        "    let crc: Int64;",
        "}",
        "",
        f"let fixtureWidth: Int64 = {W};",
        f"let fixtureHeight: Int64 = {H};",
        "",
        "func fixtures() -> Array[Expected] {",
        "    [",
    ]
    entries = []
    for name in sorted(EXPECTED):
        layout, alpha, data = EXPECTED[name]
        entries.append(f'        Expected(name: "{name}", layout: "{layout or ""}", alpha: "{alpha}", crc: {zlib.crc32(data) if layout else 0})')
    lines.append(",\n".join(entries))
    lines += ["    ]", "}", ""]
    with open(os.path.join(HERE, "expected.ks"), "w") as f:
        f.write("\n".join(lines))


def main():
    shutil.rmtree(FIXTURES, ignore_errors=True)
    os.makedirs(FIXTURES)
    write_pillow()
    write_magick()
    write_hand()
    write_corrupt()
    write_expected()
    print(f"wrote {len(EXPECTED)} fixtures")


if __name__ == "__main__":
    main()
