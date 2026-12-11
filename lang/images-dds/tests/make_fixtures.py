#!/usr/bin/env python3
"""Writes the DDS fixtures and expected.ks: what each file should decode to.

Block-compressed fixtures hold seeded random blocks, so they reach every
BC6H and BC7 mode and both BC1 modes. Their expected pixels come from bcdec
(https://github.com/iOrange/bcdec, MIT or public domain), compiled here
from the header named by $BCDEC; BC4 and BC5 signed use its precise float
path. Uncompressed fixtures are expected from the bit-mask arithmetic (each
channel scaled to 8 or 16 bits with rounding). There are also cube maps,
arrays, volumes and mipmap chains, files written by Pillow and ImageMagick,
and corrupt files (names starting with "x") that must fail.

Every element, cube face or volume slice decodes as one image at level 0;
expected.ks lists the CRC-32 of each one's pixels in the output layout.

Usage: BCDEC=/path/to/bcdec.h python3 lang/images-dds/tests/make_fixtures.py
       (needs a C compiler, Pillow, numpy and ImageMagick's convert)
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
RNG = np.random.default_rng(1234)

# name -> (width, height, layout, alpha mode, [pixel bytes per image]); layout None means corrupt.
EXPECTED = {}

HARNESS = r"""
#include <stdio.h>
#include <stdlib.h>
#define BCDEC_IMPLEMENTATION
#include "bcdec.h"
/* harness <kind> <blocks across> <blocks down>: blocks on stdin, pixels of
   the padded image on stdout (RGBA8, R8, RG8, or floats). */
int main(int argc, char** argv) {
    int kind = atoi(argv[1]), bw = atoi(argv[2]), bh = atoi(argv[3]);
    int blockSize = (kind == 1 || kind == 4 || kind == 5) ? 8 : 16;
    int pixel = 4;
    if (kind == 4) pixel = 1;
    if (kind == 6) pixel = 2;
    if (kind == 5) pixel = 4;
    if (kind == 7) pixel = 8;
    if (kind == 8 || kind == 9) pixel = 12;
    size_t inSize = (size_t)bw * bh * blockSize;
    unsigned char* in = malloc(inSize);
    if (fread(in, 1, inSize, stdin) != inSize) return 1;
    int pitch = bw * 4 * pixel;
    unsigned char* out = calloc((size_t)pitch * bh * 4, 1);
    for (int y = 0; y < bh; y++) for (int x = 0; x < bw; x++) {
        unsigned char* src = in + ((size_t)y * bw + x) * blockSize;
        unsigned char* dst = out + (size_t)y * 4 * pitch + (size_t)x * 4 * pixel;
        switch (kind) {
            case 1: bcdec_bc1(src, dst, pitch); break;
            case 2: bcdec_bc2(src, dst, pitch); break;
            case 3: bcdec_bc3(src, dst, pitch); break;
#ifdef BCDEC_BC4BC5_PRECISE
            case 5: bcdec_bc4_float(src, dst, pitch / 4, 1); break;
            case 7: bcdec_bc5_float(src, dst, pitch / 4, 1); break;
#else
            case 4: bcdec_bc4(src, dst, pitch); break;
            case 6: bcdec_bc5(src, dst, pitch); break;
#endif
            case 8: bcdec_bc6h_float(src, dst, pitch / 4, 0); break;
            case 9: bcdec_bc6h_float(src, dst, pitch / 4, 1); break;
            case 10: bcdec_bc7(src, dst, pitch); break;
        }
    }
    fwrite(out, 1, (size_t)pitch * bh * 4, stdout);
    return 0;
}
"""

BLOCK_BYTES = {1: 8, 2: 16, 3: 16, 4: 8, 5: 8, 6: 16, 7: 16, 8: 16, 9: 16, 10: 16}
# Kind -> (output layout, channels the harness writes, its numpy dtype).
BLOCK_LAYOUT = {
    1: ("rgba8", 4, np.uint8), 2: ("rgba8", 4, np.uint8), 3: ("rgba8", 4, np.uint8),
    4: ("gray8", 1, np.uint8), 5: ("grayF32", 1, np.float32),
    6: ("rgb8", 2, np.uint8), 7: ("rgbF32", 2, np.float32),
    8: ("rgbF32", 3, np.float32), 9: ("rgbF32", 3, np.float32), 10: ("rgba8", 4, np.uint8),
}
HARNESSES = {}


def build_harnesses(scratch):
    header = os.environ.get("BCDEC")
    if not header or not os.path.exists(header):
        raise SystemExit("set BCDEC to the path of bcdec.h")
    shutil.copy(header, os.path.join(scratch, "bcdec.h"))
    source = os.path.join(scratch, "harness.c")
    with open(source, "w") as f:
        f.write(HARNESS)
    for precise in (False, True):
        binary = os.path.join(scratch, "precise" if precise else "plain")
        flags = ["-DBCDEC_BC4BC5_PRECISE"] if precise else []
        subprocess.run(["cc", "-O1", *flags, source, "-o", binary, "-lm"], check=True)
        HARNESSES[precise] = binary


def reference(kind, blocks, width, height):
    """bcdec's pixels for `blocks`, cropped and in the decoder's layout."""
    bw, bh = (width + 3) // 4, (height + 3) // 4
    binary = HARNESSES[kind in (5, 7)]
    out = subprocess.run([binary, str(kind), str(bw), str(bh)], input=bytes(blocks), capture_output=True, check=True).stdout
    layout, channels, dtype = BLOCK_LAYOUT[kind]
    pixels = np.frombuffer(out, dtype=dtype).reshape(bh * 4, bw * 4, channels)[:height, :width]
    if channels == 2:  # BC5 has no blue: it decodes as 0.
        pixels = np.concatenate([pixels, np.zeros(pixels.shape[:2] + (1,), dtype)], axis=2)
    if layout == "rgbF32":  # bcdec reads signed BC5 into -1..1 already; nothing else to do.
        pass
    return layout, pixels.tobytes()


def path(name):
    return os.path.join(FIXTURES, name)


def write(name, data):
    with open(path(name), "wb") as f:
        f.write(data)


def expect(name, width, height, layout, images, alpha="none"):
    EXPECTED[name] = (width, height, layout, alpha, images)


def corrupt(name, data):
    write(name, data)
    EXPECTED[name] = (0, 0, None, "none", [])


def fourcc(text):
    return struct.unpack("<I", text.encode())[0]


def header(width, height, pf_flags, code=0, bits=0, masks=(0, 0, 0, 0), levels=0, depth=0, caps2=0, linear=0):
    flags = 0x1007 | (0x20000 if levels else 0) | (0x800000 if depth else 0)
    data = b"DDS " + struct.pack("<7I", 124, flags, height, width, linear, depth, levels)
    data += b"\0" * 44
    data += struct.pack("<8I", 32, pf_flags, code, bits, *masks)
    caps = 0x1000 | (0x400008 if levels else 0) | (8 if caps2 else 0)
    data += struct.pack("<5I", caps, caps2, 0, 0, 0)
    return data


def dx10(width, height, dxgi, levels=0, array=1, cube=False, alpha_mode=0, depth=0):
    dimension = 4 if depth else 3
    caps2 = 0x200000 if depth else 0
    data = header(width, height, 4, fourcc("DX10"), levels=levels, depth=depth, caps2=caps2)
    data += struct.pack("<5I", dxgi, dimension, 4 if cube else 0, array, alpha_mode)
    return data


def mip_sizes(width, height, levels):
    sizes = []
    for _ in range(levels):
        sizes.append((width, height))
        width, height = max(1, width // 2), max(1, height // 2)
    return sizes


def random_blocks(kind, width, height):
    count = ((width + 3) // 4) * ((height + 3) // 4)
    return RNG.integers(0, 256, count * BLOCK_BYTES[kind], dtype=np.uint8).tobytes()


# ---------------------------------------------------------------- BC blocks

DXGI_KIND = {71: 1, 72: 1, 74: 2, 75: 2, 77: 3, 78: 3, 80: 4, 81: 5, 83: 6, 84: 7, 95: 8, 96: 9, 98: 10, 99: 10}
LEGACY_KIND = {"DXT1": 1, "DXT2": 2, "DXT3": 2, "DXT4": 3, "DXT5": 3, "ATI1": 4, "BC4U": 4, "BC4S": 5, "ATI2": 6, "BC5U": 6, "BC5S": 7}


def alpha_of(layout, premultiplied=False):
    if layout not in ("rgba8", "rgba16", "rgbaF32", "grayAlpha8", "grayAlpha16"):
        return "none"
    return "premultiplied" if premultiplied else "straight"


def block_fixtures():
    bw, bh = 61, 45  # 16 x 12 blocks, with partial blocks at the edges
    for dxgi, kind in DXGI_KIND.items():
        blocks = random_blocks(kind, bw, bh)
        layout, pixels = reference(kind, blocks, bw, bh)
        name = f"dx10_{dxgi}_bc{kind_name(kind)}.dds"
        write(name, dx10(bw, bh, dxgi) + blocks)
        expect(name, bw, bh, layout, [pixels], alpha_of(layout))
    for code, kind in LEGACY_KIND.items():
        blocks = random_blocks(kind, bw, bh)
        layout, pixels = reference(kind, blocks, bw, bh)
        name = f"legacy_{code.lower()}.dds"
        write(name, header(bw, bh, 4, fourcc(code)) + blocks)
        expect(name, bw, bh, layout, [pixels], alpha_of(layout, code in ("DXT2", "DXT4")))
    # BC7 with premultiplied alpha marked in the DX10 header.
    blocks = random_blocks(10, bw, bh)
    layout, pixels = reference(10, blocks, bw, bh)
    write("dx10_bc7_premultiplied.dds", dx10(bw, bh, 98, alpha_mode=2) + blocks)
    expect("dx10_bc7_premultiplied.dds", bw, bh, layout, [pixels], "premultiplied")
    # Smaller than one block, and one block wide.
    for (w, h) in [(1, 1), (3, 2), (4, 9)]:
        blocks = random_blocks(1, w, h)
        layout, pixels = reference(1, blocks, w, h)
        name = f"tiny_{w}x{h}.dds"
        write(name, header(w, h, 4, fourcc("DXT1")) + blocks)
        expect(name, w, h, layout, [pixels], "straight")


def kind_name(kind):
    return {1: "1", 2: "2", 3: "3", 4: "4", 5: "4s", 6: "5", 7: "5s", 8: "6h", 9: "6hs", 10: "7"}[kind]


def structure_fixtures():
    # Mip chain on a size that isn't a multiple of 4: only level 0 is read.
    levels = mip_sizes(W, H, 6)
    data = header(W, H, 4, fourcc("DXT5"), levels=len(levels))
    first = None
    for (w, h) in levels:
        blocks = random_blocks(3, w, h)
        first = first or reference(3, blocks, w, h)
        data += blocks
    write("mipmaps_dxt5.dds", data)
    expect("mipmaps_dxt5.dds", W, H, "rgba8", [first[1]], "straight")
    # DX10 cube map with mipmaps: six faces.
    data = dx10(16, 16, 98, levels=3, cube=True)
    faces = []
    for _ in range(6):
        for level, (w, h) in enumerate(mip_sizes(16, 16, 3)):
            blocks = random_blocks(10, w, h)
            if level == 0:
                faces.append(reference(10, blocks, w, h)[1])
            data += blocks
    write("cube_bc7.dds", data)
    expect("cube_bc7.dds", 16, 16, "rgba8", faces, "straight")
    # Legacy cube map with three of six faces, uncompressed BGRA.
    caps2 = 0x200 | 0x400 | 0x1000 | 0x8000  # +X, +Y, -Z
    data = header(8, 8, 0x41, bits=32, masks=(0xFF0000, 0xFF00, 0xFF, 0xFF000000), caps2=caps2)
    faces = []
    for _ in range(3):
        bgra = RNG.integers(0, 256, (8, 8, 4), dtype=np.uint8)
        data += bgra.tobytes()
        faces.append(bgra[:, :, [2, 1, 0, 3]].tobytes())
    write("cube_partial.dds", data)
    expect("cube_partial.dds", 8, 8, "rgba8", faces, "straight")
    # DX10 array of three BC1 textures with mipmaps.
    data = dx10(20, 12, 71, levels=2, array=3)
    images = []
    for _ in range(3):
        for level, (w, h) in enumerate(mip_sizes(20, 12, 2)):
            blocks = random_blocks(1, w, h)
            if level == 0:
                images.append(reference(1, blocks, w, h)[1])
            data += blocks
    write("array_bc1.dds", data)
    expect("array_bc1.dds", 20, 12, "rgba8", images, "straight")
    # Volume: three slices, then a mip level of one slice.
    data = header(6, 5, 0x40, bits=24, masks=(0xFF0000, 0xFF00, 0xFF, 0), levels=2, depth=3, caps2=0x200000)
    slices = []
    for _ in range(3):
        bgr = RNG.integers(0, 256, (5, 6, 3), dtype=np.uint8)
        data += bgr.tobytes()
        slices.append(bgr[:, :, ::-1].tobytes())
    data += RNG.integers(0, 256, 3 * 2 * 3, dtype=np.uint8).tobytes()
    write("volume_bgr.dds", data)
    expect("volume_bgr.dds", 6, 5, "rgb8", slices)


# ----------------------------------------------------------- uncompressed


def scale(raw, mask, target):
    bits = bin(mask).count("1")
    maximum = (1 << bits) - 1
    return (raw * target + maximum // 2) // maximum


def masked(name, bits, masks, pf_flags, layout, sources, dxgi=None, alpha="none"):
    """A bit-mask fixture of random pixels; `sources` picks the masks that
    feed each output channel (None for 0)."""
    raw = RNG.integers(0, 1 << bits, (H, W), dtype=np.uint64)
    target = 65535 if layout.endswith("16") else 255
    channels = []
    for s in sources:
        if s is None:
            channels.append(np.zeros((H, W), dtype=np.uint64))
            continue
        mask = masks[s]
        shift = (mask & -mask).bit_length() - 1
        channels.append(scale((raw & mask) >> shift, mask, target))
    pixels = np.stack(channels, axis=2).astype(np.uint16 if target == 65535 else np.uint8)
    stored = np.zeros((H, W, 8), dtype=np.uint8)
    for k in range(8):
        stored[:, :, k] = (raw >> (8 * k)) & 255
    body = stored[:, :, : bits // 8].tobytes()
    if dxgi is None:
        data = header(W, H, pf_flags, bits=bits, masks=masks)
    else:
        data = dx10(W, H, dxgi)
    write(name, data + body)
    expect(name, W, H, layout, [pixels.tobytes()], alpha)


def uncompressed_fixtures():
    argb = (0xFF0000, 0xFF00, 0xFF, 0xFF000000)
    abgr = (0xFF, 0xFF00, 0xFF0000, 0xFF000000)
    masked("a8r8g8b8.dds", 32, argb, 0x41, "rgba8", [0, 1, 2, 3], alpha="straight")
    masked("a8b8g8r8.dds", 32, abgr, 0x41, "rgba8", [0, 1, 2, 3], alpha="straight")
    masked("x8r8g8b8.dds", 32, argb[:3] + (0,), 0x40, "rgb8", [0, 1, 2])
    masked("r8g8b8.dds", 24, argb[:3] + (0,), 0x40, "rgb8", [0, 1, 2])
    masked("r5g6b5.dds", 16, (0xF800, 0x7E0, 0x1F, 0), 0x40, "rgb8", [0, 1, 2])
    masked("a1r5g5b5.dds", 16, (0x7C00, 0x3E0, 0x1F, 0x8000), 0x41, "rgba8", [0, 1, 2, 3], alpha="straight")
    masked("a4r4g4b4.dds", 16, (0xF00, 0xF0, 0xF, 0xF000), 0x41, "rgba8", [0, 1, 2, 3], alpha="straight")
    masked("l8.dds", 8, (0xFF, 0, 0, 0), 0x20000, "gray8", [0])
    masked("a8l8.dds", 16, (0xFF, 0, 0, 0xFF00), 0x20001, "grayAlpha8", [0, 3], alpha="straight")
    masked("l16.dds", 16, (0xFFFF, 0, 0, 0), 0x20000, "gray16", [0])
    masked("a8.dds", 8, (0, 0, 0, 0xFF), 0x2, "rgba8", [None, None, None, 3], alpha="straight")
    masked("a2b10g10r10.dds", 32, (0x3FF, 0xFFC00, 0x3FF00000, 0xC0000000), 0x41, "rgba16", [0, 1, 2, 3], alpha="straight")
    masked("g16r16.dds", 32, (0xFFFF, 0xFFFF0000, 0, 0), 0x40, "rgb16", [0, 1, None])
    # DXGI equivalents.
    masked("dxgi_28_rgba8.dds", 32, abgr, 0, "rgba8", [0, 1, 2, 3], dxgi=28, alpha="straight")
    masked("dxgi_87_bgra8.dds", 32, argb, 0, "rgba8", [0, 1, 2, 3], dxgi=87, alpha="straight")
    masked("dxgi_88_bgrx8.dds", 32, argb[:3] + (0,), 0, "rgb8", [0, 1, 2], dxgi=88)
    masked("dxgi_24_rgb10a2.dds", 32, (0x3FF, 0xFFC00, 0x3FF00000, 0xC0000000), 0, "rgba16", [0, 1, 2, 3], dxgi=24, alpha="straight")
    masked("dxgi_49_rg8.dds", 16, (0xFF, 0xFF00, 0, 0), 0, "rgb8", [0, 1, None], dxgi=49)
    masked("dxgi_61_r8.dds", 8, (0xFF, 0, 0, 0), 0, "gray8", [0], dxgi=61)
    masked("dxgi_65_a8.dds", 8, (0, 0, 0, 0xFF), 0, "rgba8", [None, None, None, 3], dxgi=65, alpha="straight")
    masked("dxgi_56_r16.dds", 16, (0xFFFF, 0, 0, 0), 0, "gray16", [0], dxgi=56)
    masked("dxgi_85_b5g6r5.dds", 16, (0xF800, 0x7E0, 0x1F, 0), 0, "rgb8", [0, 1, 2], dxgi=85)
    masked("dxgi_86_b5g5r5a1.dds", 16, (0x7C00, 0x3E0, 0x1F, 0x8000), 0, "rgba8", [0, 1, 2, 3], dxgi=86, alpha="straight")
    masked("dxgi_115_b4g4r4a4.dds", 16, (0xF00, 0xF0, 0xF, 0xF000), 0, "rgba8", [0, 1, 2, 3], dxgi=115, alpha="straight")
    # 16-bit integers, halves and floats.
    sample_fixture("dxgi_11_rgba16.dds", dx10(W, H, 11), 4, np.uint16, "rgba16", alpha="straight")
    sample_fixture("dxgi_35_rg16.dds", dx10(W, H, 35), 2, np.uint16, "rgb16")
    sample_fixture("d3d_36_rgba16.dds", header(W, H, 4, 36), 4, np.uint16, "rgba16", alpha="straight")
    for dxgi, channels, dtype in [(10, 4, np.float16), (34, 2, np.float16), (54, 1, np.float16), (2, 4, np.float32), (6, 3, np.float32), (16, 2, np.float32), (41, 1, np.float32)]:
        layout = {1: "grayF32", 2: "rgbF32", 3: "rgbF32", 4: "rgbaF32"}[channels]
        sample_fixture(f"dxgi_{dxgi}_{channels}x{np.dtype(dtype).itemsize * 8}.dds", dx10(W, H, dxgi), channels, dtype, layout, alpha=alpha_of(layout))
    for code, channels, dtype in [(111, 1, np.float16), (112, 2, np.float16), (113, 4, np.float16), (114, 1, np.float32), (115, 2, np.float32), (116, 4, np.float32)]:
        layout = {1: "grayF32", 2: "rgbF32", 4: "rgbaF32"}[channels]
        sample_fixture(f"d3d_{code}.dds", header(W, H, 4, code), channels, dtype, layout, alpha=alpha_of(layout))


def sample_fixture(name, data, channels, dtype, layout, alpha="none"):
    if np.dtype(dtype).kind == "f":
        values = RNG.normal(0.0, 4.0, (H, W, channels)).astype(dtype)
    else:
        values = RNG.integers(0, 65536, (H, W, channels), dtype=np.uint64).astype(dtype)
    write(name, data + values.tobytes())
    out = values.astype(np.float32) if np.dtype(dtype).kind == "f" else values
    if channels == 2:
        out = np.concatenate([out, np.zeros((H, W, 1), out.dtype)], axis=2)
    expect(name, W, H, layout, [out.tobytes()], alpha)


# ----------------------------------------------------------- other writers


def source(mode):
    y, x = np.mgrid[0:H, 0:W]
    channels = [(x * 7 + y * 3) % 256, (x * 2 + y * 11) % 256, (255 - x * 6) % 256, (x * y * 5 + 40) % 256]
    data = np.stack(channels, axis=2).astype(np.uint8)
    rgba = Image.fromarray(data, "RGBA")
    return rgba.convert(mode)


def surface(name):
    with open(path(name), "rb") as f:
        data = f.read()
    start = 148 if data[84:88] == b"DX10" else 128
    return data, start


def other_writer_fixtures():
    for mode in ("RGB", "RGBA", "L", "LA"):
        image = source(mode)
        name = f"pillow_{mode.lower()}.dds"
        image.save(path(name))
        layout = {"RGB": "rgb8", "RGBA": "rgba8", "L": "gray8", "LA": "grayAlpha8"}[mode]
        expect(name, W, H, layout, [np.array(image).tobytes()], alpha_of(layout))
    for pixel_format, kind in [("DXT1", 1), ("DXT3", 2), ("DXT5", 3), ("BC2", 2), ("BC3", 3), ("BC5", 6)]:
        mode = "RGB" if pixel_format == "BC5" else "RGBA"
        name = f"pillow_{pixel_format.lower()}.dds"
        source(mode).save(path(name), pixel_format=pixel_format)
        data, start = surface(name)
        layout, pixels = reference(kind, data[start:], W, H)
        expect(name, W, H, layout, [pixels], alpha_of(layout))
    with tempfile.TemporaryDirectory() as scratch:
        png = os.path.join(scratch, "source.png")
        source("RGBA").save(png)
        for compression, kind in [("dxt1", 1), ("dxt5", 3)]:
            name = f"magick_{compression}.dds"
            subprocess.run(["convert", png, "-define", f"dds:compression={compression}", path(name)], check=True)
            data, start = surface(name)
            blocks = data[start:start + ((W + 3) // 4) * ((H + 3) // 4) * BLOCK_BYTES[kind]]
            layout, pixels = reference(kind, blocks, W, H)
            expect(name, W, H, layout, [pixels], alpha_of(layout))
        name = "magick_none.dds"
        subprocess.run(["convert", png, "-define", "dds:compression=none", "-define", "dds:mipmaps=0", path(name)], check=True)
        expect(name, W, H, "rgba8", [np.array(source("RGBA")).tobytes()], "straight")


def corrupt_fixtures():
    good = header(8, 8, 4, fourcc("DXT1")) + random_blocks(1, 8, 8)
    corrupt("x_truncated_header.dds", good[:100])
    corrupt("x_truncated_pixels.dds", good[:-3])
    corrupt("x_unknown_fourcc.dds", header(8, 8, 4, fourcc("ABCD")) + bytes(32))
    corrupt("x_unknown_dxgi.dds", dx10(8, 8, 190) + bytes(256))
    corrupt("x_zero_width.dds", header(0, 8, 4, fourcc("DXT1")) + bytes(32))
    corrupt("x_odd_bits.dds", header(8, 8, 0x40, bits=12, masks=(0xF00, 0xF0, 0xF, 0)) + bytes(96))
    corrupt("x_short_dx10.dds", dx10(8, 8, 71)[:140])


def write_expected():
    lines = [
        "// Generated by make_fixtures.py; do not edit.",
        "",
        "module images_dds_tests",
        "",
        "struct Expected {",
        "    let name: String;",
        "    let width: Int64;",
        "    let height: Int64;",
        "    /// The output layout's description; empty when the file must fail.",
        "    let layout: String;",
        "    /// \"none\", \"straight\" or \"premultiplied\".",
        "    let alpha: String;",
        "    /// CRC-32 of each image's pixels in that layout, top row first.",
        "    let crcs: Array[Int64];",
        "}",
        "",
        "func fixtures() -> Array[Expected] {",
        "    [",
    ]
    entries = []
    for name in sorted(EXPECTED):
        width, height, layout, alpha, images = EXPECTED[name]
        crcs = ", ".join(str(zlib.crc32(image)) for image in images)
        entries.append(f'        Expected(name: "{name}", width: {width}, height: {height}, layout: "{layout or ""}", alpha: "{alpha}", crcs: [{crcs}])')
    lines.append(",\n".join(entries))
    lines += ["    ]", "}", ""]
    with open(os.path.join(HERE, "expected.ks"), "w") as f:
        f.write("\n".join(lines))


def main():
    if os.path.exists(FIXTURES):
        shutil.rmtree(FIXTURES)
    os.makedirs(FIXTURES)
    with tempfile.TemporaryDirectory() as scratch:
        build_harnesses(scratch)
        block_fixtures()
        structure_fixtures()
        uncompressed_fixtures()
        other_writer_fixtures()
        corrupt_fixtures()
    write_expected()
    print(f"{len(EXPECTED)} fixtures")


if __name__ == "__main__":
    main()
