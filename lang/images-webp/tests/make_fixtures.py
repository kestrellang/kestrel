#!/usr/bin/env python3
"""Writes the WebP fixtures and expected.ks: what each should decode to.

Lossless fixtures are written with Pillow (libwebp): stills at every
compression method, with and without alpha, few-color images that use
color indexing, metadata, and animations. Lossy ("lossy_" and "im_")
fixtures cover sizes, qualities, methods, alpha and lossy animations with
Pillow, and the loop filter types, sharpness, segments, token partitions
and raw or filtered alpha with ImageMagick's libwebp options. Each frame
Pillow decodes, composited and converted to RGBA, is summarized by CRC-32.
Files starting with "x" are corrupt and must fail; "u" files would use a
feature that isn't supported and must fail as unsupported.

Usage: python3 lang/images-webp/tests/make_fixtures.py
(needs Pillow, numpy and ImageMagick's `convert` with WebP support)
"""
import os
import shutil
import subprocess
import tempfile
import zlib

import numpy as np
from PIL import Image, ImageSequence

HERE = os.path.dirname(os.path.abspath(__file__))
FIXTURES = os.path.join(HERE, "fixtures")


def scene(width, height, t=0, seed=1, alpha=False):
    rng = np.random.default_rng(seed)
    y, x = np.mgrid[0:height, 0:width].astype(np.float64)
    r = 128 + 100 * np.sin((x + 3 * t) / 7.0) * np.cos(y / 9.0)
    g = 255 * x / max(width - 1, 1)
    b = 255 * y / max(height - 1, 1)
    disc = (x - width * (0.3 + 0.1 * t)) ** 2 + (y - height / 2) ** 2 < (min(width, height) / 4) ** 2
    r[disc] = 240
    channels = [r, g, b]
    if alpha:
        channels.append(np.where(disc, 255, 255 * x / max(width - 1, 1)))
    pixels = np.dstack(channels) + rng.normal(0, 4, (height, width, len(channels)))
    mode = "RGBA" if alpha else "RGB"
    return Image.fromarray(np.clip(pixels, 0, 255).astype(np.uint8), mode)


def path(name):
    return os.path.join(FIXTURES, name)


def save(name, image, **options):
    image.save(path(name), "WEBP", lossless=True, **options)


def write_fixtures():
    if os.path.isdir(FIXTURES):
        shutil.rmtree(FIXTURES)
    os.makedirs(FIXTURES)
    for (w, h) in [(1, 1), (7, 5), (33, 17), (128, 96)]:
        save(f"rgb_{w}x{h}.webp", scene(w, h, seed=w))
        save(f"rgba_{w}x{h}.webp", scene(w, h, seed=w, alpha=True), exact=True)
    picture = scene(150, 100, seed=5, alpha=True)
    for method in range(7):
        save(f"method{method}.webp", picture, method=method, quality=100 if method % 2 else 0, exact=True)
    for colors in [2, 3, 4, 11, 16, 17, 200]:
        save(f"palette{colors}.webp", scene(97, 61, seed=colors).quantize(colors).convert("RGB"))
    save("flat.webp", Image.new("RGBA", (40, 30), (10, 200, 30, 128)), exact=True)
    exif = Image.Exif()
    exif[0x0112] = 6
    save("metadata.webp", scene(40, 24, seed=2), exif=exif.tobytes(), icc_profile=bytes(range(256)) * 4)
    frames = [scene(60, 40, t, seed=t) for t in range(4)]
    frames[0].save(path("anim_rgb.webp"), "WEBP", lossless=True, save_all=True, append_images=frames[1:], duration=[100, 40, 70, 30], loop=0)
    sprites = []
    for t in range(4):
        sprite = np.zeros((32, 48, 4), np.uint8)
        y, x = np.mgrid[0:32, 0:48]
        disc = (x - 10 - 8 * t) ** 2 + (y - 16) ** 2 < 64
        sprite[disc] = [200, 40 + 40 * t, 60, 255]
        sprites.append(Image.fromarray(sprite, "RGBA"))
    sprites[0].save(path("anim_sprites.webp"), "WEBP", lossless=True, save_all=True, append_images=sprites[1:], duration=50, loop=2)
    write_lossy_fixtures()
    good = open(path("method4.webp"), "rb").read()
    write_raw("x_truncated.webp", good[: len(good) // 2])
    write_raw("x_bad_header.webp", b"RIFX" + good[4:])
    write_raw("x_bad_signature.webp", good[:20] + b"\x00" + good[21:])
    # A lossy file cut short, with its RIFF and chunk sizes made to agree,
    # so the VP8 decoder itself runs out of data.
    lossy = open(path("lossy_q95.webp"), "rb").read()
    cut = lossy[: len(lossy) // 2]
    cut = cut[:4] + (len(cut) - 8).to_bytes(4, "little") + cut[8:16] + (len(cut) - 20).to_bytes(4, "little") + cut[20:]
    write_raw("x_lossy_truncated.webp", cut)


def blocks(width, height, seed):
    """Flat rectangles without noise, so many macroblocks have no residuals."""
    rng = np.random.default_rng(seed)
    pixels = np.full((height, width, 3), 200, np.uint8)
    for _ in range(12):
        x, y = rng.integers(0, width), rng.integers(0, height)
        pixels[y : y + rng.integers(4, 40), x : x + rng.integers(4, 60)] = rng.integers(0, 256, 3)
    return Image.fromarray(pixels, "RGB")


def save_lossy(name, image, **options):
    image.save(path(name), "WEBP", **options)


def save_magick(name, image, defines):
    """Encodes with ImageMagick, which exposes more libwebp options."""
    with tempfile.TemporaryDirectory() as scratch:
        source = os.path.join(scratch, "source.png")
        image.save(source)
        arguments = ["convert", source]
        for define in defines:
            arguments += ["-define", "webp:" + define]
        subprocess.run(arguments + [path(name)], check=True)


def write_lossy_fixtures():
    for (w, h) in [(1, 1), (7, 5), (16, 16), (33, 17), (97, 61), (128, 96)]:
        save_lossy(f"lossy_{w}x{h}.webp", scene(w, h, seed=w))
        save_lossy(f"lossy_alpha_{w}x{h}.webp", scene(w, h, seed=w, alpha=True))
    picture = scene(150, 100, seed=7)
    for quality in [0, 20, 50, 95, 100]:
        save_lossy(f"lossy_q{quality}.webp", picture, quality=quality)
    for method in range(7):
        save_lossy(f"lossy_method{method}.webp", picture, method=method)
    save_lossy("lossy_blocks.webp", blocks(200, 120, 3), quality=90)
    save_lossy("lossy_alpha_q30.webp", scene(80, 50, seed=4, alpha=True), alpha_quality=30)
    exif = Image.Exif()
    exif[0x0112] = 3
    save_lossy("lossy_metadata.webp", scene(40, 24, seed=2), exif=exif.tobytes(), icc_profile=bytes(range(256)))
    frames = [scene(60, 40, t, seed=t) for t in range(3)]
    frames[0].save(path("lossy_anim.webp"), "WEBP", save_all=True, append_images=frames[1:], duration=[80, 40, 120], loop=0, quality=70)
    sprites = [scene(48, 32, t, seed=t, alpha=True) for t in range(3)]
    sprites[0].save(path("lossy_anim_alpha.webp"), "WEBP", save_all=True, append_images=sprites[1:], duration=60, loop=3, quality=60)
    picture = scene(160, 112, seed=11)
    alpha_picture = scene(96, 64, seed=12, alpha=True)
    variants = {
        "im_simple_filter.webp": (picture, ["filter-type=0", "filter-strength=60"]),
        "im_simple_sharp.webp": (picture, ["filter-type=0", "filter-strength=100", "filter-sharpness=5"]),
        "im_strong_filter.webp": (picture, ["filter-type=1", "filter-strength=100"]),
        "im_strong_sharp.webp": (picture, ["filter-type=1", "filter-strength=80", "filter-sharpness=3"]),
        "im_no_filter.webp": (picture, ["filter-strength=0"]),
        "im_one_segment.webp": (picture, ["segments=1"]),
        "im_segments.webp": (picture, ["segments=4", "sns-strength=100"]),
        "im_partitions.webp": (picture, ["partitions=3"]),
        "im_sharp_yuv.webp": (picture, ["use-sharp-yuv=true"]),
        "im_alpha_raw.webp": (alpha_picture, ["alpha-compression=0"]),
        "im_alpha_unfiltered.webp": (alpha_picture, ["alpha-filtering=0"]),
        "im_alpha_filtered.webp": (alpha_picture, ["alpha-filtering=2"]),
    }
    for name, (image, defines) in variants.items():
        save_magick(name, image, defines)
    # Alpha shapes for which libwebp's best filter is gradient, and vertical.
    y, x = np.mgrid[0:64, 0:96]
    rgb = np.dstack([x * 2, y * 3, x + y])
    for name, alpha in [("im_alpha_gradient.webp", x * y // 24), ("im_alpha_vertical.webp", ((x - 48) ** 2 + (y - 32) ** 2) // 20)]:
        pixels = np.dstack([rgb, np.clip(alpha, 0, 255)]).astype(np.uint8)
        save_magick(name, Image.fromarray(pixels, "RGBA"), ["alpha-filtering=2"])


def write_raw(name, data):
    with open(path(name), "wb") as f:
        f.write(data)


def write_expected():
    lines = [
        "// Generated by make_fixtures.py from the fixture WebPs; do not edit.",
        "",
        "module images_webp_tests",
        "",
        "struct Expected {",
        "    let name: String;",
        "    let width: Int64;",
        "    let height: Int64;",
        "    let loopCount: Int64;",
        "    let durations: Array[Int64];",
        "    /// CRC-32 of each composited frame as RGBA; ignored unless `valid`.",
        "    let crcs: Array[Int64];",
        "    let valid: Bool;",
        "    /// Valid but uses a feature the decoder doesn't support yet.",
        "    let unsupported: Bool;",
        "}",
        "",
        "func fixtures() -> Array[Expected] {",
        "    [",
    ]
    entries = []
    for name in sorted(os.listdir(FIXTURES)):
        if name.startswith("x") or name.startswith("u"):
            unsupported = "true" if name.startswith("u") else "false"
            entries.append(f'        Expected(name: "{name}", width: 0, height: 0, loopCount: 0, durations: [], crcs: [], valid: false, unsupported: {unsupported})')
            continue
        image = Image.open(path(name))
        crcs = []
        durations = []
        for frame in ImageSequence.Iterator(image):
            crcs.append(zlib.crc32(frame.convert("RGBA").tobytes()))
            durations.append(frame.info.get("duration", 0) if getattr(image, "n_frames", 1) > 1 else 0)
        loop = image.info.get("loop", 0)
        entries.append(f'        Expected(name: "{name}", width: {image.width}, height: {image.height}, loopCount: {loop}, durations: {durations}, crcs: {crcs}, valid: true, unsupported: false)')
    lines.append(",\n".join(entries))
    lines += ["    ]", "}", ""]
    with open(os.path.join(HERE, "expected.ks"), "w") as f:
        f.write("\n".join(lines))


if __name__ == "__main__":
    write_fixtures()
    write_expected()
