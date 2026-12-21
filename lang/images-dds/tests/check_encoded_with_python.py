#!/usr/bin/env python3
"""Checks that other readers decode every DDS file fixtures.ks wrote to the
pixels this package's decoder read from it. Each `name` has a
`name.<layout>.raw` file with those pixels. Uncompressed files must match
exactly. Block-compressed ones may differ by 1 per channel, since readers
round BC1 to BC3's interpolated colours differently. Pillow reads every
file; ImageMagick 6 reads only the colour formats (no luminance, BC4 or BC5).
Prints one PASS/FAIL line per file and reader.

Usage: python3 check_encoded_with_python.py <directory>   (needs Pillow, numpy, ImageMagick)
"""
import os
import subprocess
import sys

import numpy as np
from PIL import Image

MODES = {"gray8": "L", "grayAlpha8": "LA", "rgb8": "RGB", "rgba8": "RGBA"}
MAGICK_MAP = {"rgb8": "rgb", "rgba8": "rgba"}


def with_pillow(path, layout):
    image = Image.open(path)
    if layout == "rgb8" and image.mode == "RGB" and image.format == "DDS":
        return np.array(image).tobytes()
    return np.array(image.convert(MODES[layout])).tobytes()


def with_magick(path, layout):
    arguments = ["convert", path + "[0]", "-depth", "8", f"{MAGICK_MAP[layout]}:-"]
    return subprocess.run(arguments, capture_output=True, check=True).stdout


def main():
    directory = sys.argv[1]
    for name in sorted(os.listdir(directory)):
        if name.endswith(".raw"):
            continue
        raw = [f for f in os.listdir(directory) if f.startswith(name + ".") and f.endswith(".raw")][0]
        layout = raw[len(name) + 1:-4]
        with open(os.path.join(directory, raw), "rb") as f:
            want = np.frombuffer(f.read(), dtype=np.uint8).astype(np.int64)
        slack = 0 if name.endswith("_none.dds") else 1
        readers = [("Pillow", with_pillow)]
        if layout in MAGICK_MAP and not name.startswith(("bc4", "bc5")):
            readers.append(("ImageMagick", with_magick))
        for reader, read in readers:
            try:
                got = np.frombuffer(read(os.path.join(directory, name), layout), dtype=np.uint8).astype(np.int64)
            except Exception as error:  # report any reader failure as a FAIL
                print(f"FAIL {reader} reads {name}: {error}")
                continue
            ok = got.shape == want.shape and int(np.abs(got - want).max(initial=0)) <= slack
            detail = "" if ok or got.shape != want.shape else f" (max difference {int(np.abs(got - want).max())})"
            print(f"{'PASS' if ok else 'FAIL'} {reader} reads {name}{detail}")


if __name__ == "__main__":
    main()
