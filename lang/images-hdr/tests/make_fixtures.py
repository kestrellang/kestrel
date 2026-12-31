#!/usr/bin/env python3
"""Writes the Radiance HDR fixtures and expected.ks: what each file should
decode to.

Pixels are RGBE quadruples made here from a synthetic pattern (spanning
tiny to huge values, and zeros), written flat, with old-style repeat
markers, and as run-length encoded scanlines, in all eight orientations of
the resolution line. One more comes from ImageMagick. Expected values are
the CRC-32 of the decoded rgbF32 pixels (little-endian, top row first),
using Radiance's definition: (mantissa + 0.5) * 2^(exponent - 136), and
0 when the exponent byte is 0. Files starting with "x" must fail.

Usage: python3 lang/images-hdr/tests/make_fixtures.py   (needs numpy, ImageMagick's convert)
"""
import os
import shutil
import subprocess
import tempfile
import zlib

import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
FIXTURES = os.path.join(HERE, "fixtures")
W, H = 41, 19

# name -> (width, height, rgbe array H x W x 4 or None when corrupt)
EXPECTED = {}


def path(name):
    return os.path.join(FIXTURES, name)


def floats(seed=0):
    y, x, c = np.meshgrid(np.arange(H), np.arange(W), np.arange(3), indexing="ij")
    k = (x * 7 + y * 13 + c * 5 + seed) % 61
    values = (1.0 + ((x * 37 + y * 101 + c * 59) % 97) / 97.0) * np.exp2(k - 30.0)
    values[:, 4:16] = values[:, 4:5]          # runs for the encoders
    values[(x + y) % 11 == 0] = 0.0           # some black pixels
    return values


def to_rgbe(values):
    """Radiance's float2rgbe: shared exponent, mantissas rounded down."""
    largest = values.max(axis=-1)
    mantissa, exponent = np.frexp(largest)
    out = np.zeros(values.shape[:-1] + (4,), np.uint8)
    keep = largest > 1e-32
    scale = np.where(keep, mantissa * 256.0 / np.where(keep, largest, 1.0), 0.0)
    out[..., :3] = np.where(keep[..., None], np.floor(values * scale[..., None]), 0).astype(np.uint8)
    out[..., 3] = np.where(keep, exponent + 128, 0).astype(np.uint8)
    return out


def decoded(rgbe):
    """rgbF32 bytes for an RGBE array."""
    e = rgbe[..., 3:4].astype(np.int64)
    values = (rgbe[..., :3].astype(np.float64) + 0.5) * np.exp2(e - 136.0)
    values = np.where(e == 0, 0.0, values)
    return values.astype("<f4").tobytes()


def scanlines(rgbe, orientation):
    """The file's scanlines and resolution line for an orientation such as
    ("-Y", "+X")."""
    first, second = orientation
    if first[1] == "Y":
        lines = rgbe if first[0] == "-" else rgbe[::-1]
        if second[0] == "-":
            lines = lines[:, ::-1]
        n1, n2 = rgbe.shape[0], rgbe.shape[1]
    else:
        lines = rgbe.transpose(1, 0, 2)
        if first[0] == "-":
            lines = lines[::-1]
        if second[0] == "+":
            lines = lines[:, ::-1]
        n1, n2 = rgbe.shape[1], rgbe.shape[0]
    return lines, f"{first} {n1} {second} {n2}\n"


def rle_component(values):
    """Radiance's run-length encoding of one component of a scanline."""
    out = bytearray()
    j = 0
    n = len(values)
    while j < n:
        run_start = j
        run = 0
        while run_start < n:
            run = 1
            while run_start + run < n and run < 127 and values[run_start + run] == values[run_start]:
                run += 1
            if run >= 4:
                break
            run_start += run
        while j < run_start:
            count = min(run_start - j, 128)
            out.append(count)
            out += bytes(values[j:j + count])
            j += count
        if run_start < n:
            out += bytes([128 + run, values[run_start]])
            j = run_start + run
    return bytes(out)


def encode(lines, style):
    out = bytearray()
    for line in lines:
        if style == "rle":
            n = len(line)
            out += bytes([2, 2, n >> 8, n & 255])
            for c in range(4):
                out += rle_component(line[:, c])
        elif style == "old":
            # Old-style runs: (1, 1, 1, n) repeats the previous pixel, and
            # consecutive markers shift by 8 more bits each.
            j = 0
            while j < len(line):
                out += bytes(line[j])
                run = 0
                while j + 1 + run < len(line) and (line[j + 1 + run] == line[j]).all():
                    run += 1
                if run >= 2:
                    low, high = run & 255, run >> 8
                    if low:
                        out += bytes([1, 1, 1, low])
                    if high:
                        if not low:
                            out += bytes([1, 1, 1, 0])
                        out += bytes([1, 1, 1, high])
                    j += run
                j += 1
        else:
            out += line.tobytes()
    return bytes(out)


def write(name, rgbe, style="rle", orientation=("-Y", "+X"), header="#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n"):
    lines, resolution = scanlines(rgbe, orientation)
    with open(path(name), "wb") as f:
        f.write(header.encode() + resolution.encode() + encode(lines, style))
    EXPECTED[name] = (rgbe.shape[1], rgbe.shape[0], rgbe)


def corrupt(name, data):
    with open(path(name), "wb") as f:
        f.write(data)
    EXPECTED[name] = (0, 0, None)


def read_rgbe(data):
    """A minimal reference reader for ImageMagick's output (-Y H +X W)."""
    at = data.index(b"\n\n") + 2
    end = data.index(b"\n", at)
    words = data[at:end].split()
    height, width = int(words[1]), int(words[3])
    at = end + 1
    rows = []
    for _ in range(height):
        if width >= 8 and data[at] == 2 and data[at + 1] == 2:
            at += 4
            line = np.zeros((width, 4), np.uint8)
            for c in range(4):
                j = 0
                while j < width:
                    count = data[at]
                    at += 1
                    if count > 128:
                        line[j:j + count - 128, c] = data[at]
                        at += 1
                        j += count - 128
                    else:
                        line[j:j + count, c] = list(data[at:at + count])
                        at += count
                        j += count
        else:
            line = np.frombuffer(data[at:at + width * 4], np.uint8).reshape(width, 4)
            at += width * 4
        rows.append(line)
    return np.stack(rows)


def main():
    shutil.rmtree(FIXTURES, ignore_errors=True)
    os.makedirs(FIXTURES)
    rgbe = to_rgbe(floats())
    write("rle.hdr", rgbe)
    write("flat.hdr", rgbe, style="flat")
    write("old_runs.hdr", rgbe, style="old")
    # A long old-style run needs two markers (low byte, then high byte).
    wide = np.repeat(to_rgbe(floats(3))[:, :1], 300, axis=1)
    wide[:, -1] = to_rgbe(floats(4))[:, 0]
    write("old_long_runs.hdr", wide, style="old")
    write("rle_wide.hdr", wide, style="rle")
    orientations = [("+Y", "+X"), ("-Y", "-X"), ("+Y", "-X"), ("+X", "-Y"), ("+X", "+Y"), ("-X", "-Y"), ("-X", "+Y")]
    for first, second in orientations:
        name = f"orient_{first[0] == '+' and 'p' or 'm'}{first[1]}_{second[0] == '+' and 'p' or 'm'}{second[1]}.hdr"
        write(name.lower(), rgbe, orientation=(first, second))
    write("rgbe_magic.hdr", rgbe, header="#?RGBE\n# a comment\nEXPOSURE=2.0\nGAMMA=1.0\nFORMAT=32-bit_rle_rgbe\nPRIMARIES=0.64 0.33 0.3 0.6 0.15 0.06 0.3127 0.329\n\n")
    narrow = to_rgbe(floats(5))[:, :5]
    write("narrow_flat.hdr", narrow, style="flat")

    with tempfile.TemporaryDirectory() as scratch:
        source = os.path.join(scratch, "source.pfm")
        values = floats(6).astype("<f4")
        header = f"PF\n{W} {H}\n-1.0\n".encode()
        with open(source, "wb") as f:
            f.write(header + values[::-1].tobytes())
        subprocess.run(["convert", source, path("magick.hdr")], check=True)
    with open(path("magick.hdr"), "rb") as f:
        EXPECTED["magick.hdr"] = (W, H, read_rgbe(f.read()))

    with open(path("rle.hdr"), "rb") as f:
        whole = f.read()
    corrupt("x_truncated.hdr", whole[:-9])
    corrupt("x_no_resolution.hdr", b"#?RADIANCE\nFORMAT=32-bit_rle_rgbe\n\n")
    corrupt("x_bad_resolution.hdr", b"#?RADIANCE\n\n-Y 4 +Y 4\n" + bytes(64))
    corrupt("x_xyze.hdr", b"#?RADIANCE\nFORMAT=32-bit_rle_xyze\n\n-Y 1 +X 1\n" + bytes(4))
    corrupt("x_run_overflow.hdr", b"#?RADIANCE\n\n-Y 1 +X 8\n" + bytes([2, 2, 0, 8, 128 + 9, 1]) + bytes(30))

    lines = [
        "// Generated by make_fixtures.py; do not edit.",
        "",
        "module images_hdr_tests",
        "",
        "struct Expected {",
        "    let name: String;",
        "    /// 0 when the file must fail to decode.",
        "    let width: Int64;",
        "    let height: Int64;",
        "    /// CRC-32 of the rgbF32 pixels.",
        "    let crc: Int64;",
        "}",
        "",
        "func fixtures() -> Array[Expected] {",
        "    [",
    ]
    entries = []
    for name in sorted(EXPECTED):
        width, height, pixels = EXPECTED[name]
        crc = zlib.crc32(decoded(pixels)) if pixels is not None else 0
        entries.append(f'        Expected(name: "{name}", width: {width}, height: {height}, crc: {crc})')
    lines.append(",\n".join(entries))
    lines += ["    ]", "}", ""]
    with open(os.path.join(HERE, "expected.ks"), "w") as f:
        f.write("\n".join(lines))
    print(f"wrote {len(EXPECTED)} fixtures")


if __name__ == "__main__":
    main()
