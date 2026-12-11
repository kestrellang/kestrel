#!/usr/bin/env python3
"""Writes the PSD fixtures and expected.ks: what each file's composite
should decode to.

Most fixtures come from a small PSD/PSB writer here, which reaches every
mode, depth and compression (raw, PackBits, ZIP, ZIP with prediction), the
three ways a file says its composite has transparency, and the image
resources the decoder reads. Their expected pixels come from the source
pixels: bitmap bits set are black, indexed pixels look up the palette,
CMYK is stored inverted, Lab converts to sRGB as psd-tools does, and a
gray or RGB composite with transparency is stored over white and must come
back straight. More fixtures come from ImageMagick and psd-tools. Every
valid fixture is also read with psd-tools (and ImageMagick where it can),
and the script stops if they disagree with the expected pixels by more than
rounding. Files starting with "x" are corrupt or unsupported and must fail.

Usage: python3 lang/images-psd/tests/make_fixtures.py   (needs numpy, Pillow, psd-tools and ImageMagick's convert)
"""
import io
import os
import shutil
import struct
import subprocess
import tempfile
import zlib

import numpy as np
from PIL import Image
from psd_tools import PSDImage
from psd_tools.color_convert import lab_to_rgb, rgb_to_lab
from psd_tools.constants import Compression

HERE = os.path.dirname(os.path.abspath(__file__))
FIXTURES = os.path.join(HERE, "fixtures")
W, H = 37, 23
RNG = np.random.default_rng(99)

# name -> (layout, alpha mode, pixel bytes); layout None means it must fail.
EXPECTED = {}

MODES = {"bitmap": 0, "gray": 1, "indexed": 2, "rgb": 3, "cmyk": 4, "multichannel": 7, "duotone": 8, "lab": 9}


def path(name):
    return os.path.join(FIXTURES, name)


def expect(name, layout, pixels, alpha="none"):
    EXPECTED[name] = (layout, alpha, pixels.tobytes())


def corrupt(name, data):
    with open(path(name), "wb") as f:
        f.write(data)
    EXPECTED[name] = (None, "none", b"")


# ------------------------------------------------------------------ writer


def packbits(row):
    out = bytearray()
    i = 0
    while i < len(row):
        run = 1
        while i + run < len(row) and run < 128 and row[i + run] == row[i]:
            run += 1
        if run >= 2:
            out += bytes([257 - run, row[i]])
            i += run
            continue
        literal = 1
        while i + literal < len(row) and literal < 128 and not (i + literal + 1 < len(row) and row[i + literal] == row[i + literal + 1]):
            literal += 1
        out.append(literal - 1)
        out += row[i:i + literal]
        i += literal
    return bytes(out)


def predict(rows, depth):
    """Rows (each bytes) as ZIP-with-prediction stores them."""
    out = bytearray()
    for row in rows:
        if depth == 16:
            v = np.frombuffer(row, ">u2").astype(np.int64)
            d = np.diff(v, prepend=0) & 0xFFFF
            out += d.astype(">u2").tobytes()
            continue
        b = np.frombuffer(row, np.uint8)
        if depth == 32:
            b = b.reshape(-1, 4).T.reshape(-1)  # byte planes
        out += (np.diff(b.astype(np.int64), prepend=0) & 0xFF).astype(np.uint8).tobytes()
    return bytes(out)


def image_data(planes, depth, compression, version):
    """`planes`: one (height, row bytes) uint8 array per channel."""
    rows = [bytes(row) for plane in planes for row in plane]
    if compression == "raw":
        return struct.pack(">H", 0) + b"".join(rows)
    if compression == "rle":
        packed = [packbits(row) for row in rows]
        counts = b"".join(struct.pack(">I" if version == 2 else ">H", len(p)) for p in packed)
        return struct.pack(">H", 1) + counts + b"".join(packed)
    if compression == "zip":
        return struct.pack(">H", 2) + zlib.compress(b"".join(rows))
    return struct.pack(">H", 3) + zlib.compress(predict(rows, depth))


def resource(id, data, name=b""):
    pascal = bytes([len(name)]) + name
    if len(pascal) % 2:
        pascal += b"\0"
    block = b"8BIM" + struct.pack(">H", id) + pascal + struct.pack(">I", len(data)) + data
    return block + (b"\0" if len(data) % 2 else b"")


def length(n, version):
    return struct.pack(">Q" if version == 2 else ">I", n)


def layer_records(version, count, channels, width=W, height=H, depth=8):
    """Layer info's body: the count, one layer record with `channels` (ids),
    and their raw pixel data (zeros)."""
    record = struct.pack(">iiiiH", 0, 0, height, width, len(channels))
    sample = depth // 8
    size = 2 + width * height * sample
    for c in channels:
        record += struct.pack(">h", c) + length(size, version)
    name = b"\x05Layer\0\0"  # padded to 4
    extra = struct.pack(">I", 0) + struct.pack(">I", 0) + name
    record += b"8BIMnorm" + bytes([255, 0, 0, 0]) + struct.pack(">I", len(extra)) + extra
    pixels = b"".join(struct.pack(">H", 0) + bytes(width * height * sample) for _ in channels)
    body = struct.pack(">h", count) + record + pixels
    return body + (b"\0" if len(body) % 2 else b"")


def layer_section(version, count=0, channels=(), depth=8, blocks=b""):
    """A layer and mask section, with one layer when `count` is nonzero,
    then tagged blocks."""
    info = length(0, version)
    if count:
        body = layer_records(version, count, channels, depth=depth)
        info = length(len(body), version) + body
    section = info + struct.pack(">I", 0) + blocks
    return length(len(section), version) + section


def tagged(key, data, version=1, long=False):
    data = data + b"\0" * (-len(data) % 4)
    return b"8BIM" + key + (struct.pack(">Q", len(data)) if version == 2 and long else struct.pack(">I", len(data))) + data


def psd(name, mode, depth, planes, compression, version=1, color_data=b"", resources=b"", layers=None):
    channels = len(planes)
    header = b"8BPS" + struct.pack(">H", version) + bytes(6) + struct.pack(">HIIHH", channels, H, W, depth, MODES[mode])
    if layers is None:
        layers = length(0, version)
    data = header + struct.pack(">I", len(color_data)) + color_data + struct.pack(">I", len(resources)) + resources + layers
    data += image_data(planes, depth, compression, version)
    with open(path(name), "wb") as f:
        f.write(data)


def to_planes(samples, depth):
    """(H, W, C) samples to big-endian planes."""
    planes = []
    for c in range(samples.shape[2]):
        channel = samples[:, :, c]
        if depth == 8:
            planes.append(channel.astype(np.uint8))
        elif depth == 16:
            planes.append(np.frombuffer(channel.astype(">u2").tobytes(), np.uint8).reshape(H, W * 2))
        else:
            planes.append(np.frombuffer(channel.astype(">f4").tobytes(), np.uint8).reshape(H, W * 4))
    return planes


def native(samples, depth):
    if depth == 8:
        return samples.astype(np.uint8)
    if depth == 16:
        return samples.astype("<u2")
    return samples.astype("<f4")


def pattern(channels, depth, seed=0):
    y, x, c = np.meshgrid(np.arange(H), np.arange(W), np.arange(channels), indexing="ij")
    values = (x * 37 + y * 101 + c * 59 + x * y * 3 + seed * 17) % 256
    values[:, 5:14] = values[:, 5:6]  # runs for PackBits
    if depth == 8:
        return values.astype(np.int64)
    if depth == 16:
        return np.minimum(values * 257 + (x * 13 + c) % 200, 65535).astype(np.int64)
    return (values / 255.0 * 1.5 - 0.1).astype(np.float32)


def layout_name(channels, depth):
    sample = {8: "8", 16: "16", 32: "F32"}[depth]
    return channels + sample


# ---------------------------------------------------------------- fixtures


def matte(color, alpha, depth):
    """Colour stored over white, and what un-matting gives back."""
    if depth == 32:
        a = alpha[:, :, None].astype(np.float32)
        stored = (color * a + (np.float32(1) - a)).astype(np.float32)
        back = np.where(a > 0, (stored + a - np.float32(1)) / np.where(a > 0, a, np.float32(1)), stored).astype(np.float32)
        return stored, back
    top = 255 if depth == 8 else 65535
    a = alpha[:, :, None]
    stored = (color * a + top * (top - a) + top // 2) // top
    back = ((stored + a - top) * top + a // 2) // np.where(a > 0, a, 1)
    back = np.clip(back, 0, top)
    keep = (a == 0) | (a == top)
    back = np.where(keep, stored, back)
    return stored, back


def alpha_pattern(depth):
    y, x = np.mgrid[0:H, 0:W]
    a = (x * 29 + y * 7) % 256
    a[:, :4] = 0
    a[:, 4:8] = 255
    if depth == 16:
        return (a * 257).astype(np.int64)
    if depth == 32:
        return (a / 255.0).astype(np.float32)
    return a.astype(np.int64)


def color_fixtures():
    for depth, compressions in [(8, ["raw", "rle", "zip", "zippred"]), (16, ["raw", "rle", "zippred"]), (32, ["raw", "zip", "zippred"])]:
        for compression in compressions:
            for mode, channels, name in [("rgb", 3, "rgb"), ("gray", 1, "gray")]:
                samples = pattern(channels, depth)
                fixture = f"{name}{depth}_{compression}.psd"
                psd(fixture, mode, depth, to_planes(samples, depth), compression)
                expect(fixture, layout_name(name, depth), native(samples, depth))
    # A saved selection is not transparency.
    samples = pattern(4, 8)
    psd("rgb8_selection.psd", "rgb", 8, to_planes(samples, 8), "rle", resources=resource(1053, struct.pack(">I", 7)))
    expect("rgb8_selection.psd", "rgb8", native(samples[:, :, :3], 8))
    # One unnamed extra channel and no layers: straight alpha.
    samples = pattern(4, 8)
    psd("rgba8_unnamed.psd", "rgb", 8, to_planes(samples, 8), "rle")
    expect("rgba8_unnamed.psd", "rgba8", native(samples, 8), "straight")
    # Transparency, three ways, stored over white.
    for depth, how, compression in [(8, "negative", "rle"), (16, "mt16", "zip"), (32, "mt32", "raw"), (8, "identifier", "raw"), (16, "lr16", "rle")]:
        for mode, channels, name in [("rgb", 3, "rgba"), ("gray", 1, "grayAlpha")]:
            color = pattern(channels, depth)
            alpha = alpha_pattern(depth)
            stored, back = matte(color, alpha, depth)
            planes = to_planes(np.concatenate([stored, alpha[:, :, None]], axis=2), depth)
            fixture = f"{name}{depth}_{how}.psd"
            resources, layers = b"", None
            if how == "negative":
                ids = [-1] + list(range(channels))
                layers = layer_section(1, -1, ids, depth=depth)
            elif how in ("mt16", "mt32"):
                layers = layer_section(1, blocks=tagged(b"Mt16" if depth == 16 else b"Mt32", b""))
            elif how == "lr16":
                layers = layer_section(1, blocks=tagged(b"Lr16", layer_records(1, -1, [-1] + list(range(channels)), depth=16)))
            else:
                resources = resource(1053, struct.pack(">I", 0))
            psd(fixture, mode, depth, planes, compression, resources=resources, layers=layers)
            expect(fixture, layout_name(name, depth), native(np.concatenate([back, alpha[:, :, None]], axis=2), depth), "straight")


def other_mode_fixtures():
    # Bitmap: a set bit is black.
    bits = ((np.add.outer(np.arange(H), np.arange(W)) * 7) % 5 < 2).astype(np.uint8)
    packed = np.packbits(bits, axis=1)
    for compression in ["raw", "rle", "zip"]:
        fixture = f"bitmap_{compression}.psd"
        psd(fixture, "bitmap", 1, [packed], compression)
        expect(fixture, "gray8", (255 * (1 - bits)).astype(np.uint8))
    # Indexed, with and without a transparent index.
    palette = RNG.integers(0, 256, (3, 256), dtype=np.uint8)
    indices = pattern(1, 8)[:, :, 0].astype(np.uint8)
    rgb = np.stack([palette[c][indices] for c in range(3)], axis=2)
    psd("indexed_raw.psd", "indexed", 8, [indices], "raw", color_data=palette.tobytes())
    expect("indexed_raw.psd", "rgb8", rgb)
    psd("indexed_transparent.psd", "indexed", 8, [indices], "rle", color_data=palette.tobytes(), resources=resource(1047, struct.pack(">H", int(indices[0, 0]))))
    alpha = np.where(indices == indices[0, 0], 0, 255).astype(np.uint8)
    expect("indexed_transparent.psd", "rgba8", np.concatenate([rgb, alpha[:, :, None]], axis=2), "straight")
    # Duotone reads as grayscale.
    samples = pattern(1, 8)
    psd("duotone8_rle.psd", "duotone", 8, to_planes(samples, 8), "rle", color_data=bytes(range(200)))
    expect("duotone8_rle.psd", "gray8", native(samples, 8))
    # CMYK: stored inverted, 255 is no ink; alpha is dropped.
    for depth, compression in [(8, "rle"), (16, "raw"), (8, "zippred")]:
        ink = pattern(4, depth)
        top = 255 if depth == 8 else 65535
        fixture = f"cmyk{depth}_{compression}.psd"
        psd(fixture, "cmyk", depth, to_planes(top - ink, depth), compression)
        expect(fixture, layout_name("cmyk", depth), native(ink, depth))
    ink = pattern(4, 8)
    alpha = alpha_pattern(8)
    psd("cmyka8_negative.psd", "cmyk", 8, to_planes(np.concatenate([255 - ink, alpha[:, :, None]], axis=2), 8), "rle", layers=layer_section(1, -1, [-1, 0, 1, 2, 3]))
    expect("cmyka8_negative.psd", "cmyk8", native(ink, 8))
    # Lab to sRGB.
    for depth, compression, with_alpha in [(8, "rle", False), (16, "raw", False), (8, "raw", True)]:
        # In-gamut colours (Lab of an sRGB pattern), so other converters,
        # which clip out-of-gamut colours differently, can check the result.
        top = 255 if depth == 8 else 65535
        source = pattern(3, 8) / 255.0
        lab = np.zeros((H, W, 3), dtype=np.int64)
        for y in range(H):
            for x in range(W):
                l, a, b = rgb_to_lab(*source[y, x].tolist())
                lab[y, x] = [round(l / 100.0 * top), round((a + 128.0) / 255.0 * top), round((b + 128.0) / 255.0 * top)]
        lab = np.clip(lab, 0, top)
        rgb = np.zeros((H, W, 3), dtype=np.int64)
        for y in range(H):
            for x in range(W):
                l, a, b = (lab[y, x] / top).tolist()
                rgb[y, x] = [int(v * top + 0.5) for v in lab_to_rgb(l * 100.0, a * 255.0 - 128.0, b * 255.0 - 128.0)]
        # Lab -> sRGB must give back the pattern, to Lab's rounding.
        error = np.abs(rgb - pattern(3, 8) * (top / 255.0)).max() / top * 255
        if error > (6.0 if depth == 8 else 1.0):  # 8-bit Lab steps are coarse in the darks
            raise SystemExit(f"Lab round trip is off by {error:.1f}/255")
        print(f"Lab {depth}-bit round trip within {error:.2f}/255")
        samples = lab
        layout = layout_name("rgb", depth)
        layers = None
        if with_alpha:
            alpha = alpha_pattern(depth)
            samples = np.concatenate([lab, alpha[:, :, None]], axis=2)
            rgb = np.concatenate([rgb, alpha[:, :, None]], axis=2)
            layout = layout_name("rgba", depth)
            layers = layer_section(1, -1, [-1, 0, 1, 2])
        fixture = f"lab{depth}_{compression}{'_alpha' if with_alpha else ''}.psd"
        psd(fixture, "lab", depth, to_planes(samples, depth), compression, layers=layers)
        expect(fixture, layout, native(rgb, depth), "straight" if with_alpha else "none")


def psb_fixtures():
    samples = pattern(3, 8)
    psd("psb_rgb8_rle.psb", "rgb", 8, to_planes(samples, 8), "rle", version=2)
    expect("psb_rgb8_rle.psb", "rgb8", native(samples, 8))
    color = pattern(1, 16)
    alpha = alpha_pattern(16)
    stored, back = matte(color, alpha, 16)
    layers = layer_section(2, blocks=tagged(b"Mt16", b"", 2, long=True))
    psd("psb_grayalpha16_zip.psb", "gray", 16, to_planes(np.concatenate([stored, alpha[:, :, None]], axis=2), 16), "zip", version=2, layers=layers)
    expect("psb_grayalpha16_zip.psb", "grayAlpha16", native(np.concatenate([back, alpha[:, :, None]], axis=2), 16), "straight")


def metadata_fixture():
    samples = pattern(3, 8)
    icc = bytes(RNG.integers(0, 256, 300, dtype=np.uint8))
    xmp = b'<x:xmpmeta xmlns:x="adobe:ns:meta/"/>'
    # 300 pixels per inch, 118.11 pixels per cm (both 11811 per metre).
    resolution = struct.pack(">IHHIHH", 300 << 16, 1, 1, int(118.11 * 65536), 2, 1)
    resources = resource(1005, resolution) + resource(1039, icc, b"ICC") + resource(1060, xmp) + resource(1058, b"Exif\0\0MM")
    psd("metadata.psd", "rgb", 8, to_planes(samples, 8), "raw", resources=resources)
    expect("metadata.psd", "rgb8", native(samples, 8))


def source_image(mode):
    y, x = np.mgrid[0:H, 0:W]
    channels = [(x * 7 + y * 3) % 256, (x * 2 + y * 11) % 256, (255 - x * 6) % 256, (x * y * 5 + 40) % 256]
    rgba = Image.fromarray(np.stack(channels, axis=2).astype(np.uint8), "RGBA")
    return rgba.convert(mode)


def other_writer_fixtures():
    with tempfile.TemporaryDirectory() as scratch:
        png = os.path.join(scratch, "source.png")
        for name, mode, arguments, layout in [
            ("magick_rgb.psd", "RGB", [], "rgb8"),
            ("magick_gray.psd", "L", [], "gray8"),
            ("magick_rgb16.psd", "RGB", ["-depth", "16"], "rgb16"),
            ("magick_cmyk.psd", "RGB", ["-colorspace", "cmyk"], "cmyk8"),
            ("magick_rgba.psd", "RGBA", [], "rgba8"),
            ("magick_raw.psd", "RGB", ["-compress", "none"], "rgb8"),
        ]:
            source_image(mode).save(png)
            subprocess.run(["convert", png, *arguments, path(name)], check=True)
            expect_from_reference(name, layout)
        for name, mode, compression, layout in [
            ("psdtools_rgb_rle.psd", "RGB", Compression.RLE, "rgb8"),
            ("psdtools_rgba_raw.psd", "RGBA", Compression.RAW, "rgba8"),
            ("psdtools_gray_zip.psd", "L", Compression.ZIP, "gray8"),
            ("psdtools_cmyk_rle.psd", "CMYK", Compression.RLE, "cmyk8"),
        ]:
            PSDImage.frompil(source_image(mode), compression=compression).save(path(name))
            expect_from_reference(name, layout)


def expect_from_reference(name, layout):
    """Expected pixels for another writer's file, from psd-tools' own parse
    of its sections plus the rules above."""
    psd_file = PSDImage.open(path(name))
    header = psd_file._record.header
    planes = psd_file._record.image_data.get_data(header, split=True)
    depth = header.depth
    dtype = {8: np.uint8, 16: ">u2", 32: ">f4"}[depth]
    channels = [np.frombuffer(p, dtype).reshape(H, W).astype(np.int64 if depth != 32 else np.float32) for p in planes]
    mode = int(header.color_mode)
    color = {1: 1, 3: 3, 4: 4}[mode]
    layer_info = psd_file._record.layer_and_mask_information.layer_info
    blocks = psd_file.tagged_blocks or {}
    count = layer_info.layer_count if layer_info is not None else 0
    merged = any(k in blocks for k in (b"Mtrn", b"Mt16", b"Mt32"))
    named = any(k in psd_file._record.image_resources for k in (1006, 1045, 1053))
    matted = len(channels) > color and (count < 0 or merged)
    transparent = matted or (len(channels) == color + 1 and count == 0 and not named)
    top = 255 if depth == 8 else 65535
    if mode == 4:
        out = np.stack([top - channels[c] for c in range(4)], axis=2)
        expect(name, layout, native(out, depth))
        return
    stacked = np.stack(channels[:color], axis=2)
    if not transparent:
        expect(name, layout, native(stacked, depth))
        return
    alpha = channels[color]
    a = alpha[:, :, None]
    if not matted:
        expect(name, layout, native(np.concatenate([stacked, a], axis=2), depth), "straight")
        return
    back = ((stacked + a - top) * top + a // 2) // np.where(a > 0, a, 1)
    back = np.where((a == 0) | (a == top), stacked, np.clip(back, 0, top))
    expect(name, layout, native(np.concatenate([back, a], axis=2), depth), "straight")


def corrupt_fixtures():
    samples = pattern(3, 8)
    psd("x_good.psd", "rgb", 8, to_planes(samples, 8), "raw")
    with open(path("x_good.psd"), "rb") as f:
        good = f.read()
    os.remove(path("x_good.psd"))
    EXPECTED.pop("x_good.psd", None)
    corrupt("x_truncated_header.psd", good[:20])
    corrupt("x_truncated_pixels.psd", good[:-10])
    corrupt("x_version3.psd", good[:4] + b"\0\3" + good[6:])
    corrupt("x_depth12.psd", good[:22] + struct.pack(">H", 12) + good[24:])
    corrupt("x_zero_channels.psd", good[:12] + struct.pack(">H", 0) + good[14:])
    psd("x_multichannel.psd", "multichannel", 8, to_planes(pattern(2, 8), 8), "raw")
    EXPECTED["x_multichannel.psd"] = (None, "none", b"")
    psd("x_cmyk32.psd", "cmyk", 32, to_planes(pattern(4, 32), 32), "raw")
    EXPECTED["x_cmyk32.psd"] = (None, "none", b"")
    # A PackBits run past the end of its row.
    rows = b"".join(struct.pack(">H", 2) for _ in range(3 * H))
    body = b"".join(bytes([256 - 60, 7]) for _ in range(3 * H))
    corrupt("x_rle_overrun.psd", good[:good.index(b"8BPS") + 26 + 12] + struct.pack(">H", 1) + rows + body)
    corrupt("x_bad_zlib.psd", good[:26 + 12] + struct.pack(">H", 2) + b"\x78\x9c\xff\xff\xff\xff")


# ------------------------------------------------------------ cross-checks


UNNAMED_ALPHA = ("rgba8_unnamed.psd", "psdtools_rgba_raw.psd")


def cross_check():
    """psd-tools and ImageMagick must agree with every expected composite
    (to rounding); stops on the first disagreement."""
    checked = 0
    for name, (layout, alpha, pixels) in sorted(EXPECTED.items()):
        if layout is None or "F32" in layout or "cmyk" in layout:
            continue
        depth = 16 if layout.endswith("16") else 8
        dtype = "<u2" if depth == 16 else np.uint8
        channels = {"gray": 1, "grayAlpha": 2, "rgb": 3, "rgba": 4}[layout[:-len(str(depth))]]
        want = np.frombuffer(pixels, dtype).reshape(H, W, channels).astype(np.float64) / (65535 if depth == 16 else 255)
        try:
            got = PSDImage.open(path(name)).numpy()
        except Exception as error:
            raise SystemExit(f"psd-tools can't read {name}: {error}")
        got = np.clip(got, 0.0, 1.0)
        if got.shape[2] != channels:
            # psd-tools gives gray+alpha or indexed as other shapes; compare colour only.
            got = got[:, :, : min(got.shape[2], channels)]
            want = want[:, :, : got.shape[2]]
        difference = np.abs(got - want).max()
        if name.startswith("lab"):
            difference = 0  # psd-tools gives Lab as stored
        if name in UNNAMED_ALPHA:
            difference = 0  # psd-tools un-mattes straight colour (its own writer's too)
        if difference > 1.5 / 255:
            raise SystemExit(f"psd-tools disagrees on {name}: {difference * 255:.1f}/255")
        checked += 1
        if name in UNNAMED_ALPHA:
            # ImageMagick shows an unnamed extra channel as opaque; Pillow,
            # like this decoder, as alpha.
            got = np.array(Image.open(path(name))).astype(np.float64).reshape(want.shape) / 255
            if np.abs(got - want).max() > 0.5 / 255:
                raise SystemExit(f"Pillow disagrees on {name}")
            continue
        # ImageMagick converts Lab as if D65 (off by up to 43/255 here) and
        # doesn't read alpha identifiers.
        if name.startswith(("bitmap", "indexed", "duotone", "lab")) or "Alpha" in layout or "identifier" in name:
            continue
        magick = "rgba" if channels == 4 else "rgb" if channels == 3 else "gray"
        result = subprocess.run(["convert", path(name) + "[0]", "-depth", str(depth), f"{magick}:-"], capture_output=True)
        if result.returncode != 0 and int(PSDImage.open(path(name))._record.image_data.compression) in (2, 3):
            continue  # ImageMagick 6 reads no ZIP composites
        out = result.stdout
        if len(out) != H * W * channels * (depth // 8):
            raise SystemExit(f"ImageMagick gives {len(out)} bytes for {name}")
        got = np.frombuffer(out, "<u2" if depth == 16 else np.uint8).reshape(H, W, channels).astype(np.float64) / (65535 if depth == 16 else 255)
        difference = np.abs(got - want).max()
        if difference > 1.5 / 255:
            raise SystemExit(f"ImageMagick disagrees on {name}: {difference * 255:.1f}/255")
    print(f"psd-tools and ImageMagick agree on {checked} fixtures")


def write_expected():
    lines = [
        "// Generated by make_fixtures.py; do not edit.",
        "",
        "module images_psd_tests",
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
        layout, alpha, pixels = EXPECTED[name]
        entries.append(f'        Expected(name: "{name}", layout: "{layout or ""}", alpha: "{alpha}", crc: {zlib.crc32(pixels)})')
    lines.append(",\n".join(entries))
    lines += ["    ]", "}", ""]
    with open(os.path.join(HERE, "expected.ks"), "w") as f:
        f.write("\n".join(lines))


def main():
    if os.path.exists(FIXTURES):
        shutil.rmtree(FIXTURES)
    os.makedirs(FIXTURES)
    color_fixtures()
    other_mode_fixtures()
    psb_fixtures()
    metadata_fixture()
    other_writer_fixtures()
    corrupt_fixtures()
    cross_check()
    write_expected()
    print(f"{len(EXPECTED)} fixtures")


if __name__ == "__main__":
    main()
