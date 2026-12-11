#!/usr/bin/env python3
"""Writes the AVIF and HEIC fixtures and expected.ks: what ImageInfo.probe
should report for each.

Base files come from Pillow (libavif), imagecodecs (libavif, for 10 and
12-bit and monochrome) and pillow-heif (libheif with x265). heif_boxes.py
then rewrites copies of them to add what those writers don't make:
rotations and mirrors, a clean aperture, nclx and ICC colour, premultiplied
alpha and grids of tiles. Expected values come from how each file was
made, and are checked against libheif (pillow-heif), which applies the
transforms when it decodes: its size must be the expected size turned by
the expected orientation, and its pixels must equal the untransformed
file's pixels turned the same way. Files starting with "x" must fail.

Usage: python3 lang/images-heif/tests/make_fixtures.py   (needs Pillow with AVIF, pillow-heif, imagecodecs, numpy)
"""
import io
import os
import shutil
import struct
import sys
import zlib

import imagecodecs
import numpy as np
import pillow_heif
from PIL import Image

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import heif_boxes as hb  # noqa: E402

HERE = os.path.dirname(os.path.abspath(__file__))
FIXTURES = os.path.join(HERE, "fixtures")
W, H = 50, 30
RNG = np.random.default_rng(7)
pillow_heif.register_heif_opener()

# name -> dict of expected fields; "layout" None means it must fail.
EXPECTED = {}

# The PIL transpose that turns stored pixels upright, per EXIF orientation.
UPRIGHT = {
    1: [], 2: [Image.Transpose.FLIP_LEFT_RIGHT], 3: [Image.Transpose.ROTATE_180], 4: [Image.Transpose.FLIP_TOP_BOTTOM],
    5: [Image.Transpose.TRANSPOSE], 6: [Image.Transpose.ROTATE_270], 7: [Image.Transpose.TRANSVERSE], 8: [Image.Transpose.ROTATE_90],
}


def path(name):
    return os.path.join(FIXTURES, name)


def write(name, data):
    with open(path(name), "wb") as f:
        f.write(data)


def read(name):
    with open(path(name), "rb") as f:
        return f.read()


def expect(name, layout, alpha="none", orientation=1, color=(1, 13), icc=None, exif=None, xmp=None, width=W, height=H):
    EXPECTED[name] = dict(layout=layout, alpha=alpha, orientation=orientation, color=color, icc=icc, exif=exif, xmp=xmp, width=width, height=height)


def picture(channels=3, dtype=np.uint8, maximum=255):
    y, x = np.mgrid[0:H, 0:W]
    planes = [(x * 5 + y * 2) % 256, (y * 8) % 256, (255 - x * 4) % 256, ((x + y) * 9) % 256]
    data = np.stack(planes[:channels], axis=2).astype(np.float64) / 255 * maximum
    return data.astype(dtype)


def exif_bytes(orientation=None):
    exif = Image.Exif()
    exif[0x010F] = "Kestrel"
    if orientation:
        exif[0x0112] = orientation
    return exif.tobytes()  # starts with "Exif\0\0"


ICC = bytes(RNG.integers(0, 256, 200, dtype=np.uint8))
XMP = b'<x:xmpmeta xmlns:x="adobe:ns:meta/"><rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#"/></x:xmpmeta>'


# ------------------------------------------------------------------- bases


def avif_bases():
    image = Image.fromarray(picture(3))
    image.save(path("avif_rgb8.avif"), quality=80)
    expect("avif_rgb8.avif", "rgb8", color=(1, 13))
    Image.fromarray(picture(4)).save(path("avif_rgba8.avif"), quality=80)
    expect("avif_rgba8.avif", "rgba8", alpha="straight", color=(1, 13))
    image.save(path("avif_metadata.avif"), exif=exif_bytes(), xmp=XMP, icc_profile=ICC)
    # libavif writes nclx 2/2 ("unspecified") next to an ICC profile.
    expect("avif_metadata.avif", "rgb8", color=(2, 2), icc=ICC, exif=exif_bytes()[6:], xmp=XMP)
    # Pillow writes an EXIF orientation as irot/imir.
    image.save(path("avif_exif_orientation_6.avif"), exif=exif_bytes(6))
    expect("avif_exif_orientation_6.avif", "rgb8", orientation=6)
    # imagecodecs (libavif defaults: nclx 2/2/2, "unspecified").
    write("avif_10bit.avif", imagecodecs.avif_encode(picture(3, np.uint16, 1023), bitspersample=10))
    expect("avif_10bit.avif", "rgb16", color=(2, 2))
    write("avif_12bit_alpha.avif", imagecodecs.avif_encode(picture(4, np.uint16, 4095), bitspersample=12))
    expect("avif_12bit_alpha.avif", "rgba16", alpha="straight", color=(2, 2))
    write("avif_gray.avif", imagecodecs.avif_encode(picture(1)[:, :, 0]))
    expect("avif_gray.avif", "gray8", color=(2, 2))


def heic_bases():
    image = Image.fromarray(picture(3))
    image.save(path("heic_rgb8.heic"), quality=80)
    expect("heic_rgb8.heic", "rgb8", color=(1, 13))
    Image.fromarray(picture(4)).save(path("heic_rgba8.heic"), quality=80)
    expect("heic_rgba8.heic", "rgba8", alpha="straight", color=(1, 13))
    Image.fromarray(picture(1)[:, :, 0]).save(path("heic_gray.heic"))
    expect("heic_gray.heic", "gray8", color=(1, 13))
    deep = pillow_heif.from_bytes(mode="RGB;16", size=(W, H), data=picture(3, np.uint16, 65535).tobytes())
    deep.save(path("heic_10bit.heic"))
    expect("heic_10bit.heic", "rgb16", color=(1, 13))
    image.save(path("heic_metadata.heic"), exif=exif_bytes(), xmp=XMP, icc_profile=ICC)
    expect("heic_metadata.heic", "rgb8", icc=ICC, exif=exif_bytes()[6:], xmp=XMP)


# --------------------------------------------------------------- rewrites


def rewrite(source, name, change, **fields):
    heif = hb.Heif.read(read(source))
    change(heif)
    write(name, heif.write())
    base = dict(EXPECTED[source])
    base.update(fields)
    EXPECTED[name] = base


def add_properties(*props):
    def change(heif):
        for p in props:
            heif.items[heif.primary].properties.append((p, True))
    return change


def set_colour(*props):
    def change(heif):
        heif.drop_property(heif.primary, b"colr")
        for p in props:
            heif.items[heif.primary].properties.append((p, False))
    return change


def premultiply(heif):
    alpha = [frm for kind, frm, to in heif.references if kind == b"auxl" and heif.primary in to][0]
    heif.references.append((b"prem", heif.primary, [alpha]))


def gridded(heif):
    """A 2 x 1 grid whose tiles are both the original image."""
    tile = heif.primary
    second = max(heif.items) + 1
    heif.items[second] = hb.Item(second, heif.items[tile].kind, heif.items[tile].data)
    heif.items[second].properties = list(heif.items[tile].properties)
    grid = second + 1
    heif.items[grid] = hb.Item(grid, b"grid", struct.pack(">BBBBHH", 0, 0, 0, 1, 2 * W, H))
    ispe = hb.full_box(b"ispe", 0, 0, struct.pack(">II", 2 * W, H))
    heif.items[grid].properties = [(ispe, False)]
    heif.references.append((b"dimg", grid, [tile, second]))
    # Metadata and thumbnails that described the tile now describe the grid.
    heif.references = [(k, f, [grid if t == tile and k in (b"cdsc", b"thmb") else t for t in to]) for k, f, to in heif.references]
    heif.primary = grid


TRANSFORMS = [
    ("irot1", [hb.irot(1)], 8), ("irot2", [hb.irot(2)], 3), ("irot3", [hb.irot(3)], 6),
    ("imir0", [hb.imir(0)], 4), ("imir1", [hb.imir(1)], 2),
    ("irot1_imir0", [hb.irot(1), hb.imir(0)], 5), ("irot1_imir1", [hb.irot(1), hb.imir(1)], 7),
    ("imir0_irot1", [hb.imir(0), hb.irot(1)], 7), ("imir1_irot1", [hb.imir(1), hb.irot(1)], 5),
]


def rewrites():
    for ext, base in [("avif", "avif_rgb8.avif"), ("heic", "heic_rgb8.heic")]:
        for label, props, orientation in TRANSFORMS:
            rewrite(base, f"{ext}_{label}.{ext}", add_properties(*props), orientation=orientation)
        rewrite(base, f"{ext}_clap.{ext}", add_properties(hb.clap(W - 10, H - 6)), width=W - 10, height=H - 6)
        rewrite(base, f"{ext}_nclx_p3_pq.{ext}", set_colour(hb.nclx(12, 16, 0)), color=(12, 16))
        rewrite(base, f"{ext}_nclx_and_icc.{ext}", set_colour(hb.nclx(9, 18, 9), hb.icc(ICC)), color=(9, 18), icc=ICC)
        rewrite(base, f"{ext}_grid.{ext}", gridded, width=2 * W)
    rewrite("avif_rgba8.avif", "avif_premultiplied.avif", premultiply, alpha="premultiplied")
    rewrite("heic_rgba8.heic", "heic_premultiplied.heic", premultiply, alpha="premultiplied")


def corrupt_fixtures():
    good = read("avif_rgb8.avif")
    top = hb.boxes(good)
    ftyp = [good[s - 8:e] for k, s, e in top if k == b"ftyp"][0]
    corrupt("x_no_meta.avif", ftyp + hb.box(b"mdat", bytes(100)))
    meta_end = [e for k, s, e in top if k == b"meta"][0]
    corrupt("x_truncated_meta.avif", good[:meta_end - 20])
    heif = hb.Heif.read(good)
    heif.drop_property(heif.primary, b"ispe")
    corrupt("x_no_ispe.avif", heif.write())
    heif = hb.Heif.read(good)
    heif.primary = 99
    corrupt("x_missing_primary.avif", heif.write())
    data = bytearray(read("heic_rgb8.heic"))
    corrupt("x_bad_box_size.heic", bytes(data[:len(ftyp)]) + struct.pack(">I", 10 ** 8) + bytes(data[len(ftyp) + 4:]))


def corrupt(name, data):
    write(name, data)
    EXPECTED[name] = dict(layout=None)


# ------------------------------------------------------------ cross-checks


def cross_check():
    """libheif must see each HEIC file as expected: its decoded size is the
    expected size turned by the expected orientation, its pixels the base
    file's turned the same way, its depth, alpha and metadata the same."""
    checked = 0
    for name, want in sorted(EXPECTED.items()):
        if want["layout"] is None or not name.endswith(".heic"):
            continue
        heif = pillow_heif.open_heif(path(name), convert_hdr_to_8bit=False)
        width, height = want["width"], want["height"]
        if want["orientation"] >= 5:
            width, height = height, width
        assert heif.size == (width, height), (name, heif.size, (width, height))
        assert heif.info["bit_depth"] == (10 if "16" in want["layout"] else 8), name
        assert heif.has_alpha == ("a" in want["layout"].replace("gray", "")), name
        if want["exif"] is not None:
            assert heif.info["exif"].endswith(want["exif"]), name
        if want["xmp"] is not None:
            assert heif.info["xmp"] == want["xmp"], name
        if want["icc"] is not None:
            assert heif.info["icc_profile"] == want["icc"], name
        if "_irot" in name or "_imir" in name:
            base = Image.open(path("heic_rgb8.heic"))
            for step in UPRIGHT[want["orientation"]]:
                base = base.transpose(step)
            turned = Image.open(path(name))
            assert np.array_equal(np.array(base), np.array(turned)), f"{name}: libheif turns it differently"
        if name.endswith("_grid.heic"):
            tile = np.array(Image.open(path("heic_rgb8.heic")))
            assert np.array_equal(np.array(Image.open(path(name))), np.concatenate([tile, tile], axis=1)), name
        checked += 1
    # Pillow reports an AVIF's irot/imir as its EXIF orientation, though it
    # assumes irot comes first (libheif's pixels above show order matters).
    for name, want in sorted(EXPECTED.items()):
        if want["layout"] is None or not name.endswith(".avif") or ("_irot" not in name and "_imir" not in name and "orientation" not in name):
            continue
        if "_imir0_irot" in name or "_imir1_irot" in name:
            continue
        got = Image.open(path(name)).getexif().get(0x0112, 1)
        assert got == want["orientation"], (name, got, want["orientation"])
        checked += 1
    print(f"libheif and Pillow agree on {checked} fixtures")


def stored_metadata(name):
    """The primary item's EXIF (TIFF bytes), XMP and ICC profile, read with
    heif_boxes rather than trusted from how the file was made."""
    heif = hb.Heif.read(read(name))
    exif = xmp = icc = None
    for kind, frm, to in heif.references:
        if kind != b"cdsc" or heif.primary not in to:
            continue
        item = heif.items[frm]
        if item.kind == b"Exif":
            offset = struct.unpack(">I", item.data[:4])[0]
            exif = item.data[4 + offset:]
        elif item.kind == b"mime" and item.content_type == b"application/rdf+xml":
            xmp = item.data
    for prop, _ in heif.items[heif.primary].properties:
        if prop[4:8] == b"colr" and prop[8:12] in (b"prof", b"rICC"):
            icc = prop[12:]
    return exif, xmp, icc


def crc(data):
    return -1 if data is None else zlib.crc32(data)


def write_expected():
    lines = [
        "// Generated by make_fixtures.py; do not edit.",
        "",
        "module images_heif_tests",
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
        "    /// CRC-32 of the ICC profile, EXIF (TIFF bytes) and XMP; -1 when absent.",
        "    let icc: Int64;",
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
            entries.append(f'        Expected(name: "{name}", width: 0, height: 0, layout: "", alpha: "none", orientation: 1, primaries: 0, transfer: 0, icc: -1, exif: -1, xmp: -1)')
            continue
        exif, xmp, icc = stored_metadata(name)
        for label, stored, intended in [("EXIF", exif, e["exif"]), ("XMP", xmp, e["xmp"]), ("ICC", icc, e["icc"])]:
            if intended is not None and stored != intended:
                raise SystemExit(f"{name}: stored {label} isn't what was written")
        e = dict(e, exif=exif, xmp=xmp, icc=icc)
        entries.append(
            f'        Expected(name: "{name}", width: {e["width"]}, height: {e["height"]}, layout: "{e["layout"]}", alpha: "{e["alpha"]}", '
            f'orientation: {e["orientation"]}, primaries: {e["color"][0]}, transfer: {e["color"][1]}, icc: {crc(e["icc"])}, exif: {crc(e["exif"])}, xmp: {crc(e["xmp"])})')
    lines.append(",\n".join(entries))
    lines += ["    ]", "}", ""]
    with open(os.path.join(HERE, "expected.ks"), "w") as f:
        f.write("\n".join(lines))


def main():
    if os.path.exists(FIXTURES):
        shutil.rmtree(FIXTURES)
    os.makedirs(FIXTURES)
    avif_bases()
    heic_bases()
    rewrites()
    corrupt_fixtures()
    cross_check()
    write_expected()
    print(f"{len(EXPECTED)} fixtures")


if __name__ == "__main__":
    main()
