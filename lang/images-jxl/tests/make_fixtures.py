#!/usr/bin/env python3
"""Writes the JPEG XL fixtures and expected.ks: what ImageInfo.probe should
report for each.

Real files come from libjxl through imagecodecs and pillow-jxl-plugin
(containers with EXIF and XMP). Header-only files come from a bit writer
here, to reach what encoders rarely write: every orientation, intrinsic
sizes, previews and animation headers, sizes that use each U32 selector or
an aspect ratio, unusual bit depths, extra channels with names, spot
colours and colour filter arrays, premultiplied alpha, and every colour
encoding (P3 with either white point, BT.2100 with PQ or HLG, custom
primaries, gamma, ICC). Containers are also cut into jxlp boxes inside the
headers. Every valid file is checked against libjxl's own reading of its
headers (libjxl_info.py) before expected.ks is written. Files starting
with "x" must fail.

Usage: python3 lang/images-jxl/tests/make_fixtures.py   (needs imagecodecs, pillow-jxl-plugin, numpy and libjxl.so)
"""
import os
import shutil
import struct
import sys
import zlib

import imagecodecs
import numpy as np
import pillow_jxl  # noqa: F401  (registers the JPEG XL plugin)
from PIL import Image

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import libjxl_info  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
FIXTURES = os.path.join(HERE, "fixtures")
RNG = np.random.default_rng(11)

EXPECTED = {}


def path(name):
    return os.path.join(FIXTURES, name)


def write(name, data):
    with open(path(name), "wb") as f:
        f.write(data)


def expect(name, width, height, layout, alpha="none", orientation=1, color=(1, 13), exif=None, xmp=None):
    EXPECTED[name] = dict(width=width, height=height, layout=layout, alpha=alpha, orientation=orientation, color=color, exif=exif, xmp=xmp)


# --------------------------------------------------------------- bit writer


class Bits:
    """Least significant bit first, as JPEG XL headers are packed."""

    def __init__(self):
        self.bits = []

    def put(self, value, count):
        for i in range(count):
            self.bits.append((value >> i) & 1)

    def flag(self, value):
        self.put(1 if value else 0, 1)

    def u32(self, choices, value):
        """`choices`: four (bits, offset) pairs; picks the first that fits."""
        for selector, (bits, offset) in enumerate(choices):
            if 0 <= value - offset < (1 << bits) or (bits == 0 and value == offset):
                self.put(selector, 2)
                self.put(value - offset, bits)
                return
        raise ValueError(f"{value} doesn't fit {choices}")

    def enum(self, value):
        self.u32([(0, 0), (0, 1), (4, 2), (6, 18)], value)

    def tobytes(self):
        padded = self.bits + [0] * (-len(self.bits) % 8)
        return bytes(sum(padded[i + k] << k for k in range(8)) for i in range(0, len(padded), 8))


RATIOS = [(1, 1), (12, 10), (4, 3), (3, 2), (16, 9), (5, 4), (2, 1)]
SIZE = [(9, 1), (13, 1), (18, 1), (30, 1)]


def size_header(b, width, height):
    ratio = next((i + 1 for i, (n, d) in enumerate(RATIOS) if height * n // d == width), 0)
    small = height <= 256 and height % 8 == 0 and (ratio != 0 or (width <= 256 and width % 8 == 0))
    b.flag(small)
    if small:
        b.put(height // 8 - 1, 5)
    else:
        b.u32(SIZE, height)
    b.put(ratio, 3)
    if ratio == 0:
        if small:
            b.put(width // 8 - 1, 5)
        else:
            b.u32(SIZE, width)


def bit_depth(b, bits, exponent=0):
    b.flag(exponent > 0)
    if exponent:
        b.u32([(0, 32), (0, 16), (0, 24), (6, 1)], bits)
        b.put(exponent - 1, 4)
    else:
        b.u32([(0, 8), (0, 10), (0, 12), (6, 1)], bits)


def extra_channel(b, kind, bits=8, name=b"", premultiplied=False):
    if kind == 0 and bits == 8 and not name and not premultiplied:
        b.flag(True)  # all_default
        return
    b.flag(False)
    b.enum(kind)
    bit_depth(b, bits)
    b.u32([(0, 0), (0, 3), (0, 4), (3, 1)], 0)
    b.u32([(0, 0), (4, 0), (5, 16), (10, 48)], len(name))
    for c in name:
        b.put(c, 8)
    if kind == 0:
        b.flag(premultiplied)
    if kind == 2:
        for _ in range(4):
            b.put(0x3C00, 16)  # 1.0 as a half float
    if kind == 5:
        b.u32([(0, 1), (2, 0), (4, 3), (8, 19)], 1)


def custom_xy(b, x, y):
    def packed(v):
        return 2 * v if v >= 0 else -2 * v - 1
    for v in (x, y):
        b.u32([(19, 0), (19, 524288), (20, 1048576), (21, 2097152)], packed(v))


def color_encoding(b, space=0, white=1, primaries=1, transfer=13, gamma=None, icc=False):
    if (space, white, primaries, transfer, gamma, icc) == (0, 1, 1, 13, None, False):
        b.flag(True)
        return
    b.flag(False)
    b.flag(icc)
    b.enum(space)
    if icc:
        return
    if space != 2:
        b.enum(white)
        if white == 2:
            custom_xy(b, 312700, 329000)
    if space not in (1, 2):
        b.enum(primaries)
        if primaries == 2:
            custom_xy(b, 640000, 330000)
            custom_xy(b, 300000, 600000)
            custom_xy(b, 150000, 60000)
    if space != 2:
        b.flag(gamma is not None)
        if gamma is not None:
            b.put(gamma, 24)
        else:
            b.enum(transfer)
    b.enum(1)  # relative rendering intent


def header_file(width, height, orientation=1, bits=8, exponent=0, extras=(), xyb=True, color=None,
                intrinsic=None, preview=False, animation=False, default=False):
    """A codestream holding only headers (signature, SizeHeader,
    ImageMetadata, transform data), then zeros."""
    b = Bits()
    b.put(0xFF, 8)
    b.put(0x0A, 8)
    size_header(b, width, height)
    if default:
        b.flag(True)
    else:
        b.flag(False)
        extra = orientation != 1 or intrinsic or preview or animation
        b.flag(extra)
        if extra:
            b.put(orientation - 1, 3)
            b.flag(intrinsic is not None)
            if intrinsic:
                size_header(b, *intrinsic)
            b.flag(preview)
            if preview:
                b.flag(False)
                b.u32([(6, 1), (8, 65), (10, 321), (12, 1345)], 40)
                b.put(0, 3)
                b.u32([(6, 1), (8, 65), (10, 321), (12, 1345)], 70)
            b.flag(animation)
            if animation:
                b.u32([(0, 100), (0, 1000), (10, 1), (30, 1)], 1000)
                b.u32([(0, 1), (0, 1001), (8, 1), (10, 1)], 1)
                b.u32([(0, 0), (3, 0), (16, 0), (32, 0)], 0)
                b.flag(False)
        bit_depth(b, bits, exponent)
        b.flag(True)  # 16-bit buffers suffice
        b.u32([(0, 0), (0, 1), (4, 2), (12, 1)], len(extras))
        for e in extras:
            extra_channel(b, *e)
        b.flag(xyb)
        color_encoding(b, **(color or {}))
        if extra:
            b.flag(True)  # default tone mapping
        b.u32([(0, 0), (0, 0), (0, 0), (0, 0)], 0)  # no extensions
    b.flag(True)  # default transform data
    return b.tobytes() + bytes(64)


# ---------------------------------------------------------------- fixtures


def header_fixtures():
    write("hdr_default.jxl", header_file(100, 75, default=True))
    expect("hdr_default.jxl", 100, 75, "rgb8")
    write("hdr_small.jxl", header_file(64, 40))
    expect("hdr_small.jxl", 64, 40, "rgb8")
    write("hdr_large.jxl", header_file(70001, 3))
    expect("hdr_large.jxl", 70001, 3, "rgb8")
    write("hdr_ratio_16_9.jxl", header_file(1920, 1080))
    expect("hdr_ratio_16_9.jxl", 1920, 1080, "rgb8")
    for o in range(1, 9):
        write(f"hdr_orientation_{o}.jxl", header_file(33, 21, orientation=o))
        expect(f"hdr_orientation_{o}.jxl", 33, 21, "rgb8", orientation=o)
    write("hdr_preview_animation.jxl", header_file(30, 20, intrinsic=(60, 40), preview=True, animation=True, bits=10, color=dict(space=1)))
    expect("hdr_preview_animation.jxl", 30, 20, "gray16", color=(1, 13))
    write("hdr_6bit.jxl", header_file(30, 20, bits=6))
    expect("hdr_6bit.jxl", 30, 20, "rgb8")
    write("hdr_12bit.jxl", header_file(30, 20, bits=12))
    expect("hdr_12bit.jxl", 30, 20, "rgb16")
    write("hdr_float16_premultiplied.jxl", header_file(30, 20, bits=16, exponent=5, extras=[(0, 16, b"", True)], color=dict(transfer=8)))
    expect("hdr_float16_premultiplied.jxl", 30, 20, "rgbaF32", alpha="premultiplied", color=(1, 8))
    write("hdr_extra_channels.jxl", header_file(30, 20, extras=[(1, 8, b"depth"), (2, 8, b"spot"), (5, 8, b""), (0, 8, b"alpha")]))
    expect("hdr_extra_channels.jxl", 30, 20, "rgba8", alpha="straight")
    write("hdr_no_alpha_extras.jxl", header_file(30, 20, extras=[(3, 8, b"selection" * 4)]))
    expect("hdr_no_alpha_extras.jxl", 30, 20, "rgb8")
    write("hdr_gray_gamma.jxl", header_file(30, 20, color=dict(space=1, gamma=4545455)))
    expect("hdr_gray_gamma.jxl", 30, 20, "gray8", color=(1, 4))
    write("hdr_display_p3.jxl", header_file(30, 20, color=dict(primaries=11)))
    expect("hdr_display_p3.jxl", 30, 20, "rgb8", color=(12, 13))
    write("hdr_dci_p3.jxl", header_file(30, 20, color=dict(white=11, primaries=11, transfer=17)))
    expect("hdr_dci_p3.jxl", 30, 20, "rgb8", color=(11, 17))
    write("hdr_2100_pq.jxl", header_file(30, 20, bits=16, color=dict(primaries=9, transfer=16)))
    expect("hdr_2100_pq.jxl", 30, 20, "rgb16", color=(9, 16))
    write("hdr_2100_hlg.jxl", header_file(30, 20, bits=10, color=dict(primaries=9, transfer=18)))
    expect("hdr_2100_hlg.jxl", 30, 20, "rgb16", color=(9, 18))
    write("hdr_custom_linear.jxl", header_file(30, 20, color=dict(white=2, primaries=2, transfer=8)))
    expect("hdr_custom_linear.jxl", 30, 20, "rgb8", color=(2, 8))
    write("hdr_icc_gray.jxl", header_file(30, 20, color=dict(space=1, icc=True)))
    expect("hdr_icc_gray.jxl", 30, 20, "gray8", color=(1, 13))


def picture(channels, dtype=np.uint8, maximum=255, height=23, width=37):
    y, x = np.mgrid[0:height, 0:width]
    planes = [(x * 5 + y * 2) % 256, (y * 8) % 256, (255 - x * 4) % 256, ((x + y) * 9) % 256]
    data = np.stack(planes[:channels], axis=2).astype(np.float64) / 255 * maximum
    return data.astype(dtype)


def real_fixtures():
    write("libjxl_rgb8.jxl", imagecodecs.jpegxl_encode(picture(3), level=90))
    expect("libjxl_rgb8.jxl", 37, 23, "rgb8")
    write("libjxl_rgba8_lossless.jxl", imagecodecs.jpegxl_encode(picture(4), lossless=True))
    expect("libjxl_rgba8_lossless.jxl", 37, 23, "rgba8", alpha="straight")
    write("libjxl_gray8.jxl", imagecodecs.jpegxl_encode(picture(1)[:, :, 0], lossless=True))
    expect("libjxl_gray8.jxl", 37, 23, "gray8")
    write("libjxl_gray16.jxl", imagecodecs.jpegxl_encode(picture(1, np.uint16, 65535)[:, :, 0]))
    expect("libjxl_gray16.jxl", 37, 23, "gray16", color=(1, 8))
    write("libjxl_float.jxl", imagecodecs.jpegxl_encode(picture(3, np.float32, 1.0)))
    expect("libjxl_float.jxl", 37, 23, "rgbF32", color=(1, 8))
    exif = Image.Exif()
    exif[0x010F] = "Kestrel"
    tiff = exif.tobytes()[6:]
    xmp = b'<x:xmpmeta xmlns:x="adobe:ns:meta/"/>'
    Image.fromarray(picture(3)).save(path("container_metadata.jxl"), exif=tiff, xmp=xmp, use_container=True)
    expect("container_metadata.jxl", 37, 23, "rgb8", exif=tiff, xmp=xmp)


def jxl_box(kind, body):
    return struct.pack(">I4s", 8 + len(body), kind) + body


SIGNATURE = bytes([0, 0, 0, 12, 0x4A, 0x58, 0x4C, 0x20, 0x0D, 0x0A, 0x87, 0x0A])
FTYP = jxl_box(b"ftyp", b"jxl " + bytes(4) + b"jxl ")


def container_fixtures():
    stream = header_file(33, 21, orientation=6, extras=[(0, 8, b"", True)])
    # Split inside the headers: 3 bytes, 2 bytes, the rest.
    parts = [stream[:3], stream[3:5], stream[5:]]
    body = b"".join(jxl_box(b"jxlp", struct.pack(">I", i | (0x80000000 if i == 2 else 0)) + p) for i, p in enumerate(parts))
    write("container_jxlp_split.jxl", SIGNATURE + FTYP + body)
    expect("container_jxlp_split.jxl", 33, 21, "rgba8", alpha="premultiplied", orientation=6)
    # A codestream box declared longer than the file: the headers are there.
    whole = SIGNATURE + FTYP + struct.pack(">I4s", 8 + len(stream) + 1000, b"jxlc") + stream
    write("container_cut_short.jxl", whole)
    expect("container_cut_short.jxl", 33, 21, "rgba8", alpha="premultiplied", orientation=6)
    # Exif with an offset to its TIFF header, and a 64-bit box size around
    # a real codestream. libjxl 0.7 (libjxl_info.py) rejects 64-bit box
    # sizes, so imagecodecs' newer libjxl checks this one by decoding it.
    tiff = Image.Exif()
    tiff[0x0110] = "Model"
    tiff = tiff.tobytes()[6:]
    exif = jxl_box(b"Exif", struct.pack(">I", 4) + b"junk" + tiff)
    real = imagecodecs.jpegxl_encode(picture(4), lossless=True)
    large = struct.pack(">I4sQ", 1, b"jxlc", 16 + len(real)) + real
    write("container_large_box.jxl", SIGNATURE + FTYP + exif + large)
    assert imagecodecs.jpegxl_decode(SIGNATURE + FTYP + exif + large).shape == (23, 37, 4)
    expect("container_large_box.jxl", 37, 23, "rgba8", alpha="straight", exif=tiff)


def corrupt_fixtures():
    for name, data in [
        ("x_truncated_header.jxl", bytes([0xFF, 0x0A, 0x01])),
        ("x_container_no_codestream.jxl", SIGNATURE + FTYP + jxl_box(b"xml ", b"<x/>")),
        ("x_container_bad_box.jxl", SIGNATURE + FTYP + struct.pack(">I4s", 4, b"jxlc")),
        ("x_codestream_bad_signature.jxl", SIGNATURE + FTYP + jxl_box(b"jxlc", b"\x00\x00" + bytes(20))),
    ]:
        write(name, data)
        EXPECTED[name] = dict(layout=None)


# ------------------------------------------------------------ cross-checks

TRANSFER = {1: 1, 2: 2, 8: 8, 13: 13, 16: 16, 17: 17, 18: 18}


def cross_check():
    """libjxl must read each valid file's headers as expected."""
    for name, want in sorted(EXPECTED.items()):
        if want["layout"] is None or name == "container_large_box.jxl":
            continue
        with open(path(name), "rb") as f:
            basic, color = libjxl_info.info(f.read())
        layout = want["layout"]
        assert (basic.xsize, basic.ysize) == (want["width"], want["height"]), (name, basic.xsize, basic.ysize)
        assert basic.orientation == want["orientation"], (name, basic.orientation)
        gray = layout.startswith("gray")
        assert basic.num_color_channels == (1 if gray else 3), name
        has_alpha = layout in ("rgba8", "rgba16", "rgbaF32", "grayAlpha8", "grayAlpha16")
        assert (basic.alpha_bits > 0) == has_alpha, name
        assert bool(basic.alpha_premultiplied) == (want["alpha"] == "premultiplied"), name
        if layout.endswith("F32"):
            assert basic.exponent_bits_per_sample > 0, name
        else:
            assert (basic.bits_per_sample > 8) == layout.endswith("16"), (name, basic.bits_per_sample)
        if color is None:
            continue  # an ICC profile
        primaries, transfer = want["color"]
        if color.gamma and color.transfer_function == 65535:
            got_transfer = {round(1 / 2.2, 6): 4, round(1 / 2.8, 6): 5, 1.0: 8}.get(round(color.gamma, 6), 2)
        else:
            got_transfer = color.transfer_function
        assert got_transfer == transfer, (name, color.transfer_function, color.gamma)
        if not gray:
            got_primaries = {1: 1, 2: 2, 9: 9, 11: 11}[color.primaries]
            if got_primaries == 11 and color.white_point == 1:
                got_primaries = 12
            if color.white_point == 2:
                got_primaries = 2
            assert got_primaries == primaries, (name, color.primaries, color.white_point)
    print("libjxl agrees on every valid fixture")


def crc(data):
    return -1 if data is None else zlib.crc32(data)


def write_expected():
    lines = [
        "// Generated by make_fixtures.py; do not edit.",
        "",
        "module images_jxl_tests",
        "",
        "struct Expected {",
        "    let name: String;",
        "    let width: Int64;",
        "    let height: Int64;",
        "    /// The layout decoding would give; empty when probing must fail.",
        "    let layout: String;",
        "    let alpha: String;",
        "    let orientation: Int64;",
        "    let primaries: Int64;",
        "    let transfer: Int64;",
        "    /// CRC-32 of the EXIF (TIFF bytes) and XMP; -1 when absent.",
        "    let exif: Int64;",
        "    let xmp: Int64;",
        "}",
        "",
        "func fixtures() -> Array[Expected] {",
        "    [",
    ]
    entries = []
    for name in sorted(EXPECTED):
        e = EXPECTED[name]
        if e["layout"] is None:
            entries.append(f'        Expected(name: "{name}", width: 0, height: 0, layout: "", alpha: "none", orientation: 1, primaries: 0, transfer: 0, exif: -1, xmp: -1)')
            continue
        entries.append(
            f'        Expected(name: "{name}", width: {e["width"]}, height: {e["height"]}, layout: "{e["layout"]}", alpha: "{e["alpha"]}", '
            f'orientation: {e["orientation"]}, primaries: {e["color"][0]}, transfer: {e["color"][1]}, exif: {crc(e["exif"])}, xmp: {crc(e["xmp"])})')
    lines.append(",\n".join(entries))
    lines += ["    ]", "}", ""]
    with open(os.path.join(HERE, "expected.ks"), "w") as f:
        f.write("\n".join(lines))


def main():
    if os.path.exists(FIXTURES):
        shutil.rmtree(FIXTURES)
    os.makedirs(FIXTURES)
    header_fixtures()
    real_fixtures()
    container_fixtures()
    corrupt_fixtures()
    cross_check()
    write_expected()
    print(f"{len(EXPECTED)} fixtures")


if __name__ == "__main__":
    main()
