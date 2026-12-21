#!/usr/bin/env python3
"""Writes the OpenEXR fixtures and expected.ks: what each part should
decode to.

Fixtures come from the OpenEXR library (its Python bindings) covering every
compression it decodes, half, float and uint channels, gray and layered
channel sets, data windows away from the origin, decreasing line order,
tiles and several parts. Mipmapped and ripmapped tiled files are written
by a small writer here (the bindings only write level 0), and the library
must read them back. Expected values are the library's own decoding of
each file: the output layout and the CRC-32 of its float32 pixels. Files
starting with "x" must fail.

Usage: python3 lang/images-exr/tests/make_fixtures.py   (needs numpy and the OpenEXR package: pip install OpenEXR)
"""
import os
import shutil
import struct
import zlib

import numpy as np
import OpenEXR

HERE = os.path.dirname(os.path.abspath(__file__))
FIXTURES = os.path.join(HERE, "fixtures")
W, H = 45, 37

COMPRESSIONS = {
    "none": OpenEXR.NO_COMPRESSION,
    "rle": OpenEXR.RLE_COMPRESSION,
    "zips": OpenEXR.ZIPS_COMPRESSION,
    "zip": OpenEXR.ZIP_COMPRESSION,
    "piz": OpenEXR.PIZ_COMPRESSION,
    "pxr24": OpenEXR.PXR24_COMPRESSION,
    "b44": OpenEXR.B44_COMPRESSION,
    "b44a": OpenEXR.B44A_COMPRESSION,
}
LOSSY = {"pxr24", "b44", "b44a"}

# name -> list of (layout, width, height, float32 bytes); empty when corrupt.
EXPECTED = {}


def path(name):
    return os.path.join(FIXTURES, name)


def pattern(seed, height=H, width=W, dtype=np.float16):
    y, x = np.meshgrid(np.arange(height), np.arange(width), indexing="ij")
    values = ((x * 37 + y * 101 + seed * 59 + x * y * 3) % 211) / 50.0 - 1.0
    values[:, 6:20] = values[:, 6:7]              # flat stretches (B44's flat blocks)
    values[(x + seed) % 13 == 0] *= 40.0          # some bright values
    return values.astype(dtype)


def channels_of(mapping):
    return {name: OpenEXR.Channel(pixels) for name, pixels in mapping.items()}


def write(name, header, mapping):
    header = dict(header)
    header.setdefault("type", OpenEXR.scanlineimage)
    with OpenEXR.File(header, channels_of(mapping)) as f:
        f.write(path(name))


def selected(channels):
    """The decoder's channel choice, as (layout, names)."""
    names = set(channels)
    prefixes = [""] + sorted({n[:-1] for n in names if n.endswith(".R") and len(n) > 2})
    for prefix in prefixes:
        r, g, b, a, y = (prefix + c for c in "RGBAY")
        if {r, g, b} <= names:
            return ("rgbaF32", [r, g, b, a]) if a in names else ("rgbF32", [r, g, b])
        if y in names:
            return ("grayAlphaF32", [y, a]) if a in names else ("grayF32", [y])
    if len(names) == 1:
        return "grayF32", list(names)
    raise ValueError(f"no channel choice for {sorted(names)}")


def expect_from_library(name, sources=None):
    """Reads the file back with the library: each part's selected channels
    as interleaved float32. `sources` (one mapping per part) are checked
    equal when the compression is lossless."""
    f = OpenEXR.File(path(name), separate_channels=True)
    images = []
    for index, part in enumerate(f.parts):
        channels = part.channels
        layout, names = selected(channels)
        stack = np.stack([channels[n].pixels.astype(np.float32) for n in names], axis=-1)
        if sources is not None:
            for n in names:
                assert np.array_equal(channels[n].pixels, sources[index][n]), (name, n)
        images.append((layout, stack.shape[1], stack.shape[0], stack.astype("<f4").tobytes()))
    EXPECTED[name] = images


def write_compressions():
    rgba = {c: pattern(i) for i, c in enumerate("RGBA")}
    rgb_float = {c: pattern(i + 4, dtype=np.float32) * np.float32(1.000123) for i, c in enumerate("RGB")}
    for label, compression in COMPRESSIONS.items():
        name = f"rgba_half_{label}.exr"
        write(name, {"compression": compression}, rgba)
        expect_from_library(name, None if label in LOSSY else [rgba])
        name = f"rgb_float_{label}.exr"
        write(name, {"compression": compression}, rgb_float)
        expect_from_library(name, None if label == "pxr24" else [rgb_float])


def write_channel_sets():
    gray = {"Y": np.arange(W * H, dtype=np.uint32).reshape(H, W) * 977}
    write("gray_uint_piz.exr", {"compression": OpenEXR.PIZ_COMPRESSION}, gray)
    expect_from_library("gray_uint_piz.exr", [gray])
    write("gray_uint_pxr24.exr", {"compression": OpenEXR.PXR24_COMPRESSION}, gray)
    expect_from_library("gray_uint_pxr24.exr", [gray])
    gray_alpha = {"Y": pattern(10), "A": pattern(11)}
    write("gray_alpha_zip.exr", {"compression": OpenEXR.ZIP_COMPRESSION}, gray_alpha)
    expect_from_library("gray_alpha_zip.exr", [gray_alpha])
    depth = {"Z": pattern(12, dtype=np.float32)}
    write("depth_only_rle.exr", {"compression": OpenEXR.RLE_COMPRESSION}, depth)
    expect_from_library("depth_only_rle.exr", [depth])
    layered = {"diffuse.R": pattern(13), "diffuse.G": pattern(14), "diffuse.B": pattern(15), "specular.R": pattern(16)}
    write("layered_zips.exr", {"compression": OpenEXR.ZIPS_COMPRESSION}, layered)
    expect_from_library("layered_zips.exr", [layered])
    # Half colour with a float depth and a uint id: PIZ splits the 32-bit
    # channels into two 16-bit planes.
    mixed = {"R": pattern(17), "G": pattern(18), "B": pattern(19), "Z": pattern(20, dtype=np.float32),
             "id": (np.arange(W * H, dtype=np.uint32).reshape(H, W) * 2654435761 % 4294967291).astype(np.uint32)}
    for label in ("piz", "pxr24", "b44", "zip"):
        name = f"mixed_{label}.exr"
        write(name, {"compression": COMPRESSIONS[label]}, mixed)
        expect_from_library(name, None if label in LOSSY else [mixed])


def write_noise():
    """Random halves over the whole range: the 16-bit wavelet and long
    Huffman codes in PIZ."""
    rng = np.random.default_rng(7)
    bits = rng.integers(0, 0x7c00, size=(64, 96), dtype=np.uint16)
    bits |= (rng.integers(0, 2, size=(64, 96), dtype=np.uint16) << 15)
    noise = {"R": bits.view(np.float16), "G": (bits // 3).view(np.float16), "B": (bits & 0x3fff).view(np.float16)}
    write("noise_piz.exr", {"compression": OpenEXR.PIZ_COMPRESSION}, noise)
    expect_from_library("noise_piz.exr", [noise])
    small = {"R": (bits & 0x1fff).view(np.float16), "G": (bits & 0x0fff).view(np.float16), "B": (bits & 0x00ff).view(np.float16)}
    write("noise_14bit_piz.exr", {"compression": OpenEXR.PIZ_COMPRESSION}, small)
    expect_from_library("noise_14bit_piz.exr", [small])


def write_windows():
    rgb = {c: pattern(i + 21) for i, c in enumerate("RGB")}
    window = (np.array([-7, 5], np.int32), np.array([W - 8, H + 4], np.int32))
    write("window_offset_zip.exr", {"compression": OpenEXR.ZIP_COMPRESSION, "dataWindow": window}, rgb)
    expect_from_library("window_offset_zip.exr", [rgb])
    write("decreasing_piz.exr", {"compression": OpenEXR.PIZ_COMPRESSION, "lineOrder": OpenEXR.DECREASING_Y}, rgb)
    expect_from_library("decreasing_piz.exr", [rgb])


def tiles(x, y, mode=OpenEXR.ONE_LEVEL):
    t = OpenEXR.TileDescription()
    t.xSize, t.ySize, t.mode, t.roundingMode = x, y, mode, OpenEXR.ROUND_DOWN
    return t


def write_tiled():
    rgba = {c: pattern(i + 30) for i, c in enumerate("RGBA")}
    for label in ("none", "zip", "piz", "b44"):
        name = f"tiled_{label}.exr"
        write(name, {"compression": COMPRESSIONS[label], "type": OpenEXR.tiledimage, "tiles": tiles(16, 8)}, rgba)
        expect_from_library(name, None if label in LOSSY else [rgba])
    window = (np.array([3, -2], np.int32), np.array([W + 2, H - 3], np.int32))
    write("tiled_window_rle.exr", {"compression": OpenEXR.RLE_COMPRESSION, "type": OpenEXR.tiledimage, "tiles": tiles(7, 5), "dataWindow": window}, rgba)
    expect_from_library("tiled_window_rle.exr", [rgba])


def attribute(name, kind, value):
    return name.encode() + b"\0" + kind.encode() + b"\0" + struct.pack("<i", len(value)) + value


def write_levels(name, mode, round_up):
    """A tiled RGB half file with every mipmap or ripmap level, uncompressed."""
    tw, th = 16, 8
    sources = {c: pattern(i + 40) for i, c in enumerate("BGR")}
    chlist = b"".join(c.encode() + b"\0" + struct.pack("<iBBBBii", 1, 0, 0, 0, 0, 1, 1) for c in "BGR") + b"\0"
    header = b"v/1\x01" + struct.pack("<I", 2 | 0x200)
    header += attribute("channels", "chlist", chlist)
    header += attribute("compression", "compression", b"\0")
    header += attribute("dataWindow", "box2i", struct.pack("<iiii", 0, 0, W - 1, H - 1))
    header += attribute("displayWindow", "box2i", struct.pack("<iiii", 0, 0, W - 1, H - 1))
    header += attribute("lineOrder", "lineOrder", b"\0")
    header += attribute("pixelAspectRatio", "float", struct.pack("<f", 1.0))
    header += attribute("screenWindowCenter", "v2f", struct.pack("<ff", 0, 0))
    header += attribute("screenWindowWidth", "float", struct.pack("<f", 1.0))
    header += attribute("tiles", "tiledesc", struct.pack("<IIB", tw, th, mode | (16 if round_up else 0)))
    header += b"\0"

    def levels(size):
        n = int(np.ceil(np.log2(size))) if round_up else int(np.floor(np.log2(size)))
        return n + 1

    def level_size(size, level):
        s = -(-size // (1 << level)) if round_up else size // (1 << level)
        return max(s, 1)

    if mode == 1:
        n = levels(max(W, H))
        pairs = [(l, l) for l in range(n)]
    else:
        pairs = [(lx, ly) for ly in range(levels(H)) for lx in range(levels(W))]
    chunks = []
    for lx, ly in pairs:
        lw, lh = level_size(W, lx), level_size(H, ly)
        level = {c: (sources[c][:lh, :lw] if (lx, ly) == (0, 0) else np.full((lh, lw), lx * 10 + ly, np.float16)) for c in "BGR"}
        for ty in range(-(-lh // th)):
            for tx in range(-(-lw // tw)):
                y0, x0 = ty * th, tx * tw
                block = b"".join(level[c][y, x0:x0 + tw].astype("<f2").tobytes() for y in range(y0, min(y0 + th, lh)) for c in "BGR")
                chunks.append(struct.pack("<iiiii", tx, ty, lx, ly, len(block)) + block)
    offsets = []
    position = len(header) + 8 * len(chunks)
    for chunk in chunks:
        offsets.append(position)
        position += len(chunk)
    with open(path(name), "wb") as f:
        f.write(header + b"".join(struct.pack("<Q", o) for o in offsets) + b"".join(chunks))
    expect_from_library(name, [sources])


def write_multipart():
    a = {"Y": pattern(50)}
    b = {c: pattern(i + 51) for i, c in enumerate("RGB")}
    part_a = OpenEXR.Part({"compression": OpenEXR.PIZ_COMPRESSION, "type": OpenEXR.scanlineimage}, channels_of(a), "gray")
    part_b = OpenEXR.Part({"compression": OpenEXR.ZIP_COMPRESSION, "type": OpenEXR.tiledimage, "tiles": tiles(16, 16)}, channels_of(b), "color")
    with OpenEXR.File([part_a, part_b]) as f:
        f.write(path("two_parts.exr"))
    expect_from_library("two_parts.exr", [a, b])


def write_corrupt():
    rgba = {c: pattern(i) for i, c in enumerate("RGBA")}
    with open(path("rgba_half_zip.exr"), "rb") as f:
        whole = f.read()
    for name, data in (("x_truncated.exr", whole[:-40]), ("x_header_only.exr", whole[:200])):
        with open(path(name), "wb") as f:
            f.write(data)
        EXPECTED[name] = []
    # Unsupported compressions must fail cleanly.
    write("x_dwaa.exr", {"compression": OpenEXR.DWAA_COMPRESSION}, rgba)
    EXPECTED["x_dwaa.exr"] = []
    # A chunk offset past the end: the second entry of the offset table,
    # which starts 8 bytes per chunk before the first chunk.
    with open(path("rgba_half_none.exr"), "rb") as f:
        none = bytearray(f.read())
    table = len(none) - H * (8 + W * 4 * 2) - 8 * H
    assert struct.unpack_from("<Q", none, table)[0] == table + 8 * H
    struct.pack_into("<Q", none, table + 8, len(none) + 1000)
    with open(path("x_bad_offset.exr"), "wb") as f:
        f.write(bytes(none))
    EXPECTED["x_bad_offset.exr"] = []


def write_expected():
    lines = [
        "// Generated by make_fixtures.py; do not edit.",
        "",
        "module images_exr_tests",
        "",
        "struct ExpectedImage {",
        "    let layout: String;",
        "    let width: Int64;",
        "    let height: Int64;",
        "    /// CRC-32 of the float32 pixels.",
        "    let crc: Int64;",
        "}",
        "",
        "struct Expected {",
        "    let name: String;",
        "    /// One per image part; empty when the file must fail.",
        "    let images: Array[ExpectedImage];",
        "}",
        "",
        "func fixtures() -> Array[Expected] {",
        "    [",
    ]
    entries = []
    for name in sorted(EXPECTED):
        inner = ", ".join(f'ExpectedImage(layout: "{layout}", width: {w}, height: {h}, crc: {zlib.crc32(data)})' for layout, w, h, data in EXPECTED[name])
        entries.append(f'        Expected(name: "{name}", images: [{inner}])')
    lines.append(",\n".join(entries))
    lines += ["    ]", "}", ""]
    with open(os.path.join(HERE, "expected.ks"), "w") as f:
        f.write("\n".join(lines))


def main():
    shutil.rmtree(FIXTURES, ignore_errors=True)
    os.makedirs(FIXTURES)
    write_compressions()
    write_channel_sets()
    write_noise()
    write_windows()
    write_tiled()
    write_levels("mipmap_down.exr", 1, False)
    write_levels("mipmap_up.exr", 1, True)
    write_levels("ripmap_down.exr", 2, False)
    write_multipart()
    write_corrupt()
    write_expected()
    print(f"wrote {len(EXPECTED)} fixtures")


if __name__ == "__main__":
    main()
