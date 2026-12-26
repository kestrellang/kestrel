#!/usr/bin/env python3
"""Checks that other readers decode every TGA file fixtures.ks wrote to the
pixels it encoded. Each `name` has a `name.<layout>.raw` file with those
pixels. Pillow and ImageMagick must both read each file to them, except
that ImageMagick 6 reads 16-bit gray+alpha as 15-bit gray and drops alpha
marked premultiplied, so it skips those. Prints one PASS/FAIL line per file
and reader.

Usage: python3 check_encoded_with_python.py <directory>   (needs Pillow, numpy, ImageMagick)
"""
import os
import subprocess
import sys

import numpy as np
from PIL import Image

MODES = {"gray8": "L", "grayAlpha8": "LA", "rgb8": "RGB", "rgba8": "RGBA"}
MAGICK_MAP = {"gray8": "gray", "grayAlpha8": "graya", "rgb8": "rgb", "rgba8": "rgba"}


def with_pillow(path, layout):
    return np.array(Image.open(path).convert(MODES[layout])).tobytes()


def with_magick(path, layout):
    arguments = ["convert", path, "-depth", "8", f"{MAGICK_MAP[layout]}:-"]
    return subprocess.run(arguments, capture_output=True, check=True).stdout


def main():
    directory = sys.argv[1]
    for name in sorted(os.listdir(directory)):
        if name.endswith(".raw"):
            continue
        raw = [f for f in os.listdir(directory) if f.startswith(name + ".") and f.endswith(".raw")][0]
        layout = raw[len(name) + 1:-4]
        with open(os.path.join(directory, raw), "rb") as f:
            want = f.read()
        readers = [("Pillow", with_pillow)]
        if layout != "grayAlpha8" and "premultiplied" not in name:
            readers.append(("ImageMagick", with_magick))
        for reader, read in readers:
            try:
                ok = read(os.path.join(directory, name), layout) == want
            except Exception as error:  # report any reader failure as a FAIL
                print(f"FAIL {reader} reads {name}: {error}")
                continue
            print(f"{'PASS' if ok else 'FAIL'} {reader} reads {name}")


if __name__ == "__main__":
    main()
