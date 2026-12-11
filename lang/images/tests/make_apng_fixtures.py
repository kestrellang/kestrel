#!/usr/bin/env python3
"""Writes the APNG fixtures and apng_expected.ks: what each should decode to.

Fixtures are written with Pillow, which crops each frame to the area that
changed, so frames have offsets. For every frame, the composited canvas
(as RGBA, 16-bit samples reduced to their high byte) is summarized by
CRC-32, with the canvas size, loop count and durations. Files starting
with "x" are corrupt and must fail.

Pillow composites frames itself, but it doesn't restore the canvas the
spec's way for APNG_DISPOSE_OP_PREVIOUS after a blended frame. So 8-bit
RGBA files, which all the disposal fixtures are, are composited here by
`spec_frames`, a direct reading of the APNG spec, instead.

Usage: python3 lang/images/tests/make_apng_fixtures.py   (needs Pillow and numpy)
"""
import os
import shutil
import struct
import zlib

import numpy as np
from PIL import Image, ImageSequence

HERE = os.path.dirname(os.path.abspath(__file__))
FIXTURES = os.path.join(HERE, "apng")


def scene(width, height, t=0, mode="RGB"):
    y, x = np.mgrid[0:height, 0:width].astype(np.float64)
    r = 128 + 100 * np.sin((x + 3 * t) / 7.0)
    g = 255 * x / max(width - 1, 1)
    b = 255 * y / max(height - 1, 1)
    cx = width * (0.2 + 0.15 * t)
    disc = (x - cx) ** 2 + (y - height / 2) ** 2 < (min(width, height) / 4) ** 2
    r[disc], g[disc], b[disc] = 250, 220, 20
    rgb = np.clip(np.dstack([r, g, b]), 0, 255).astype(np.uint8)
    image = Image.fromarray(rgb, "RGB")
    return image.convert(mode)


def sprite(width, height, t, alpha=255):
    y, x = np.mgrid[0:height, 0:width]
    cx = width * (0.25 + 0.12 * t)
    disc = (x - cx) ** 2 + (y - height / 2) ** 2 < (min(width, height) / 4) ** 2
    rgba = np.zeros((height, width, 4), np.uint8)
    rgba[disc] = [200, 40 + 30 * t, 60, alpha]
    return Image.fromarray(rgba, "RGBA")


def path(name):
    return os.path.join(FIXTURES, name)


def save(name, frames, **options):
    frames[0].save(path(name), save_all=True, append_images=frames[1:], **options)


def write_fixtures():
    if os.path.isdir(FIXTURES):
        shutil.rmtree(FIXTURES)
    os.makedirs(FIXTURES)
    rgb = [scene(60, 40, t) for t in range(5)]
    save("rgb.png", rgb, duration=[100, 50, 200, 70, 40], loop=0)
    save("rgb_loop3.png", rgb, duration=80, loop=3)
    save("rgb_once.png", rgb[:3], duration=80, loop=1)
    save("gray.png", [scene(40, 30, t, "L") for t in range(4)], duration=60, loop=0)
    save("palette.png", [scene(40, 30, t).quantize(16) for t in range(4)], duration=60, loop=0)
    save("not_default.png", rgb[:4], duration=90, loop=0, default_image=True)
    sprites = [sprite(48, 32, t) for t in range(5)]
    for disposal in [0, 1, 2]:
        for blend in [0, 1]:
            save(f"sprites_d{disposal}_b{blend}.png", sprites, duration=60, loop=0, disposal=disposal, blend=blend)
    background = scene(48, 32, 0).convert("RGBA")
    mixed = [background] + [Image.alpha_composite(background, s) for s in sprites[1:]]
    save("mixed.png", mixed, duration=[60, 70, 80, 90, 100], loop=0, disposal=[0, 2, 2, 1, 0], blend=[0, 1, 1, 0, 1])
    # A slow frame: the delay needs hundredths, not milliseconds.
    save("slow.png", rgb[:2], duration=[100000, 30], loop=0)
    still = scene(20, 10)
    still.save(path("still.png"))
    good = open(path("rgb.png"), "rb").read()
    write_raw("x_truncated.png", good[: len(good) * 2 // 3])
    write_raw("x_fdat_without_fctl.png", strip_chunks(good, b"fcTL", keep_first=True))


def chunks(data):
    at = 8
    while at < len(data):
        length = struct.unpack(">I", data[at:at + 4])[0]
        kind = data[at + 4:at + 8]
        yield kind, data[at:at + 12 + length]
        at += 12 + length


def strip_chunks(data, kind, keep_first):
    """The file without `kind` chunks (but the first, if `keep_first`)."""
    out = data[:8]
    seen = False
    for k, chunk in chunks(data):
        if k == kind:
            if keep_first and not seen:
                seen = True
                out += chunk
            continue
        out += chunk
    return out


def unfilter(raw, width, height, bpp):
    """PNG scanlines, unfiltered, as a height x width x bpp array."""
    stride = width * bpp
    out = np.zeros((height, stride), np.int64)
    previous = np.zeros(stride, np.int64)
    pos = 0
    for y in range(height):
        kind = raw[pos]
        row = np.frombuffer(raw[pos + 1:pos + 1 + stride], np.uint8).astype(np.int64)
        pos += 1 + stride
        for i in range(stride):
            a = row[i - bpp] if i >= bpp else 0
            b = previous[i]
            c = previous[i - bpp] if i >= bpp else 0
            if kind == 1:
                row[i] = (row[i] + a) & 255
            elif kind == 2:
                row[i] = (row[i] + b) & 255
            elif kind == 3:
                row[i] = (row[i] + (a + b) // 2) & 255
            elif kind == 4:
                p = a + b - c
                pa, pb, pc = abs(p - a), abs(p - b), abs(p - c)
                row[i] = (row[i] + (a if pa <= pb and pa <= pc else b if pb <= pc else c)) & 255
        out[y] = row
        previous = row
    return out.reshape(height, width, bpp)


def spec_frames(data):
    """Composited frames of an 8-bit RGBA APNG by the spec, or None for
    other files. Blending assumes alpha is 0 or 255, as in these fixtures."""
    frames = []
    for kind, chunk in chunks(data):
        body = chunk[8:-4]
        if kind == b"IHDR":
            width, height, depth, color = struct.unpack(">IIBB", body[:10])
            if depth != 8 or color != 6:
                return None
        if kind == b"fcTL":
            _, w, h, x, y, _, _, dispose, blend = struct.unpack(">IIIIIHHBB", body)
            frames.append(dict(w=w, h=h, x=x, y=y, dispose=dispose, blend=blend, data=b""))
        if kind == b"IDAT" and frames:
            frames[-1]["data"] += body
        if kind == b"fdAT":
            frames[-1]["data"] += body[4:]
    canvas = np.zeros((height, width, 4), np.int64)
    out = []
    for i, f in enumerate(frames):
        pixels = unfilter(zlib.decompress(f["data"]), f["w"], f["h"], 4)
        if pixels[..., 3].min() > 0 and pixels[..., 3].max() < 255:
            return None
        dispose = 1 if i == 0 and f["dispose"] == 2 else f["dispose"]
        saved = canvas.copy()
        region = canvas[f["y"]:f["y"] + f["h"], f["x"]:f["x"] + f["w"]]
        if f["blend"] == 0:
            region[:] = pixels
        else:
            opaque = pixels[..., 3] == 255
            region[opaque] = pixels[opaque]
        out.append(zlib.crc32(canvas.astype(np.uint8).tobytes()))
        if dispose == 1:
            region[:] = 0
        if dispose == 2:
            canvas = saved
    return out


def rgba_bytes(frame):
    """The frame as 8-bit RGBA, 16-bit gray reduced to its high byte."""
    if frame.mode in ("I;16", "I"):
        gray = (np.array(frame).astype(np.int64) >> 8).astype(np.uint8)
        return np.dstack([gray, gray, gray, np.full(gray.shape, 255, np.uint8)]).tobytes()
    return frame.convert("RGBA").tobytes()


def write_raw(name, data):
    with open(path(name), "wb") as f:
        f.write(data)


def write_expected():
    lines = [
        "// Generated by make_apng_fixtures.py from the fixture APNGs; do not edit.",
        "",
        "module images_tests",
        "",
        "struct ExpectedApng {",
        "    let name: String;",
        "    let width: Int64;",
        "    let height: Int64;",
        "    /// 0 loops forever.",
        "    let loopCount: Int64;",
        "    /// Each frame's duration in milliseconds.",
        "    let durations: Array[Int64];",
        "    /// CRC-32 of each composited frame as RGBA; ignored when `valid` is false.",
        "    let crcs: Array[Int64];",
        "    let valid: Bool;",
        "}",
        "",
        "func apngFixtures() -> Array[ExpectedApng] {",
        "    [",
    ]
    entries = []
    for name in sorted(os.listdir(FIXTURES)):
        if name.startswith("x"):
            entries.append(f'        ExpectedApng(name: "{name}", width: 0, height: 0, loopCount: 0, durations: [], crcs: [], valid: false)')
            continue
        image = Image.open(path(name))
        loop = image.info.get("loop", 1)
        crcs = []
        durations = []
        # Pillow shows the default image first when it isn't a frame.
        skip = 1 if image.info.get("default_image") and getattr(image, "n_frames", 1) > 1 else 0
        for index, frame in enumerate(ImageSequence.Iterator(image)):
            if index < skip:
                continue
            crcs.append(zlib.crc32(rgba_bytes(frame)))
            durations.append(int(round(frame.info.get("duration", 0))))
        spec = spec_frames(open(path(name), "rb").read())
        if spec is not None and len(spec) == len(crcs):
            if spec != crcs:
                print(f"{name}: Pillow's frames differ from the spec's; using the spec's")
            crcs = spec
        entries.append(f'        ExpectedApng(name: "{name}", width: {image.width}, height: {image.height}, loopCount: {loop}, durations: {durations}, crcs: {crcs}, valid: true)')
    lines.append(",\n".join(entries))
    lines += ["    ]", "}", ""]
    with open(os.path.join(HERE, "apng_expected.ks"), "w") as f:
        f.write("\n".join(lines))


if __name__ == "__main__":
    write_fixtures()
    write_expected()
